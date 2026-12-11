"""End-to-end tests for the zsh integration.

Each test drives a real interactive zsh on a pseudoterminal against a mock
host, so what is being tested is the shell code that actually ships.
"""

from __future__ import annotations

import os
import sys
import tempfile
import time

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "harness"))

from mock_host import MockHost  # noqa: E402
from zsh_pty import ZshSession  # noqa: E402

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
INTEGRATION = os.path.join(REPO_ROOT, "shell", "figless.zsh")


@pytest.fixture
def data_dir():
    with tempfile.TemporaryDirectory(prefix="figless-test-") as directory:
        os.makedirs(os.path.join(directory, "figless"), exist_ok=True)
        yield directory


@pytest.fixture
def socket_path(data_dir):
    return os.path.join(data_dir, "figless", "shell.sock")


@pytest.fixture
def host(socket_path):
    with MockHost(socket_path) as mock:
        yield mock


@pytest.fixture
def shell(host, socket_path):
    with ZshSession(INTEGRATION, socket_path) as session:
        host.wait_for(lambda: bool(host.sessions), what="the shell to connect")
        yield session


# --- connection -------------------------------------------------------------


def test_shell_connects_and_identifies_itself(shell, host):
    hello = host.session.hello
    assert hello is not None
    assert hello["t"] == "hello"
    assert hello["v"] == 1
    assert hello["pid"] > 0
    assert hello["shell"].endswith("zsh")
    assert hello["shellVersion"]
    assert hello["integration"] == "3"
    assert hello["cwd"]


def test_hello_sends_a_curated_environment_not_everything(shell, host):
    env = host.session.hello["env"]
    assert "PATH" in env
    assert "HOME" in env
    # The whole environment is deliberately not shipped: a generator has no
    # reason to see the user's secrets.
    assert len(env) < 40
    assert "ZDOTDIR" not in env


# --- edit buffer ------------------------------------------------------------


def test_typing_reports_the_edit_buffer(shell, host):
    shell.type("git ch")
    edit = host.wait_for_buffer("git ch")
    assert edit["cursor"] == 6
    assert edit["t"] == "edit"


def test_every_keystroke_produces_an_update(shell, host):
    shell.type("abc")
    buffers = [e["buffer"] for e in host.session.edits]
    for expected in ("a", "ab", "abc"):
        assert expected in buffers


def test_backspace_updates_the_buffer(shell, host):
    shell.type("gitx")
    host.wait_for_buffer("gitx")
    shell.press("backspace")
    edit = host.wait_for_buffer("git")
    assert edit["cursor"] == 3


def test_cursor_movement_is_reported_without_changing_the_buffer(shell, host):
    shell.type("git commit")
    host.wait_for_buffer("git commit")
    before = len(host.session.edits)
    shell.press("left")
    shell.press("left")
    host.wait_for(
        lambda: any(e["cursor"] == 8 for e in host.session.edits[before:]),
        what="a cursor-only update",
    )
    moved = [e for e in host.session.edits[before:] if e["cursor"] == 8][-1]
    assert moved["buffer"] == "git commit"


def test_quoted_arguments_survive_the_wire(shell, host):
    shell.type('git commit -m "hello world"')
    edit = host.wait_for_buffer('git commit -m "hello world"')
    assert edit["cursor"] == len('git commit -m "hello world"')


def test_escaped_spaces_survive_the_wire(shell, host):
    shell.type("ls My\\ Documents")
    host.wait_for_buffer("ls My\\ Documents")


def test_backslashes_and_quotes_are_escaped_correctly(shell, host):
    shell.type('echo "a\\\\b"')
    # The point is that the host parsed it as JSON at all; MockHost raises on
    # invalid JSON, so reaching here with the right buffer proves the escaping.
    host.wait_for(
        lambda: any("\\" in e["buffer"] for e in host.session.edits),
        what="a buffer containing a backslash",
    )


def test_unicode_survives_the_wire(shell, host):
    shell.type("cd café")
    edit = host.wait_for_buffer("cd café")
    assert edit["cursor"] == 7


def test_identical_redraws_are_not_resent(shell, host):
    shell.type("git")
    host.wait_for_buffer("git")
    count_before = len([e for e in host.session.edits if e["buffer"] == "git"])
    # A redraw with no change, e.g. from a syntax-highlighting plugin.
    shell.send("\x0c")  # ctrl-L, clear-screen: redraws, buffer unchanged
    shell.drain()
    count_after = len([e for e in host.session.edits if e["buffer"] == "git"])
    assert count_after == count_before, "an unchanged buffer should not be resent"


# --- prompt lifecycle -------------------------------------------------------


def test_prompt_reports_directory_and_exit_code(shell, host):
    shell.run("true")
    host.wait_for(lambda: len(host.session.prompts) >= 2, what="a prompt message")
    prompt = host.session.prompts[-1]
    assert prompt["exit"] == 0
    assert prompt["cwd"]


def test_prompt_reports_a_failing_exit_code(shell, host):
    shell.run("false")
    host.wait_for(
        lambda: any(p["exit"] == 1 for p in host.session.prompts),
        what="a non-zero exit code",
    )


def test_prompt_reports_aliases(shell, host):
    shell.run("alias gs='git status'")
    host.wait_for(
        lambda: any("gs=" in (p.get("alias") or "") for p in host.session.prompts),
        what="the alias list",
    )


def test_running_a_command_sends_preexec(shell, host):
    before = host.session.preexecs
    shell.run("true")
    host.wait_for(lambda: host.session.preexecs > before, what="a preexec message")


def test_cd_is_reported(shell, host):
    shell.run("cd /tmp")
    host.wait_for(
        lambda: any(p["cwd"] in ("/tmp", "/private/tmp") for p in host.session.prompts),
        what="the new working directory",
    )


# --- keys -------------------------------------------------------------------


def test_keys_are_offered_to_the_host(shell, host):
    shell.type("git ")
    host.wait_for_buffer("git ")
    shell.press("down")
    host.wait_for(lambda: bool(host.session.keys), what="a key message")
    assert host.session.keys[-1]["key"] == "down"
    assert host.session.keys[-1]["buffer"] == "git "


def test_key_names_are_reported_not_actions(shell, host):
    shell.type("g")
    host.wait_for_buffer("g")
    for key in ("up", "down", "tab"):
        shell.press(key)
    host.wait_for(lambda: len(host.session.keys) >= 3, what="three key messages")
    assert {k["key"] for k in host.session.keys} >= {"up", "down", "tab"}


def test_a_passed_key_runs_the_original_widget(shell, host):
    """Down with no popup must still reach zsh's history search."""
    host.consume_keys = lambda _key: False
    shell.run("echo remembered")
    shell.press("up")
    shell.drain(timeout=0.4)
    assert "echo remembered" in shell.clean_output


def test_a_consumed_key_does_not_reach_the_shell(shell, host):
    # Only Up: Enter has to keep working, or the command below never runs.
    host.consume_keys = lambda key: key["key"] == "up"
    shell.run("echo remembered")
    host.wait_for(lambda: len(host.session.prompts) >= 2, what="the command to finish")
    marker = len(shell.output)
    shell.press("up")
    shell.drain(timeout=0.4)
    new_output = shell.output[marker:]
    assert "echo remembered" not in new_output, (
        "the popup consumed Up, so history must not have been recalled"
    )


def test_tab_falls_through_to_completion_when_not_consumed(shell, host):
    host.consume_keys = lambda _key: False
    shell.run("mkdir -p /tmp/figless-tab-test && touch /tmp/figless-tab-test/unique_file")
    shell.type("ls /tmp/figless-tab-test/uniq")
    shell.press("tab")
    shell.drain(timeout=0.5)
    # zsh's own completion finished the filename and added its trailing space.
    host.wait_for_buffer("ls /tmp/figless-tab-test/unique_file ", timeout=3)


# --- applying edits ---------------------------------------------------------


def test_host_can_insert_text(shell, host):
    host.consume_keys = lambda _key: True
    shell.type("git ch")
    host.wait_for_buffer("git ch")
    shell.press("tab")
    host.wait_for(lambda: bool(host.session.keys), what="the tab key")

    host.session.apply(delete=2, insert="checkout ")
    host.wait_for_buffer("git checkout ", timeout=3)


def test_host_insertion_can_position_the_cursor(shell, host):
    host.consume_keys = lambda _key: True
    shell.type("git co")
    host.wait_for_buffer("git co")
    shell.press("tab")
    host.wait_for(lambda: bool(host.session.keys), what="the tab key")

    # `commit -m "{cursor}"` — insert, then walk back inside the quotes.
    host.session.apply(delete=2, insert='commit -m ""', left=1)
    edit = host.wait_for_buffer('git commit -m ""', timeout=3)
    assert edit["cursor"] == len('git commit -m "')


def test_host_insertion_handles_special_characters(shell, host):
    host.consume_keys = lambda _key: True
    shell.type("cd my")
    host.wait_for_buffer("cd my")
    shell.press("tab")
    host.wait_for(lambda: bool(host.session.keys), what="the tab key")

    host.session.apply(delete=2, insert="my\\ project/")
    host.wait_for_buffer("cd my\\ project/", timeout=3)


def test_host_insertion_can_execute(shell, host):
    host.consume_keys = lambda _key: {"consumed": True, "expectEdit": True}
    # The assertion below looks for `42`: the buffer text is echoed by the
    # pty, so proving execution needs output that appears nowhere in it.
    shell.type("echo $((6*7")
    host.wait_for_buffer("echo $((6*7")
    shell.press("enter")
    host.wait_for(lambda: bool(host.session.keys), what="the enter key")

    marker = len(shell.output)
    host.session.apply(delete=0, insert="))", execute=True)
    shell.wait_for_output("42", start=marker)


@pytest.mark.parametrize("delay", [0.0, 0.01, 0.05, 0.2])
def test_a_promised_execute_runs_without_further_input(host, socket_path, delay):
    """
    Enter on the `↪` auto-execute row makes the popup send an edit whose only
    content is "run it". That edit arrives after the key verdict, and
    `zle .accept-line` from the fd watcher only takes effect at the *next*
    keystroke — the "press Enter twice to run the command" bug. The verdict's
    `expectEdit` makes the shell wait for the edit inside the key's own
    widget, where the accept works.
    """
    import threading

    def on_key(_key):
        def later():
            time.sleep(delay)
            host.session.apply(delete=0, insert="))", execute=True)
        threading.Thread(target=later, daemon=True).start()
        return {"consumed": True, "expectEdit": True}

    host.consume_keys = on_key
    with ZshSession(INTEGRATION, socket_path) as shell:
        host.wait_for(lambda: bool(host.sessions), what="the shell to connect")
        # `42` proves execution: the buffer text is echoed by the pty, so the
        # assertion must be on output that appears nowhere in the buffer.
        shell.type("echo $((6*7")
        host.wait_for_buffer("echo $((6*7")

        marker = len(shell.output)
        shell.press("enter")
        # No further input: the command has to run on its own.
        shell.wait_for_output("42", start=marker)


def test_a_promised_edit_that_never_arrives_does_not_hang_or_fall_through(shell, host):
    """
    A common-prefix action can end in a shake instead of an edit. The wait for
    the promised edit is bounded, and the key stays consumed: falling through
    to the original widget after the popup already owned the key would run it
    twice.
    """
    host.consume_keys = lambda _key: {"consumed": True, "expectEdit": True}
    shell.type("echo $((6*7))")
    host.wait_for_buffer("echo $((6*7))")

    marker = len(shell.output)
    started = time.monotonic()
    shell.press("enter")
    shell.drain(timeout=1.0)
    assert time.monotonic() - started < 3, "the shell must not hang on a missing edit"

    # Consumed means consumed: the command must not have run. `42` can only
    # come from execution — it appears nowhere in the echoed buffer.
    assert "42" not in shell.output[marker:]

    # The same Enter falls through and runs the line once the popup no longer
    # claims it.
    host.consume_keys = lambda _key: False
    shell.press("enter")
    shell.wait_for_output("42", start=marker)


@pytest.mark.parametrize("delay", [0.0, 0.01, 0.05, 0.2])
def test_an_insertion_is_applied_without_further_input(host, socket_path, delay):
    """
    The app answers a key from state it already holds, then sends the resulting
    edit a moment later — so both can arrive in one read. Returning as soon as
    the verdict was seen stranded the edit in the receive buffer, and it only
    surfaced when unrelated socket traffic woke the watcher: press Enter,
    nothing happens, type another character and the completion appears.
    """
    import threading

    def on_key(_key):
        def later():
            time.sleep(delay)
            host.session.apply(delete=0, insert="Documents/")
        threading.Thread(target=later, daemon=True).start()
        return True

    host.consume_keys = on_key
    with ZshSession(INTEGRATION, socket_path) as shell:
        host.wait_for(lambda: bool(host.sessions), what="the shell to connect")
        shell.type("cd ")
        host.wait_for_buffer("cd ")

        shell.press("enter")
        # No further input: the edit has to land on its own.
        host.wait_for_buffer("cd Documents/", timeout=3)


def test_an_insertion_left_over_from_a_finished_line_is_discarded(shell, host):
    """
    An edit computed for a line the user has already run must not be inserted
    into whatever they type next. Every prompt line carries a generation, and
    the shell drops an edit stamped with an older one.
    """
    host.consume_keys = lambda _key: False

    shell.type("true")
    host.wait_for_buffer("true")
    finished_generation = host.session.generation

    shell.press("enter")
    host.wait_for(lambda: len(host.session.prompts) >= 2, what="a new prompt")

    # The app computed this for the line that has now been run.
    host.session.apply(delete=0, insert="STALE", generation=finished_generation)
    time.sleep(0.3)

    shell.type("echo ok")
    edit = host.wait_for_buffer("echo ok", timeout=3)
    assert "STALE" not in edit["buffer"]
    assert host.session.generation > finished_generation, (
        "the shell should have moved on to a new prompt line"
    )


def test_an_insertion_for_the_current_line_is_still_applied(shell, host):
    """The generation guard must not reject a legitimate edit."""
    host.consume_keys = lambda _key: True
    shell.type("cd ")
    host.wait_for_buffer("cd ")

    shell.press("tab")
    host.wait_for(lambda: bool(host.session.keys), what="the tab key")
    host.session.apply(delete=0, insert="Documents/")
    host.wait_for_buffer("cd Documents/", timeout=3)


def test_a_deletion_larger_than_the_buffer_is_clamped(shell, host):
    host.consume_keys = lambda _key: True
    shell.type("ab")
    host.wait_for_buffer("ab")
    shell.press("tab")
    host.wait_for(lambda: bool(host.session.keys), what="the tab key")

    host.session.apply(delete=99, insert="ok")
    host.wait_for_buffer("ok", timeout=3)


# --- paste ------------------------------------------------------------------

# What oh-my-zsh installs in place of zsh's own paste widget. It inserts the
# text, redraws the line itself, and then waits for the next key so that the
# pasted text stays highlighted. zsh runs no hook during that wait.
PASTE_MAGIC = """
autoload -Uz bracketed-paste-magic
zle -N bracketed-paste bracketed-paste-magic
"""


@pytest.fixture(params=["", PASTE_MAGIC], ids=["builtin", "bracketed-paste-magic"])
def pasting_shell(request, host, socket_path):
    with ZshSession(INTEGRATION, socket_path, rc_extra=request.param) as session:
        host.wait_for(lambda: bool(host.sessions), what="the shell to connect")
        yield session


def test_a_paste_is_announced_without_waiting_for_another_key(pasting_shell, host):
    pasting_shell.type("echo ")
    host.wait_for_buffer("echo ")

    pasting_shell.paste("pasted")
    host.wait_for(lambda: host.session.pastes == 1, timeout=2, what="the paste to be announced")


def test_the_pasted_line_is_reported_after_the_announcement(pasting_shell, host):
    pasting_shell.type("echo ")
    host.wait_for_buffer("echo ")

    pasting_shell.paste("pasted")
    pasting_shell.type("x")
    host.wait_for_buffer("echo pastedx")

    kinds = [
        "paste" if message["t"] == "paste" else message.get("buffer")
        for message in host.session.received
        if message["t"] == "paste" or "pasted" in message.get("buffer", "")
    ]
    assert kinds[0] == "paste", (
        f"the host saw the pasted text before it was told about the paste: {kinds}"
    )


def test_enter_after_a_paste_runs_the_line(pasting_shell, host):
    """
    The popup is up, the user pastes the rest of the command and presses Enter.
    The suggestions on screen were for the line before the paste, so Enter is
    the shell's.
    """
    # Enter belongs to the popup for as long as it has suggestions up, and a
    # paste takes them down.
    host.consume_keys = lambda _key: {
        "consumed": host.session.pastes == 0,
        "expectEdit": True,
    }
    pasting_shell.type("echo ")
    host.wait_for_buffer("echo ")

    marker = len(pasting_shell.output)
    pasting_shell.paste("$((6*7))")
    pasting_shell.press("enter")
    # `42` can only come from the line having run.
    pasting_shell.wait_for_output("42", start=marker)


def test_a_paste_widget_installed_later_is_still_announced(shell, host):
    """oh-my-zsh sourced after figless replaces the paste widget again."""
    shell.run("autoload -Uz bracketed-paste-magic; "
              "zle -N bracketed-paste bracketed-paste-magic")
    shell.type("echo ")
    host.wait_for_buffer("echo ")

    shell.paste("pasted")
    host.wait_for(lambda: host.session.pastes == 1, timeout=2, what="the paste to be announced")
    shell.type("x")
    host.wait_for_buffer("echo pastedx")


def test_a_muted_shell_does_not_announce_a_paste(shell, host):
    host.session.mute(True)
    shell.type("echo ")
    shell.paste("pasted")
    shell.type("x")
    time.sleep(0.3)
    assert host.session.pastes == 0


# --- robustness -------------------------------------------------------------


def test_the_shell_survives_the_host_disappearing(host, socket_path):
    with ZshSession(INTEGRATION, socket_path) as shell:
        host.wait_for(lambda: bool(host.sessions), what="the shell to connect")
        shell.type("git")
        host.wait_for_buffer("git")

        host.stop()

        # Everything must still work: typing, completion, running commands.
        shell.press("ctrl-u")
        assert shell.run("echo still-alive") == "still-alive"
        shell.type("echo second")
        shell.press("enter")
        shell.drain(timeout=1.0)
        assert "second" in shell.clean_output


def test_disconnecting_does_not_swallow_the_shells_stderr(host, socket_path):
    """Closing the socket fd must not leave fd 2 pointing at /dev/null.

    Redirections attached to `exec` are permanent, so an
    `exec {fd}>&- 2>/dev/null` in the disconnect path silently rewires the
    shell's stderr for the rest of the session — every later error message,
    and any program that draws its UI on stderr, disappears.
    """
    with ZshSession(INTEGRATION, socket_path) as shell:
        host.wait_for(lambda: bool(host.sessions), what="the shell to connect")
        shell.type("git")
        host.wait_for_buffer("git")

        host.stop()

        # The first command after the host dies makes precmd's send fail,
        # which runs the disconnect path under test.
        shell.press("ctrl-u")
        assert shell.run("echo poke-disconnect") == "poke-disconnect"

        assert shell.run("print -u2 stderr-alive") == "stderr-alive"

        # And fd 2 must still be the terminal, not a file or /dev/null.
        fd2 = shell.run("zsh -c 'ls -l /dev/fd/2' | tr -s ' '")
        assert "/dev/null" not in fd2


def test_the_shell_works_with_no_host_at_all(data_dir):
    missing = os.path.join(data_dir, "figless", "nothing-here.sock")
    with ZshSession(INTEGRATION, missing) as shell:
        assert shell.run("echo no-host") == "no-host"
        shell.type("git chec")
        shell.press("enter")
        shell.drain(timeout=1.0)


def test_a_wedged_host_does_not_freeze_the_line_editor(host, socket_path):
    """A host that never answers a key must not hang the shell."""
    import time

    def never_answer(_key):
        time.sleep(5)
        return False

    with ZshSession(INTEGRATION, socket_path) as shell:
        host.wait_for(lambda: bool(host.sessions), what="the shell to connect")
        host.consume_keys = never_answer
        shell.type("git")
        host.wait_for_buffer("git")

        start = time.monotonic()
        shell.press("down")
        shell.drain(timeout=0.5)
        elapsed = time.monotonic() - start
        assert elapsed < 2.0, f"the widget blocked for {elapsed:.1f}s waiting for the host"
