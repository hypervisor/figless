"""figless must be invisible to everything except the popup.

This file exists because of the specific behaviour that motivated replacing
Kiro: a shell integration that wraps the shell in a pty and exports its own
variables changes how unrelated programs behave, and produces stray output on
stderr. Each test here compares a shell with figless loaded against one
without, and demands they be identical.
"""

from __future__ import annotations

import os
import sys
import tempfile
import time

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "harness"))

from mock_host import MockHost  # noqa: E402
from zsh_pty import PROMPT, ZshSession  # noqa: E402

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
INTEGRATION = os.path.join(REPO_ROOT, "shell", "figless.zsh")


@pytest.fixture
def data_dir():
    with tempfile.TemporaryDirectory(prefix="figless-env-") as directory:
        os.makedirs(os.path.join(directory, "figless"), exist_ok=True)
        yield directory


@pytest.fixture
def socket_path(data_dir):
    return os.path.join(data_dir, "figless", "shell.sock")


@pytest.fixture
def host(socket_path):
    with MockHost(socket_path) as mock:
        yield mock


def env_of(shell: ZshSession) -> dict[str, str]:
    raw = shell.run("env")
    result = {}
    for line in raw.split("\n"):
        if "=" in line:
            key, _, value = line.partition("=")
            result[key.strip()] = value
    return result


@pytest.fixture
def with_figless(host, socket_path):
    with ZshSession(INTEGRATION, socket_path) as shell:
        host.wait_for(lambda: bool(host.sessions), what="the shell to connect")
        yield shell


@pytest.fixture
def without_figless(socket_path):
    with ZshSession(INTEGRATION, socket_path, load_integration=False) as shell:
        yield shell


# --- the environment --------------------------------------------------------


def test_no_variables_are_exported_into_child_processes(with_figless, without_figless):
    with_env = env_of(with_figless)
    without_env = env_of(without_figless)

    added = set(with_env) - set(without_env)
    assert added == set(), f"figless exported {sorted(added)} into every child process"


def test_no_variable_named_after_figless_leaks(with_figless):
    leaked = [k for k in env_of(with_figless) if "FIG" in k.upper()]
    assert leaked == [], f"figless leaked {leaked}"


def test_no_allocator_or_debug_instrumentation(with_figless):
    """The MallocStackLogging noise that prompted this project."""
    env = env_of(with_figless)
    forbidden = [
        "MallocStackLogging",
        "MallocStackLoggingNoCompact",
        "MallocScribble",
        "MallocGuardEdges",
        "NSZombieEnabled",
        "DYLD_INSERT_LIBRARIES",
        "DYLD_LIBRARY_PATH",
        "DYLD_PRINT_LIBRARIES",
    ]
    present = [name for name in forbidden if name in env]
    assert present == [], f"figless set {present}"


def test_path_is_unchanged(with_figless, without_figless):
    assert env_of(with_figless).get("PATH") == env_of(without_figless).get("PATH")


def test_the_shell_is_not_wrapped_in_another_process(with_figless, without_figless):
    """No pty wrapper: zsh's parent must be what it would have been anyway."""
    with_parent = with_figless.run("ps -o comm= -p $PPID").strip()
    without_parent = without_figless.run("ps -o comm= -p $PPID").strip()
    assert with_parent == without_parent
    assert "term" not in with_parent.lower()


def test_argv_zero_is_untouched(with_figless):
    """figterm relaunched the shell as `zsh (qterm)`. Nothing here does that."""
    assert with_figless.run("ps -o command= -p $$").strip().endswith("zsh -i")


# --- output -----------------------------------------------------------------


def test_ordinary_commands_produce_no_extra_output(with_figless, without_figless):
    for command in ["git --version", "dirname /tmp/foo", "echo hello", "true"]:
        assert with_figless.run(command) == without_figless.run(command), (
            f"'{command}' produced different output with figless loaded"
        )


def test_a_nested_shell_sees_a_clean_environment(with_figless):
    # Variable *names*, not values: the test's own temporary directories have
    # "figless" in their paths, which is not a leak.
    names = with_figless.run(
        "zsh -c 'env' | cut -d= -f1 | grep -ci fig || true"
    ).strip()
    assert names == "0", "a nested shell inherited figless variables"


def test_a_nested_shell_produces_no_output_of_its_own(with_figless):
    assert with_figless.run("zsh -c 'true'") == ""
    assert with_figless.run("zsh -c 'exit 0' 2>&1") == ""


def test_a_non_interactive_shell_does_not_load_the_integration(with_figless):
    """`zsh -c` must not pay for, or be changed by, any of this."""
    result = with_figless.run(
        "zsh -c 'typeset -p _figless_loaded 2>/dev/null || echo not-loaded'"
    ).strip()
    assert result == "not-loaded"


def test_no_stderr_spam_during_normal_use(with_figless):
    output = with_figless.run("for i in 1 2 3 4 5; do true; done 2>&1")
    assert output == ""


def test_grep_and_pipelines_behave_normally(with_figless, without_figless):
    command = "printf 'alpha\\nbeta\\n' | grep beta"
    assert with_figless.run(command) == without_figless.run(command) == "beta"


# --- the prompt -------------------------------------------------------------


def test_the_prompt_is_not_rewritten(with_figless, without_figless):
    """Fig rewrote PS1/PROMPT/RPROMPT with OSC sequences on every command."""
    for variable in ("PROMPT", "PS1", "RPROMPT", "RPS1", "PS2", "PROMPT2"):
        with_value = with_figless.run(f"print -r -- \"${{{variable}-unset}}\"")
        without_value = without_figless.run(f"print -r -- \"${{{variable}-unset}}\"")
        assert with_value == without_value, f"figless modified ${variable}"


def test_no_osc_sequences_are_emitted(with_figless):
    with_figless.run("true")
    with_figless.type("git status")
    with_figless.drain(timeout=0.3)
    # OSC 697 is what Fig's integration used to mark prompts.
    assert "\x1b]697" not in with_figless.output


# --- interaction with the user's own configuration --------------------------


def test_user_keybindings_still_work(host, socket_path):
    """A wrapped widget must still run whatever the user had bound."""
    rc = """
    _my_widget() { BUFFER="user-widget-ran"; CURSOR=${#BUFFER} }
    zle -N _my_widget
    bindkey '^[[A' _my_widget
    """
    with ZshSession(INTEGRATION, socket_path, rc_extra=rc) as shell:
        host.wait_for(lambda: bool(host.sessions), what="the shell to connect")
        host.consume_keys = lambda _key: False
        shell.press("up")
        host.wait_for_buffer("user-widget-ran", timeout=3)


def test_a_widget_replaced_after_loading_is_rewrapped(host, socket_path):
    """
    A plugin sourced after figless, or an interactive `zle -N`, would otherwise
    take our wrapper out of the chain and that key would stop reaching the
    popup. The rewire at each prompt puts it back.
    """
    with ZshSession(INTEGRATION, socket_path) as shell:
        host.wait_for(lambda: bool(host.sessions), what="the shell to connect")
        host.consume_keys = lambda _key: False

        # Something else claims Down after figless already wrapped it.
        shell.run("_late_plugin_widget() { BUFFER='late-plugin-ran' }; "
                  "zle -N down-line-or-history _late_plugin_widget")

        shell.press("down")
        host.wait_for(
            lambda: any(k["key"] == "down" for k in host.session.keys),
            what="the key to still reach the popup",
        )
        # And the replacement still runs when the popup passes.
        host.wait_for_buffer("late-plugin-ran", timeout=3)


def test_escape_is_not_bound_until_the_popup_is_up(host, socket_path):
    """
    Escape is a prefix key in emacs mode; binding it permanently would make
    every Alt-<key> wait for KEYTIMEOUT.
    """
    with ZshSession(INTEGRATION, socket_path) as shell:
        host.wait_for(lambda: bool(host.sessions), what="the shell to connect")
        assert "undefined-key" in shell.run(r"bindkey -- '\e'")


def test_escape_restores_the_previous_binding(host, socket_path):
    """A vi-mode user has Escape bound already; it must come back."""
    rc = r"""
    bindkey -e
    bindkey '\e' vi-cmd-mode
    """
    with ZshSession(INTEGRATION, socket_path, rc_extra=rc) as shell:
        host.wait_for(lambda: bool(host.sessions), what="the shell to connect")
        assert "vi-cmd-mode" in shell.run(r"bindkey -- '\e'")

        host.session.set_visible(True)
        shell.type("g")
        time.sleep(0.4)
        host.session.set_visible(False)
        shell.type("i")
        time.sleep(0.4)

        shell.press("ctrl-u")
        assert "vi-cmd-mode" in shell.run(r"bindkey -- '\e'"), (
            "figless removed the user's Escape binding instead of restoring it"
        )


def test_keytimeout_is_restored(host, socket_path):
    with ZshSession(INTEGRATION, socket_path, rc_extra="KEYTIMEOUT=45") as shell:
        host.wait_for(lambda: bool(host.sessions), what="the shell to connect")
        host.session.set_visible(True)
        shell.type("g")
        time.sleep(0.4)
        host.session.set_visible(False)
        shell.type("i")
        time.sleep(0.4)
        shell.press("ctrl-u")
        assert shell.run("echo $KEYTIMEOUT").strip() == "45"


def test_a_command_that_reads_stdin_is_unaffected(with_figless):
    assert with_figless.run("printf 'x\\n' | cat").strip() == "x"


def test_disabling_via_environment_skips_everything(host, socket_path):
    with ZshSession(
        INTEGRATION, socket_path, env={"FIGLESS_DISABLE": "1"}
    ) as shell:
        assert shell.run("typeset -p _figless_loaded 2>/dev/null || echo not-loaded").strip() \
            == "not-loaded"
        assert not host.sessions, "figless connected despite FIGLESS_DISABLE"


@pytest.mark.parametrize(
    "rc",
    ["", "autoload -Uz bracketed-paste-magic\nzle -N bracketed-paste bracketed-paste-magic\n"],
    ids=["builtin", "bracketed-paste-magic"],
)
def test_a_paste_is_drawn_the_same_way(host, socket_path, rc):
    """
    zsh highlights pasted text until the next key, and a widget that wraps the
    paste loses that unless it passes the yank flag on. It must also return the
    paste widget's own status, or zsh rings the bell.
    """

    def paste_then_type(shell: ZshSession) -> str:
        shell.type("echo ")
        marker = len(shell.output)
        shell.paste("pasted")
        shell.drain(timeout=0.4)
        shell.type("x")
        shell.drain(timeout=0.4)
        return shell.output[marker:]

    with ZshSession(INTEGRATION, socket_path, rc_extra=rc, load_integration=False) as plain:
        expected = paste_then_type(plain)
    with ZshSession(INTEGRATION, socket_path, rc_extra=rc) as shell:
        host.wait_for(lambda: bool(host.sessions), what="the shell to connect")
        actual = paste_then_type(shell)

    assert "\x1b[7m" in expected, "the reference shell should have highlighted the paste"
    assert actual == expected


# --- oh-my-zsh --------------------------------------------------------------


OH_MY_ZSH = os.path.join(os.path.expanduser("~"), ".oh-my-zsh")


@pytest.mark.skipif(not os.path.isdir(OH_MY_ZSH), reason="oh-my-zsh is not installed")
def test_works_alongside_oh_my_zsh(host, socket_path):
    # oh-my-zsh sets its own prompt and rebinds arrow keys, so this covers
    # both: the harness prompt has to survive, and the wrapped widgets have to
    # be oh-my-zsh's rather than zsh's builtins.
    rc = f"""
    export ZSH="{OH_MY_ZSH}"
    ZSH_THEME=""
    plugins=(git)
    source $ZSH/oh-my-zsh.sh
    PROMPT='{PROMPT}'
    RPROMPT=''
    """
    with ZshSession(INTEGRATION, socket_path, rc_extra=rc) as shell:
        host.wait_for(lambda: bool(host.sessions), what="the shell to connect")
        shell.type("git ch")
        host.wait_for_buffer("git ch", timeout=5)
