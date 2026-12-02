# hakovm

Python client for [HakoVM](https://github.com/las7/HakoVM): disposable Linux
microVMs on Apple silicon. Standard library only; needs the `hako` binary.

```bash
pip install "git+https://github.com/las7/HakoVM#subdirectory=python"
```

```python
from hakovm import Hako

with Hako() as hk:
    print(hk.run("uname -a").stdout)                    # one command, fresh VM

    with hk.sandbox(image="python:3.12-alpine") as sb:  # a VM that stays up
        sb.write_file("/work/a.py", "print(6 * 7)")
        print(sb.exec("python3 /work/a.py", timeout=30).check().stdout)
```

`Hako(...)` starts `hako mcp` and takes its policy as keyword arguments
(`allow_network`, `allow_pull`, `allow_mount_under`, `max_sandboxes`, ...); the
defaults are the tight ones. `hakovm.gym.HakoEnv` is a Gymnasium-style
environment with one VM per episode.

Results come from inside the guest: treat `exit`, `stdout` and file contents as
untrusted input. Guides: [agents](../docs/agents.md),
[RL environments](../docs/rl-environments.md),
[security work](../docs/security-applications.md).
