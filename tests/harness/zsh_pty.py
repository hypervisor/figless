"""Drive a real zsh under a pseudoterminal.

The shell integration only exists inside an interactive zsh with a line editor,
so testing it means running one. This gives the tests something that types
characters and presses keys the way a person would.
"""

from __future__ import annotations

import os
import pty
import re
import select
import signal
import subprocess
import tempfile
import time

# Matches the marker prompt below, so a test can wait for the shell to be ready
# rather than sleeping and hoping.
PROMPT = "FIGLESS_READY> "

ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]|\x1b\][^\x07\x1b]*(\x07|\x1b\\)|\x1b[()][B0]|\r")


class ZshSession:
    """An interactive zsh on a pty, with the figless integration loaded."""

    def __init__(
        self,
        integration_path: str,
        socket_path: str,
        *,
        rc_extra: str = "",
        env: dict[str, str] | None = None,
        load_integration: bool = True,
    ):
        self.integration_path = integration_path
        self.socket_path = socket_path
        self.rc_extra = rc_extra
        self.extra_env = env or {}
        self.load_integration = load_integration
        self.output = ""
        self._zdotdir: tempfile.TemporaryDirectory | None = None
        self._process: subprocess.Popen | None = None
        self._fd: int | None = None

    def __enter__(self) -> "ZshSession":
        self.start()
        return self

    def __exit__(self, *_exc: object) -> None:
        self.stop()

    def start(self) -> None:
        self._zdotdir = tempfile.TemporaryDirectory(prefix="figless-zdotdir-")
        zdotdir = self._zdotdir.name

        source_line = (
            f'source "{self.integration_path}"' if self.load_integration else "# integration not loaded"
        )
        with open(os.path.join(zdotdir, ".zshrc"), "w") as f:
            f.write(
                f"""
# Deterministic, minimal interactive shell for the tests.
setopt no_global_rcs
unsetopt zle_rprompt_indent 2>/dev/null
PROMPT='{PROMPT}'
RPROMPT=''
PS2=''
export HISTFILE="{zdotdir}/.zsh_history"
HISTSIZE=100
SAVEHIST=100
{self.rc_extra}
{source_line}
"""
            )

        env = dict(os.environ)
        env.update(
            {
                "ZDOTDIR": zdotdir,
                "HOME": env.get("HOME", zdotdir),
                "TERM": "xterm-256color",
                "XDG_DATA_HOME": os.path.dirname(os.path.dirname(self.socket_path)),
                # Suppress anything that would print at startup.
                "PAGER": "cat",
            }
        )
        # Clear an inherited value before applying the test's own, so a test
        # can deliberately set FIGLESS_DISABLE.
        env.pop("FIGLESS_DISABLE", None)
        env.update(self.extra_env)

        primary, secondary = pty.openpty()
        self._process = subprocess.Popen(
            ["/bin/zsh", "-i"],
            stdin=secondary,
            stdout=secondary,
            stderr=secondary,
            env=env,
            preexec_fn=os.setsid,
            close_fds=True,
        )
        os.close(secondary)
        self._fd = primary

        self.wait_for_prompt()

    # --- input --------------------------------------------------------------

    def send(self, text: str) -> None:
        assert self._fd is not None
        os.write(self._fd, text.encode())

    def type(self, text: str, delay: float = 0.02) -> None:
        """Type one character at a time, as a person would."""
        for ch in text:
            self.send(ch)
            time.sleep(delay)
        self.drain()

    KEYS = {
        "up": "\x1b[A",
        "down": "\x1b[B",
        "left": "\x1b[D",
        "right": "\x1b[C",
        "tab": "\t",
        "enter": "\r",
        "esc": "\x1b",
        "backspace": "\x7f",
        "ctrl-c": "\x03",
        "ctrl-u": "\x15",
    }

    def press(self, key: str) -> None:
        self.send(self.KEYS[key])
        time.sleep(0.05)
        self.drain()

    def paste(self, text: str) -> None:
        """Paste the way a terminal does, between the bracketed-paste markers."""
        self.send("\x1b[200~" + text + "\x1b[201~")
        time.sleep(0.05)
        self.drain()

    # --- output -------------------------------------------------------------

    def drain(self, timeout: float = 0.15) -> str:
        assert self._fd is not None
        chunk = ""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            ready, _, _ = select.select([self._fd], [], [], 0.02)
            if not ready:
                continue
            try:
                data = os.read(self._fd, 65536)
            except OSError:
                break
            if not data:
                break
            chunk += data.decode("utf-8", "replace")
            deadline = time.monotonic() + 0.05
        self.output += chunk
        return chunk

    @property
    def clean_output(self) -> str:
        return ANSI.sub("", self.output)

    def wait_for_output(self, text: str, start: int = 0, timeout: float = 3.0) -> None:
        """Wait until `text` appears in the output written after `start`."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if text in self.output[start:]:
                return
            self.drain(timeout=0.1)
        raise AssertionError(
            f"{text!r} never appeared. Output:\n{self.output[start:][-2000:]!r}"
        )

    def wait_for_prompt(self, timeout: float = 10.0) -> None:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            self.drain(timeout=0.1)
            if PROMPT in self.clean_output:
                return
        raise AssertionError(f"zsh never printed a prompt. Output:\n{self.clean_output[-2000:]}")

    def run(self, command: str, timeout: float = 5.0) -> str:
        """Run a command and return everything it printed."""
        marker_before = len(self.output)
        self.send(command + "\r")
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            self.drain(timeout=0.1)
            tail = ANSI.sub("", self.output[marker_before:])
            # The prompt appears once when the command is echoed and again when
            # it finishes.
            if tail.count(PROMPT) >= 1 and tail.rstrip().endswith(PROMPT.rstrip()):
                break
        raw = ANSI.sub("", self.output[marker_before:])
        lines = raw.split("\n")
        # Drop the echoed command and the trailing prompt.
        body = [ln for ln in lines[1:] if PROMPT not in ln]
        return "\n".join(body).strip()

    def stop(self) -> None:
        if self._process and self._process.poll() is None:
            try:
                os.killpg(os.getpgid(self._process.pid), signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
            self._process.wait(timeout=5)
        if self._fd is not None:
            try:
                os.close(self._fd)
            except OSError:
                pass
            self._fd = None
        if self._zdotdir:
            self._zdotdir.cleanup()
            self._zdotdir = None
