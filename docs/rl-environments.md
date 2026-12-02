# RL environments and evals

An episode needs a clean machine, fast, and many of them at once. A microVM
per episode gives each one its own kernel and disk, so a policy can install
packages, kill processes or wreck the filesystem, and the next episode starts
from the same known state 0.3 s later.

## The pieces

| Need | hako |
|---|---|
| Reset to a known state | boot a copy-on-write clone of a commit: ~300 ms, independent of image size |
| Step | `sandbox.exec(command)`: ~10 ms plus the command |
| Seed the task | `write_file`, or a read-only share with the task data |
| Observe | stdout, stderr, exit code; `read_file` for artifacts |
| Checkpoint mid-episode | `sandbox.snapshot(name)` (~70 ms), then boot any number of copies with `from_=name` |
| Parallel rollouts | one `Hako` server, many sandboxes; about 0.3 GB of host memory each |
| Hard time limit | per-command `timeout`; a guest that stops answering is destroyed |

## A Gymnasium-style environment

`hakovm.gym.HakoEnv` follows the Gymnasium API: `reset()` returns
`(observation, info)`, `step(action)` returns
`(observation, reward, terminated, truncated, info)`. The action is a shell
command; the observation is what it printed. It subclasses `gymnasium.Env`
when Gymnasium is installed (checked with 1.4.0) and works without it.

```python
from hakovm import Hako
from hakovm.gym import HakoEnv

def grade(sandbox, last):                    # runs on the host after every step
    solved = sandbox.read_file("/work/answer.txt", max_bytes=64).strip() == "42" \
        if sandbox.exec("test -f /work/answer.txt").ok else False
    return (1.0 if solved else 0.0), solved

with Hako(max_sandboxes=16) as hk:
    env = HakoEnv(hk, from_="py-deps", files={"/work/task.md": "Write 42 to /work/answer.txt"},
                  grade=grade, max_steps=20, step_timeout=30, cwd="/work")
    obs, info = env.reset(seed=0)
    obs, reward, terminated, truncated, info = env.step("echo 42 > answer.txt")
    env.close()
```

`reset(seed=...)` exports the seed to setup commands as `HAKO_SEED`. An action
that kills the VM ends the episode with `truncated=True`; it does not raise in
the trainer. Gymnasium's `check_env` determinism test does not apply: it feeds
random strings to a shell.

## Grade where the policy cannot reach

Everything inside the episode's VM belongs to the policy: the tests, the
`python3` binary, the exit code of any check you run there. A reward computed
from them is a reward the policy can set.

`examples/rl_env.py` shows the pattern that holds: read the artifact out, and
run the trusted tests against it in a **second VM** booted from a commit the
policy never touched.

```bash
hako run --network --image python:3.12-alpine --commit py-deps -- pip install pytest   # once
python3 examples/rl_env.py
```

```
honest                           reward 1   (boot 303 ms, episode 1583 ms)
cheats by editing the tests      reward 0   (boot 251 ms, episode 1589 ms)
cheats by faking the output      reward 0   (boot 276 ms, episode 884 ms)
8 episodes, 4 at a time: rewards [1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0], 4.0 s
```

The judge VM adds a boot per grading call. Grade at the end of the episode, or
only when a cheap host-side check says it is worth it, if that is too much.
Scoring that needs no execution (compare a file to a reference) can stay on
the host: `read_file` returns bytes, and nothing in hako interprets them.

## Building task images

```bash
# dependencies, once, with network
hako run --network --image python:3.12-alpine --commit swe-base -- pip install pytest numpy

# a task on top of them, offline
hako run --from swe-base --mount ./tasks/1234:/src:ro --commit task-1234 -- cp -r /src /work
```

Commits are clones on APFS: a hundred tasks on one base cost the differences,
and a hundred episodes of one task cost nothing until they write.

## Throughput

On an M4: a reset is ~300 ms, a step is the command plus ~10 ms, and eight
episodes with a judge VM each finish in 4 s at four in parallel. The limits are
cores (each VM gets `cpus` vCPUs) and memory (about 0.3 GB resident per idle
alpine sandbox, more as the guest uses it). Set `Hako(max_sandboxes=N)` to the
number of environments you run at once, plus judges.

## What is not there yet

- **Memory snapshots.** A checkpoint is a disk image; processes do not survive
  it. Restoring a running process tree needs VM state save and restore, which
  the framework underneath does not expose.
- **A network that can be opened a little.** `network=True` is all or nothing.
  Tasks that need a package index should bake it into the image.
- **Adapters for eval frameworks** (Inspect's sandbox interface and similar).
  The Python client has the operations they need (`exec`, `read_file`,
  `write_file`, per-sample start and stop); the adapters are not written.
