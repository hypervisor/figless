"""A stand-in for the figless app, for testing the zsh integration.

Speaks the same unix-socket protocol the real app does, but records everything
it receives instead of drawing a popup. That lets the integration tests assert
on exactly what the shell reports, and drive the shell's key handling, without
needing a window server or accessibility permission.
"""

from __future__ import annotations

import json
import os
import socket
import threading
from dataclasses import dataclass, field
from typing import Any, Callable


@dataclass
class Session:
    conn: socket.socket
    hello: dict[str, Any] | None = None
    edits: list[dict[str, Any]] = field(default_factory=list)
    prompts: list[dict[str, Any]] = field(default_factory=list)
    keys: list[dict[str, Any]] = field(default_factory=list)
    preexecs: int = 0
    pastes: int = 0
    # Every message, in the order it arrived, for tests about ordering.
    received: list[dict[str, Any]] = field(default_factory=list)

    def send(self, message: dict[str, Any]) -> None:
        self.conn.sendall((json.dumps(message, separators=(",", ":")) + "\n").encode())

    def send_raw(self, line: str) -> None:
        self.conn.sendall((line + "\n").encode())

    @property
    def generation(self) -> int:
        """The prompt line the shell last reported editing."""
        for edit in reversed(self.edits):
            if "gen" in edit:
                return edit["gen"]
        return 0

    def apply(self, delete: int = 0, insert: str = "", left: int = 0,
              execute: bool = False, generation: int | None = None) -> None:
        """Push a buffer edit, with `ins` last, as the real host does."""
        gen = self.generation if generation is None else generation
        payload = (
            '{"t":"apply","del":%d,"left":%d,"exec":%s,"gen":%d,"ins":"%s"}'
            % (delete, left, "true" if execute else "false", gen, _json_escape(insert))
        )
        self.send_raw(payload)

    def set_visible(self, visible: bool) -> None:
        self.send({"t": "visible", "on": visible})

    def mute(self, muted: bool) -> None:
        self.send({"t": "mute", "on": muted})


def _json_escape(s: str) -> str:
    return json.dumps(s)[1:-1]


class MockHost:
    """Accepts one or more shell connections and records their traffic."""

    def __init__(self, socket_path: str):
        self.socket_path = socket_path
        self.sessions: list[Session] = []
        self._server: socket.socket | None = None
        self._thread: threading.Thread | None = None
        self._stop = threading.Event()
        self._lock = threading.Lock()

        # Answer for a `key` message. Return True to tell the shell the popup
        # consumed the key, or a dict such as {"consumed": True,
        # "expectEdit": True} to also promise that an `apply` will follow,
        # which makes the shell wait for it inside the key's widget. Tests
        # replace this.
        self.consume_keys: Callable[[dict[str, Any]], bool | dict[str, Any]] = (
            lambda _key: False
        )

    def __enter__(self) -> "MockHost":
        self.start()
        return self

    def __exit__(self, *_exc: object) -> None:
        self.stop()

    def start(self) -> None:
        if os.path.exists(self.socket_path):
            os.unlink(self.socket_path)
        os.makedirs(os.path.dirname(self.socket_path), exist_ok=True)

        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        server.bind(self.socket_path)
        server.listen(8)
        server.settimeout(0.2)
        self._server = server

        self._thread = threading.Thread(target=self._accept_loop, daemon=True)
        self._thread.start()

    def _accept_loop(self) -> None:
        assert self._server is not None
        while not self._stop.is_set():
            try:
                conn, _ = self._server.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            session = Session(conn=conn)
            with self._lock:
                self.sessions.append(session)
            threading.Thread(target=self._read_loop, args=(session,), daemon=True).start()

    def _read_loop(self, session: Session) -> None:
        buffer = b""
        session.conn.settimeout(0.2)
        while not self._stop.is_set():
            try:
                chunk = session.conn.recv(65536)
            except socket.timeout:
                continue
            except OSError:
                break
            if not chunk:
                break
            buffer += chunk
            while b"\n" in buffer:
                line, buffer = buffer.split(b"\n", 1)
                if line.strip():
                    self._handle(session, line.decode("utf-8", "replace"))

    def _handle(self, session: Session, line: str) -> None:
        try:
            message = json.loads(line)
        except json.JSONDecodeError:
            raise AssertionError(f"shell sent invalid JSON: {line!r}")

        kind = message.get("t")
        with self._lock:
            session.received.append(message)
            if kind == "hello":
                session.hello = message
            elif kind == "edit":
                session.edits.append(message)
            elif kind == "prompt":
                session.prompts.append(message)
            elif kind == "preexec":
                session.preexecs += 1
            elif kind == "key":
                session.keys.append(message)
            elif kind == "paste":
                session.pastes += 1

        if kind == "key":
            answer = self.consume_keys(message)
            if not isinstance(answer, dict):
                answer = {"consumed": bool(answer)}
            verdict: dict[str, Any] = {
                "t": "key",
                "serial": message.get("serial", 0),
                "consumed": bool(answer.get("consumed")),
            }
            # Like the real host, only present when true.
            if answer.get("expectEdit"):
                verdict["expectEdit"] = True
            session.send(verdict)

    def stop(self) -> None:
        self._stop.set()
        for session in list(self.sessions):
            try:
                session.conn.close()
            except OSError:
                pass
        if self._server:
            try:
                self._server.close()
            except OSError:
                pass
        if os.path.exists(self.socket_path):
            try:
                os.unlink(self.socket_path)
            except OSError:
                pass

    # --- assertions helpers -------------------------------------------------

    @property
    def session(self) -> Session:
        with self._lock:
            assert self.sessions, "no shell connected"
            return self.sessions[0]

    def wait_for(self, predicate: Callable[[], bool], timeout: float = 5.0, what: str = "condition") -> None:
        import time

        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if predicate():
                return
            time.sleep(0.02)
        raise AssertionError(f"timed out waiting for {what}")

    def wait_for_buffer(self, buffer: str, timeout: float = 5.0) -> dict[str, Any]:
        self.wait_for(
            lambda: any(e.get("buffer") == buffer for e in list(self.session.edits)),
            timeout=timeout,
            what=f"edit buffer {buffer!r} (saw {[e.get('buffer') for e in list(self.session.edits)]})",
        )
        return next(e for e in reversed(self.session.edits) if e.get("buffer") == buffer)
