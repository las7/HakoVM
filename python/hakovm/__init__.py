"""Python client for HakoVM: disposable Linux microVMs on Apple silicon.

Standard library only. It starts `hako mcp` as a child process and talks to it
over stdio, so every limit set here is enforced by the hako binary, not by this
module.

    from hakovm import Hako

    with Hako() as hk:
        print(hk.run("uname -a").stdout)              # one command, fresh VM

        with hk.sandbox(image="python:3.12-alpine") as sb:   # a VM that stays up
            sb.write_file("/work/a.py", "print(6 * 7)")
            print(sb.exec("python3 /work/a.py").stdout)

Results come from inside the guest. Treat `exit`, `stdout` and file contents as
untrusted input: a grader that needs the truth should compute it on the host.
"""
from __future__ import annotations

import base64
import itertools
import json
import os
import shutil
import subprocess
import threading
from dataclasses import dataclass, field
from typing import Any, Iterable, Mapping, Optional, Sequence, Union

__all__ = ["Hako", "Sandbox", "Result", "HakoError", "CommandFailed"]
__version__ = "0.4.0"

PROTOCOL_VERSION = "2025-06-18"


class HakoError(RuntimeError):
    """hako could not do what was asked (bad argument, policy refusal, VM failure)."""


class CommandFailed(HakoError):
    """Raised by Result.check() when the command exited non-zero."""

    def __init__(self, result: "Result"):
        self.result = result
        tail = (result.stderr or result.stdout).strip()[-400:]
        super().__init__(f"command exited {result.exit}" + (f": {tail}" if tail else ""))


@dataclass
class Result:
    """What one command did. All fields are reported by the guest except the timings."""

    exit: int
    stdout: str = ""
    stderr: str = ""
    timed_out: bool = False
    stdout_truncated: bool = False
    stderr_truncated: bool = False
    total_ms: int = 0
    boot_ms: int = 0
    committed: Optional[str] = None
    error: Optional[str] = None
    restored_paths: list = field(default_factory=list)
    quarantined_symlinks: list = field(default_factory=list)

    @property
    def ok(self) -> bool:
        return self.exit == 0 and self.error is None

    def check(self) -> "Result":
        """Return self, or raise CommandFailed when the command did not exit 0."""
        if not self.ok:
            raise CommandFailed(self)
        return self

    @classmethod
    def _from(cls, s: Mapping[str, Any]) -> "Result":
        return cls(
            exit=int(s.get("exit", 125)), stdout=s.get("stdout", ""), stderr=s.get("stderr", ""),
            timed_out=bool(s.get("timedOut", False)), stdout_truncated=bool(s.get("stdoutTruncated", False)),
            stderr_truncated=bool(s.get("stderrTruncated", False)), total_ms=int(s.get("totalMs", 0)),
            boot_ms=int(s.get("bootMs", 0)), committed=s.get("committed"), error=s.get("error"),
            restored_paths=list(s.get("restoredPaths", [])), quarantined_symlinks=list(s.get("quarantinedSymlinks", [])),
        )


def _clean(d: Mapping[str, Any]) -> dict:
    return {k: v for k, v in d.items() if v is not None}


class Hako:
    """A running `hako mcp` server. Safe to share between threads.

    Keyword arguments set the server's policy; the defaults are the tight ones:
    no network, cached images only, no mounts beyond `mounts`.
    """

    def __init__(
        self,
        *,
        binary: Optional[str] = None,
        image: Optional[str] = None,
        mounts: Sequence[str] = (),
        allow_network: bool = False,
        allow_pull: bool = False,
        allow_mount_under: Sequence[str] = (),
        allow_commit_overwrite: bool = False,
        max_memory: Optional[int] = None,
        max_cpus: Optional[int] = None,
        max_timeout: Optional[int] = None,
        max_output: Optional[int] = None,
        max_sandboxes: Optional[int] = None,
        max_concurrent: Optional[int] = None,
        idle_timeout: Optional[int] = None,
        protect: bool = True,
        env: Optional[Mapping[str, str]] = None,
    ):
        exe = binary or os.environ.get("HAKO_BIN") or shutil.which("hako") or os.path.expanduser("~/.local/bin/hako")
        argv = [exe, "mcp"]
        if image: argv += ["--image", image]
        for m in mounts: argv += ["--mount", m]
        for d in allow_mount_under: argv += ["--allow-mount-under", d]
        if allow_network: argv.append("--allow-network")
        if allow_pull: argv.append("--allow-pull")
        if allow_commit_overwrite: argv.append("--allow-commit-overwrite")
        if not protect: argv.append("--no-protect")
        for flag, value in (("--max-memory", max_memory), ("--max-cpus", max_cpus), ("--max-timeout", max_timeout),
                            ("--max-output", max_output), ("--max-sandboxes", max_sandboxes),
                            ("--max-concurrent", max_concurrent), ("--idle-timeout", idle_timeout)):
            if value is not None: argv += [flag, str(int(value))]
        try:
            self._proc = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                          stderr=subprocess.PIPE, env=dict(env) if env is not None else None)
        except FileNotFoundError as e:
            raise HakoError(f"hako binary not found at {exe!r}; install it or pass binary=") from e
        self._ids = itertools.count(1)
        self._lock = threading.Lock()                      # guards writes and the pending table
        self._pending: dict[int, dict] = {}
        self._stderr_tail: list[str] = []
        self._closed = False
        threading.Thread(target=self._read_loop, daemon=True).start()
        threading.Thread(target=self._stderr_loop, daemon=True).start()
        info = self._request("initialize", {"protocolVersion": PROTOCOL_VERSION, "capabilities": {},
                                            "clientInfo": {"name": "hakovm-python", "version": __version__}})
        self.server_version: str = info.get("serverInfo", {}).get("version", "")
        self._notify("notifications/initialized")

    # -- transport ---------------------------------------------------------

    def _read_loop(self) -> None:
        assert self._proc.stdout is not None
        for raw in self._proc.stdout:
            try:
                msg = json.loads(raw)
            except ValueError:
                continue
            slot = self._pending.get(msg.get("id")) if isinstance(msg, dict) else None
            if slot is not None:
                slot["msg"] = msg
                slot["event"].set()
        with self._lock:                                   # server exited: fail every waiter
            self._closed = True
            for slot in self._pending.values():
                slot["event"].set()

    def _stderr_loop(self) -> None:
        assert self._proc.stderr is not None
        for raw in self._proc.stderr:
            self._stderr_tail.append(raw.decode("utf-8", "replace").rstrip())
            del self._stderr_tail[:-20]

    def _send(self, obj: dict) -> None:
        data = (json.dumps(obj, separators=(",", ":")) + "\n").encode()
        with self._lock:
            if self._closed or self._proc.stdin is None:
                raise HakoError("the hako server is not running" + self._diagnostics())
            try:
                self._proc.stdin.write(data)
                self._proc.stdin.flush()
            except (BrokenPipeError, ValueError) as e:
                raise HakoError("the hako server went away" + self._diagnostics()) from e

    def _diagnostics(self) -> str:
        return (": " + " | ".join(self._stderr_tail[-3:])) if self._stderr_tail else ""

    def _notify(self, method: str, params: Optional[dict] = None) -> None:
        self._send(_clean({"jsonrpc": "2.0", "method": method, "params": params}))

    def _request(self, method: str, params: Optional[dict] = None, wait: Optional[float] = None) -> dict:
        rid = next(self._ids)
        slot = {"event": threading.Event(), "msg": None}
        with self._lock:
            self._pending[rid] = slot
        try:
            self._send(_clean({"jsonrpc": "2.0", "id": rid, "method": method, "params": params}))
            try:
                done = slot["event"].wait(wait)
            except BaseException:                          # Ctrl-C: stop the work in the guest too
                self._cancel(rid)
                raise
            if not done:
                self._cancel(rid)
                raise TimeoutError(f"no answer from hako within {wait} s")
        finally:
            with self._lock:
                self._pending.pop(rid, None)
        msg = slot["msg"]
        if msg is None:
            raise HakoError("the hako server exited" + self._diagnostics())
        if "error" in msg:
            raise HakoError(msg["error"].get("message", "request failed"))
        return msg.get("result", {})

    def _cancel(self, rid: int) -> None:
        try:
            self._notify("notifications/cancelled", {"requestId": rid, "reason": "client gave up"})
        except HakoError:
            pass

    def _tool(self, name: str, arguments: dict, wait: Optional[float] = None, command: bool = False) -> dict:
        """Call a tool and return its structured result.

        A tool that reports an error raises HakoError, except that for a command
        (`command=True`) a non-zero exit is an ordinary result, not an error.
        """
        r = self._request("tools/call", {"name": name, "arguments": _clean(arguments)}, wait)
        s = r.get("structuredContent") or {}
        hako_failed = s.get("exit") == 125 and s.get("error")
        if r.get("isError") and (not command or hako_failed):
            text = "".join(c.get("text", "") for c in r.get("content", []))
            raise HakoError(s.get("error") or text.removeprefix("error: ") or "tool call failed")
        return s

    def _command(self, name: str, arguments: dict, wait: Optional[float]) -> Result:
        return Result._from(self._tool(name, arguments, wait, command=True))

    # -- API ---------------------------------------------------------------

    def run(
        self,
        command: str,
        *,
        image: Optional[str] = None,
        from_: Optional[str] = None,
        commit: Optional[str] = None,
        cwd: Optional[str] = None,
        env: Optional[Mapping[str, str]] = None,
        mounts: Optional[Iterable[str]] = None,
        network: Optional[bool] = None,
        timeout: Optional[int] = None,
        memory: Optional[int] = None,
        cpus: Optional[int] = None,
        stdin: Optional[str] = None,
    ) -> Result:
        """Run one shell command in a fresh VM that is destroyed afterwards."""
        return self._command("hako_run", {
            "command": command, "image": image, "from": from_, "commit": commit, "cwd": cwd,
            "env": dict(env) if env else None, "mounts": list(mounts) if mounts else None, "network": network,
            "timeout": timeout, "memory": memory, "cpus": cpus, "stdin": stdin}, None)

    def sandbox(
        self,
        *,
        image: Optional[str] = None,
        from_: Optional[str] = None,
        mounts: Optional[Iterable[str]] = None,
        network: Optional[bool] = None,
        memory: Optional[int] = None,
        cpus: Optional[int] = None,
    ) -> "Sandbox":
        """Boot a VM that stays up until `stop()` (or the end of a `with` block)."""
        info = self._tool("sandbox_start", {"image": image, "from": from_, "mounts": list(mounts) if mounts else None,
                                            "network": network, "memory": memory, "cpus": cpus})
        return Sandbox(self, info)

    def commits(self) -> list:
        """Names of saved disk images usable as `from_`."""
        return list(self._tool("hako_commits", {}).get("commits", []))

    def sandboxes(self) -> list:
        return list(self._tool("sandbox_list", {}).get("sandboxes", []))

    def close(self) -> None:
        """Stop the server. Every sandbox it started is destroyed."""
        with self._lock:
            if self._proc.stdin and not self._proc.stdin.closed:
                try:
                    self._proc.stdin.close()
                except OSError:
                    pass
        try:
            self._proc.wait(timeout=30)
        except subprocess.TimeoutExpired:
            self._proc.kill()
            self._proc.wait()

    def __enter__(self) -> "Hako":
        return self

    def __exit__(self, *exc: object) -> None:
        self.close()


class Sandbox:
    """A VM that keeps its files and processes between `exec` calls."""

    def __init__(self, hako: Hako, info: Mapping[str, Any]):
        self._hako = hako
        self.id: str = info["sandbox_id"]
        self.boot_ms: int = int(info.get("bootMs", 0))
        self.image: str = info.get("image", "")
        self.cwd: str = info.get("cwd", "/")
        self._stopped = False

    def exec(self, command: str, *, cwd: Optional[str] = None, env: Optional[Mapping[str, str]] = None,
             timeout: Optional[int] = None, stdin: Optional[str] = None) -> Result:
        """Run one shell command. Each call is a new shell; files and processes persist."""
        return self._hako._command("sandbox_exec", {"sandbox_id": self.id, "command": command, "cwd": cwd,
                                                    "env": dict(env) if env else None, "timeout": timeout, "stdin": stdin}, None)

    def write_file(self, path: str, content: Union[str, bytes]) -> None:
        if isinstance(content, bytes):
            args = {"content": base64.b64encode(content).decode(), "encoding": "base64"}
        else:
            args = {"content": content, "encoding": "utf8"}
        self._hako._tool("sandbox_write_file", {"sandbox_id": self.id, "path": path, **args})

    def read_file(self, path: str, *, binary: bool = False, max_bytes: Optional[int] = None) -> Union[str, bytes]:
        """Contents of a guest file. Raises HakoError when it is larger than the server's output limit."""
        s = self._hako._tool("sandbox_read_file", {"sandbox_id": self.id, "path": path, "max_bytes": max_bytes,
                                                   "encoding": "base64" if binary else "utf8"})
        if s.get("truncated") and max_bytes is None:
            raise HakoError(f"{path} is larger than the server's --max-output; pass max_bytes to read a prefix")
        return base64.b64decode(s["content"]) if binary else s["content"]

    def snapshot(self, name: str) -> str:
        """Save the disk as a named commit while the sandbox keeps running."""
        return self._hako._tool("sandbox_snapshot", {"sandbox_id": self.id, "name": name})["committed"]

    def stop(self, *, commit: Optional[str] = None) -> dict:
        """Destroy the sandbox. Returns what hako cleaned up in shared directories."""
        if self._stopped:
            return {}
        # Marked stopped only once the server has destroyed it: a refused stop (a bad
        # commit name, say) leaves the sandbox running, and __exit__ must try again.
        result = self._hako._tool("sandbox_stop", {"sandbox_id": self.id, "commit": commit})
        self._stopped = True
        return result

    def __enter__(self) -> "Sandbox":
        return self

    def __exit__(self, *exc: object) -> None:
        try:
            self.stop()
        except HakoError:
            pass
