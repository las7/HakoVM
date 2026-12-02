"""A Gymnasium-style environment where every episode is a fresh microVM.

    from hakovm import Hako
    from hakovm.gym import HakoEnv

    def grade(sandbox, last):                       # runs on the host after every step
        done = sandbox.exec("test -f /work/answer.txt").ok
        return (1.0 if done else 0.0), done

    with Hako() as hk:
        env = HakoEnv(hk, files={"/work/task.md": "Write 42 to answer.txt"}, grade=grade)
        obs, info = env.reset()
        obs, reward, terminated, truncated, info = env.step("echo 42 > /work/answer.txt")
        env.close()

The action is a shell command and the observation is what it printed. The
class follows the Gymnasium API (`reset` returns `(obs, info)`, `step` returns
`(obs, reward, terminated, truncated, info)`) and subclasses `gymnasium.Env`
when that package is installed; it works without it.

The policy controls everything inside the VM, including the exit code of any
check the grader runs there. A grader that must not be fooled should read the
artifact out with `sandbox.read_file` and score it on the host, or re-run the
check in a second VM booted from a commit the policy never touched
(see `examples/rl_env.py`).
"""
from __future__ import annotations

from typing import Any, Callable, Mapping, Optional, Sequence, Tuple, Union

from . import Hako, HakoError, Result, Sandbox

try:                                              # optional
    import gymnasium as _gym
    _Base = _gym.Env
except Exception:                                 # pragma: no cover - gymnasium not installed
    _gym = None
    _Base = object

Grade = Callable[[Sandbox, Result], Tuple[float, bool]]

__all__ = ["HakoEnv", "render_observation"]


def render_observation(r: Result, limit: int = 8000) -> str:
    """One command's outcome as the text a policy sees."""
    parts = []
    if r.stdout:
        parts.append(r.stdout[-limit:])
    if r.stderr:
        parts.append("[stderr]\n" + r.stderr[-limit:])
    note = f"[exit {r.exit}" + (", timed out" if r.timed_out else "") + "]"
    return ("\n".join(parts) + "\n" + note) if parts else note


class HakoEnv(_Base):                             # type: ignore[misc, valid-type]
    """One task, one VM per episode.

    hako          a running `Hako` server; share one between environments to run them in parallel
    image, from_  what each episode boots (`from_` names a commit with the task's dependencies)
    files         guest path -> contents, written at every reset
    setup         shell commands run at every reset, after the files are written
    grade         called on the host after each step with (sandbox, last result);
                  returns (reward, terminated). Default: reward 0, never terminates.
    max_steps     the episode is truncated after this many steps
    step_timeout  seconds each action may run
    """

    metadata = {"render_modes": []}

    def __init__(
        self,
        hako: Hako,
        *,
        image: Optional[str] = None,
        from_: Optional[str] = None,
        files: Optional[Mapping[str, Union[str, bytes]]] = None,
        setup: Sequence[str] = (),
        grade: Optional[Grade] = None,
        prompt: str = "",
        max_steps: int = 50,
        step_timeout: int = 30,
        memory: Optional[int] = None,
        cpus: Optional[int] = None,
        network: Optional[bool] = None,
        cwd: Optional[str] = None,
    ):
        self.hako = hako
        self._boot = dict(image=image, from_=from_, memory=memory, cpus=cpus, network=network)
        self._files = dict(files or {})
        self._setup = list(setup)
        self._grade = grade
        self._prompt = prompt
        self.max_steps = max_steps
        self.step_timeout = step_timeout
        self._cwd = cwd
        self.sandbox: Optional[Sandbox] = None
        self._steps = 0
        if _gym is not None:
            text = _gym.spaces.Text(max_length=1 << 16, charset="".join(chr(c) for c in range(32, 127)) + "\n\t")
            self.action_space = text
            self.observation_space = text

    def reset(self, *, seed: Optional[int] = None, options: Optional[dict] = None):
        """Destroy the previous episode's VM and boot a new one. Returns (observation, info)."""
        if _gym is not None:
            super().reset(seed=seed)
        self._discard()
        self.sandbox = self.hako.sandbox(**self._boot)
        self._steps = 0
        for path, content in self._files.items():
            self.sandbox.write_file(path, content)
        env = {"HAKO_SEED": str(seed)} if seed is not None else None
        for cmd in self._setup:
            self.sandbox.exec(cmd, env=env, cwd=self._cwd, timeout=max(self.step_timeout, 120)).check()
        return self._prompt, {"sandbox_id": self.sandbox.id, "boot_ms": self.sandbox.boot_ms}

    def step(self, action: str):
        """Run one shell command. Returns (observation, reward, terminated, truncated, info)."""
        if self.sandbox is None:
            raise HakoError("call reset() before step()")
        self._steps += 1
        info: dict = {}
        try:
            r = self.sandbox.exec(action, cwd=self._cwd, timeout=self.step_timeout)
        except HakoError as e:
            # The VM is gone (the action killed it, or hako destroyed a guest that
            # stopped answering). That ends the episode; it is not a crash of the trainer.
            self._discard()
            return f"[sandbox lost: {e}]", 0.0, False, True, {"error": str(e)}
        info.update(exit=r.exit, timed_out=r.timed_out, ms=r.total_ms)
        reward, terminated = (0.0, False)
        if self._grade is not None:
            try:
                reward, terminated = self._grade(self.sandbox, r)
            except HakoError as e:
                self._discard()
                return f"[sandbox lost: {e}]", 0.0, False, True, {"error": str(e)}
        truncated = (not terminated) and self._steps >= self.max_steps
        return render_observation(r), float(reward), bool(terminated), truncated, info

    def close(self) -> None:
        self._discard()

    def _discard(self) -> None:
        if self.sandbox is not None:
            try:
                self.sandbox.stop()
            except HakoError:
                pass
            self.sandbox = None
