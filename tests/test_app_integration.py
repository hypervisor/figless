"""End-to-end tests against the real app.

Everything else here talks to a mock host. These run a real zsh against the
real Figless.app: the actual socket, the actual popup webview, the actual spec
store. They are skipped when the app is not running.

The shell gets a throwaway ZDOTDIR, so nothing touches the user's own .zshrc.

    ./scripts/build.sh && open out/Figless.app
    .venv/bin/python -m pytest tests/test_app_integration.py -v
"""

from __future__ import annotations

import json
import os
import socket
import subprocess
import sys
import time

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "harness"))

from zsh_pty import ZshSession  # noqa: E402

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
INTEGRATION = os.path.join(REPO_ROOT, "shell", "figless.zsh")
DATA_DIR = os.path.join(
    os.environ.get("XDG_DATA_HOME", os.path.expanduser("~/.local/share")), "figless"
)
SHELL_SOCKET = os.path.join(DATA_DIR, "shell.sock")
CONTROL_SOCKET = os.path.join(DATA_DIR, "control.sock")
CLI = os.path.join(REPO_ROOT, "out", "Figless.app", "Contents", "Helpers", "figless")


def control(request: str, timeout: float = 3.0) -> dict:
    """Send one command to the app's control socket."""
    client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    client.settimeout(timeout)
    client.connect(CONTROL_SOCKET)
    try:
        client.sendall((request + "\n").encode())
        buffer = b""
        while b"\n" not in buffer:
            chunk = client.recv(65536)
            if not chunk:
                break
            buffer += chunk
        return json.loads(buffer.split(b"\n", 1)[0])
    finally:
        client.close()


def app_is_running() -> bool:
    if not os.path.exists(CONTROL_SOCKET):
        return False
    try:
        return control("ping").get("ok", False)
    except (OSError, ValueError):
        return False


pytestmark = pytest.mark.skipif(
    not app_is_running(),
    reason="Figless.app is not running (build it and `open out/Figless.app`)",
)


def diagnostics() -> dict:
    response = control("diagnostics")
    assert response["ok"], response
    return json.loads(response["json"])


@pytest.fixture
def shell():
    """A real zsh, connected to the real app, with a throwaway ZDOTDIR."""
    before = diagnostics()["sessionCount"]
    with ZshSession(
        INTEGRATION,
        SHELL_SOCKET,
        env={"XDG_DATA_HOME": os.path.dirname(DATA_DIR)},
    ) as session:
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if diagnostics()["sessionCount"] > before:
                break
            time.sleep(0.05)
        else:
            pytest.fail("the shell never connected to the app")
        yield session


# --- the app itself ---------------------------------------------------------


def test_the_control_socket_answers():
    assert control("ping")["message"] == "pong"


def test_the_spec_store_is_installed():
    info = diagnostics()
    assert info["specsInstalled"], "run `figless update-specs`"
    assert info["specMetadata"]["specCount"] > 1000, (
        f"only {info['specMetadata']['specCount']} specs installed"
    )


def test_the_control_socket_is_private():
    mode = os.stat(CONTROL_SOCKET).st_mode & 0o777
    assert mode == 0o600, f"control socket is {oct(mode)}, should be 0o600"


def test_the_shell_socket_is_private():
    mode = os.stat(SHELL_SOCKET).st_mode & 0o777
    assert mode == 0o600, f"shell socket is {oct(mode)}, should be 0o600"


# --- shell to app -----------------------------------------------------------


def test_a_real_shell_connects_and_is_reported(shell):
    info = diagnostics()
    assert info["sessionCount"] >= 1
    assert info["activeSession"] is not None
    assert info["activeSession"]["integrationVersion"] == "3"


def test_the_app_tracks_the_working_directory(shell):
    shell.run("cd /tmp")
    deadline = time.monotonic() + 3
    while time.monotonic() < deadline:
        session = diagnostics()["activeSession"]
        if session and session["cwd"] in ("/tmp", "/private/tmp"):
            return
        time.sleep(0.05)
    pytest.fail(f"the app never saw the cd, last saw {diagnostics()['activeSession']}")


def test_typing_does_not_disturb_the_shell(shell):
    """The real app is in the loop here, not a mock that always says 'pass'."""
    shell.type("git checkout ")
    shell.press("ctrl-u")
    assert shell.run("echo intact") == "intact"


def test_a_session_is_dropped_when_the_shell_exits():
    before = diagnostics()["sessionCount"]
    with ZshSession(
        INTEGRATION, SHELL_SOCKET, env={"XDG_DATA_HOME": os.path.dirname(DATA_DIR)}
    ) as session:
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline and diagnostics()["sessionCount"] <= before:
            time.sleep(0.05)
        assert diagnostics()["sessionCount"] > before

    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        if diagnostics()["sessionCount"] == before:
            return
        time.sleep(0.05)
    pytest.fail("the app did not drop the session after the shell exited")


# --- the CLI ----------------------------------------------------------------


@pytest.mark.skipif(not os.path.exists(CLI), reason="the CLI is not built")
def test_status_reports_the_app_as_running():
    output = subprocess.run([CLI, "status"], capture_output=True, text=True).stdout
    assert "app running" in output
    assert "[ok  ] app running" in output


@pytest.mark.skipif(not os.path.exists(CLI), reason="the CLI is not built")
def test_doctor_runs_and_explains_itself():
    result = subprocess.run([CLI, "doctor"], capture_output=True, text=True)
    assert "accessibility permission" in result.stdout
    assert "spec store" in result.stdout
    assert "shell integration" in result.stdout
    # Non-zero only when something is actually wrong, and it must say what.
    if result.returncode != 0:
        assert "Problems:" in result.stdout


@pytest.mark.skipif(not os.path.exists(CLI), reason="the CLI is not built")
def test_the_cli_is_quiet_on_stderr():
    result = subprocess.run([CLI, "status"], capture_output=True, text=True)
    assert result.stderr == ""


# --- the popup --------------------------------------------------------------


def test_accessibility_permission_is_reported_honestly():
    """
    Not an assertion that permission is granted — that is the user's call — but
    the app must know which it is, because everything about where the popup
    goes depends on it.
    """
    assert isinstance(diagnostics()["accessibilityGranted"], bool)


def test_the_popup_is_not_shown_without_a_cursor_position(shell):
    """
    The regression behind "the popup is always in the bottom left corner": with
    no cursor position the window was never moved from its construction frame,
    and was shown there anyway. It must stay hidden instead.
    """
    probe = json.loads(control("caret")["json"])
    if probe.get("x") is not None:
        pytest.skip("a cursor position is available, so this cannot be exercised")

    shell.type("git ")
    time.sleep(1.0)
    assert not diagnostics()["popupVisible"], (
        "the popup was shown with no cursor position to place it at"
    )


def test_the_caret_probe_explains_itself():
    """`figless caret` has to say which step failed, not just that one did."""
    probe = json.loads(control("caret")["json"])
    assert "accessibilityGranted" in probe
    if probe.get("x") is None:
        assert probe.get("failure"), "a failing caret probe must say why"


@pytest.mark.skipif(
    not app_is_running() or not diagnostics().get("accessibilityGranted"),
    reason="accessibility permission is not granted",
)
def test_the_popup_appears_when_typing_in_a_focused_terminal(shell):
    """
    Only meaningful with a terminal actually focused, so it is informational
    when run headless: the popup will not show if figless sees no terminal in
    front, which is correct behaviour.
    """
    shell.type("git ")
    time.sleep(1.0)
    info = diagnostics()
    if info.get("focusedTerminal") is None:
        pytest.skip("no terminal is focused, so the popup is correctly hidden")
    assert info["popupVisible"]
