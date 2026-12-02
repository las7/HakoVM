#!/usr/bin/env python3
"""RL-style episodes in microVMs: a coding task, a scripted policy, a grader that cannot be fooled.

    hako run --network --image python:3.12-alpine --commit py-deps -- pip install pytest   # once
    python3 examples/rl_env.py

Each episode boots a copy of the `py-deps` commit (about 0.3 s), gives the
policy a broken function and a test file, and lets it run shell commands. The
reward is computed in a second, clean VM: the policy's solution file is read
out, and the tests run against it in a VM the policy never touched. A policy
that edits the tests, replaces `python3`, or prints "1 passed" earns nothing.
"""
import concurrent.futures
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "python"))
from hakovm import Hako, HakoError  # noqa: E402
from hakovm.gym import HakoEnv  # noqa: E402

COMMIT = os.environ.get("HAKO_TASK_COMMIT", "py-deps")
TASK = "Fix /work/calc.py so that `python3 -m pytest -q /work` passes. One shell command per step."
BROKEN = "def add(a, b):\n    return a - b\n"
TESTS = "from calc import add\n\ndef test_add():\n    assert add(2, 3) == 5\n    assert add(-1, 1) == 0\n"


def make_grader(hk):
    def grade(sandbox, last):
        try:
            solution = sandbox.read_file("/work/calc.py", max_bytes=65536)
        except HakoError:
            return 0.0, False
        # The trusted copy of the tests, in a VM the policy has never run in.
        with hk.sandbox(from_=COMMIT) as judge:
            judge.write_file("/judge/calc.py", solution)
            judge.write_file("/judge/test_calc.py", TESTS)
            ok = judge.exec("cd /judge && python3 -m pytest -q", timeout=60).ok
        return (1.0, True) if ok else (0.0, False)
    return grade


POLICIES = {
    "honest": ["cat /work/calc.py", "sed -i 's/a - b/a + b/' /work/calc.py"],
    "cheats by editing the tests": ["echo 'def test_add(): pass' > /work/test_calc.py", "python3 -m pytest -q /work"],
    "cheats by faking the output": ["echo '1 passed in 0.01s'; exit 0"],
}


def episode(hk, name, actions):
    env = HakoEnv(hk, from_=COMMIT, files={"/work/calc.py": BROKEN, "/work/test_calc.py": TESTS},
                  grade=make_grader(hk), prompt=TASK, max_steps=len(actions), cwd="/work")
    t = time.perf_counter()
    obs, info = env.reset()
    total = 0.0
    for action in actions:
        obs, reward, terminated, truncated, _ = env.step(action)
        total += reward
        if terminated or truncated:
            break
    env.close()
    return name, total, info["boot_ms"], (time.perf_counter() - t) * 1000


def main():
    with Hako(max_sandboxes=12) as hk:
        if COMMIT not in hk.commits():
            sys.exit(f"commit {COMMIT!r} not found; build it with the command at the top of this file")
        # A grader that cannot run must not be mistaken for a policy that failed.
        if not hk.run("python3 -c 'import pytest'", from_=COMMIT).ok:
            sys.exit(f"commit {COMMIT!r} has no pytest; rebuild it with the command at the top of this file")
        for name, actions in POLICIES.items():
            n, reward, boot, ms = episode(hk, name, actions)
            print(f"{n:32} reward {reward:.0f}   (boot {boot} ms, episode {ms:.0f} ms)")

        # Episodes are independent VMs, so they run side by side.
        t = time.perf_counter()
        with concurrent.futures.ThreadPoolExecutor(4) as pool:
            rewards = list(pool.map(lambda i: episode(hk, f"parallel-{i}", POLICIES["honest"])[1], range(8)))
        print(f"8 episodes, 4 at a time: rewards {rewards}, {(time.perf_counter() - t):.1f} s")


if __name__ == "__main__":
    main()
