<p align="center">
  <h1 align="center">HakoVM</h1>
</p>

<p align="center">
  <strong>Firecracker-class microVMs for macOS. Built for AI agents.</strong>
</p>

<p align="center">
  <a href="https://github.com/las7/HakoVM/actions"><img src="https://github.com/las7/HakoVM/actions/workflows/build.yml/badge.svg" alt="Build"></a>
  <a href="https://github.com/las7/HakoVM/blob/main/LICENSE"><img src="https://img.shields.io/badge/license-Apache%202.0-blue" alt="License"></a>
  <img src="https://img.shields.io/badge/platform-macOS%2026%2B%20%7C%20Apple%20Silicon-lightgrey" alt="Platform">
  <img src="https://img.shields.io/badge/swift-6.0-orange" alt="Swift">
</p>

<p align="center">
  <a href="#install"><strong>Install</strong></a> · <a href="docs/agents.md"><strong>Agents</strong></a> · <a href="docs/rl-environments.md"><strong>RL environments</strong></a> · <a href="docs/security-applications.md"><strong>Security work</strong></a> · <a href="docs/security.md"><strong>Security model</strong></a> · <a href="docs/performance.md"><strong>Performance</strong></a> · <a href="CHANGELOG.md"><strong>Changelog</strong></a>
</p>

Boot a hardware-isolated Linux VM from any OCI image in about 300 ms, run
commands in it at ~10 ms each, throw it away. No daemon, no Docker, no root.
The guest has no network card unless you give it one.

```bash
curl -fsSL https://raw.githubusercontent.com/las7/HakoVM/main/install.sh | sh
hako run --mount "$PWD:/work" --cwd /work -- python3 -c 'print("hello from a VM")'
```

Two ways to use a VM:

```bash
# One command, one VM, gone afterwards (~0.3 s)
hako run --image python:3.12-alpine -- python3 -c 'print(6 * 7)'

# A VM that stays up: files and processes persist, each command takes ~10-40 ms
hako up dev --image python:3.12-alpine --mount "$PWD:/work"
hako exec dev -- pip list
hako exec dev --cwd /work -- python3 main.py
hako down dev
```

| Fresh VM → first command | Command in a running VM | Isolation |
|---|---|---|
| **~300 ms** | **~10 ms** through MCP or the Python client, ~40 ms through `hako exec` | one VM, one Linux kernel, per sandbox |

Numbers and method: [docs/performance.md](docs/performance.md). Against Docker,
Apple `container` and Lima: [docs/comparison.md](docs/comparison.md).

## Why

Firecracker needs KVM, so it does not run on a Mac. Docker Desktop, OrbStack
and Lima give you one big shared VM. Apple's `container` CLI is close, but it
is a general container tool with a daemon and a network stack you may not want.

HakoVM is a thin Swift runtime on Apple's open-source
[Containerization](https://github.com/apple/containerization) framework, shaped
for one job: giving a program you do not trust a disposable machine it cannot
get out of.

```mermaid
flowchart LR
    A["agent · trainer · analyst<br/>(CLI · MCP · Python · Claude Code hook)"] --> H["hako<br/>no daemon, no root"]
    H -->|"Virtualization.framework"| VM["microVM<br/>own Linux kernel · no NIC"]
    H -->|"clonefile"| D["~/.hako<br/>images · commits"]
    W["your project dir"] <-->|"virtiofs, only what you --mount,<br/>read-only if you say :ro"| VM
    VM -->|"stdout · exit code (untrusted)"| A
```

## What it is for

### Coding agents

Give the agent a shell that is not your Mac. Three integrations, all in
[docs/agents.md](docs/agents.md):

```bash
# MCP: any MCP client gets hako_run plus persistent sandbox tools
claude mcp add hako -- hako mcp --image python:3.12-alpine --mount "$PWD:/work"
```

```json
// Claude Code hook: every Bash call the agent makes runs in a VM with only the project shared
{"hooks": {"PreToolUse": [{"matcher": "Bash",
  "hooks": [{"type": "command", "command": "python3 /path/to/HakoVM/hooks/claude-code-bash.py"}]}]}}
```

```python
# Python: wire sandbox.exec into any tool-calling loop (see examples/agent_tools.py)
from hakovm import Hako
with Hako() as hk, hk.sandbox(image="python:3.12-alpine") as sb:
    sb.write_file("/work/a.py", "print(6 * 7)")
    print(sb.exec("python3 /work/a.py").stdout)
```

A writable project share is the one place a guest can touch your files, so
hako guards it: after a run it removes links that point out of the share and
puts back the files host tools obey without being asked (git config and hooks,
editor and agent settings). Details and limits in [docs/security.md](docs/security.md).

### RL environments and evals

Every episode is a fresh VM cloned from a prepared image in ~0.3 s, and
episodes run side by side. `hakovm.gym.HakoEnv` follows the Gymnasium API; the
example grades in a second, clean VM so a policy cannot edit the tests or fake
the output. See [docs/rl-environments.md](docs/rl-environments.md).

```bash
hako run --network --image python:3.12-alpine --commit py-deps -- pip install pytest
python3 examples/rl_env.py
# honest                           reward 1   (boot 303 ms, episode 1583 ms)
# cheats by editing the tests      reward 0
# cheats by faking the output      reward 0
```

### Security work

Open files you do not trust somewhere that is not your Mac: a read-only share,
no network, parsers running in a VM that is destroyed afterwards. Try an
install script and see what it changes. Run a tool from the internet with only
one directory visible. See [docs/security-applications.md](docs/security-applications.md)
for what this is good for and where it stops (it is not a malware lab).

```bash
hako run --mount ~/Downloads/suspicious:/samples:ro -- sh -c 'cd /samples && sha256sum * && file *'
```

## Dependencies without a network

The guest is offline by default. Install once with `--network` and commit the
result; every later run boots a copy-on-write clone of it, offline:

```bash
hako run --network --image python:3.12-alpine --commit py-deps -- pip install numpy pandas requests
hako run --from py-deps --mount .:/work --cwd /work -- python3 analysis.py
hako commit save dev checkpoint-1          # snapshot a running sandbox without stopping it
```

Commits layer (`--from py-deps --commit py-deps-ml`), and ten sandboxes booting
from one commit each get their own clone. More in [docs/dependencies.md](docs/dependencies.md).

## CLI

```bash
hako setup                                  # one-time: kernel + guest init + alpine
hako pull [--update] [image]                # cache an image; --update re-checks the registry
hako info                                   # versions, paths, cached images, commits, live runs

hako run [opts] -- <cmd...>                 # fresh VM, one command, destroy
hako up [NAME] [opts]                       # boot a VM that stays up
hako exec NAME [--cwd D] [--env K=V] [--timeout S] [-i] -- <cmd...>
hako ps | hako down NAME [--commit C]       # list, destroy (optionally saving the disk)
hako ls                                     # running sandboxes and commits in one table

# VM options (run, up)
  --image python:3.12-alpine                # any OCI image; short names resolve like Docker
  --from NAME                               # boot a clone of a commit
  --mount /host/dir:/guest[:ro]             # share a directory (repeatable); :ro is enforced by the host
  --network                                 # give the VM a NAT interface
  --cpus 2 --memory 1024 --fs-size 2048     # size the VM; with --from, a larger --fs-size grows the disk
  --lean                                    # minimal guest mounts
  --protect PATH | --no-protect             # add to, or turn off, the share guard
  --privileged                              # all Linux capabilities in the guest (e.g. dockerd)
  --systemd                                 # boot systemd as the guest's main process; implies --privileged

# run options
  --commit NAME                             # save the disk if the command exits 0
  --timeout 60                              # kill at 60 s, exit 124
  --json                                    # one JSON object: stdout, stderr, exit, timings
  -i                                        # forward stdin to the command
  -t                                        # attach this terminal: interactive shell
  --max-output BYTES                        # cap on captured stdout and stderr (default 8 MiB)

hako commit ls | save SANDBOX NAME | rm NAME | resize NAME --size MIB
hako mcp [--allow-network] [--allow-pull] [--allow-mount-under DIR] ...   # MCP server on stdio
hako bench [--json]                         # boot / exec / stop timings
hako gc [--snapshots] [--quarantine]        # remove leftovers and rebuildable caches
```

Exit codes: the command's own code; `124` when it was killed at the timeout;
`125` when hako could not run it at all.

## Install

Apple Silicon and macOS 26 or later. No sudo, no developer account.

```bash
curl -fsSL https://raw.githubusercontent.com/las7/HakoVM/main/install.sh | sh
```

That downloads the latest release, checks its SHA-256, puts `hako` in
`~/.local/bin` and runs `hako setup`, which fetches a 28 MB Linux kernel built
from Apple's Containerization config and caches Apple's guest init plus alpine.
Everything lives under `~/.hako` (or `$HAKO_HOME`).

From source, with Xcode 26:

```bash
git clone https://github.com/las7/HakoVM && cd HakoVM
make install          # build, sign with the virtualization entitlement, copy to ~/.local/bin
hako setup
```

The Python client has no dependencies:

```bash
pip install "git+https://github.com/las7/HakoVM#subdirectory=python"
```

Upgrading from 0.3: install the new binary and run anything; the first run
fetches the new guest init (about 20 s, once). Existing commits keep working.
Read the [changelog](CHANGELOG.md) for the defaults that changed.

## Documentation

| Topic | Link |
|---|---|
| Using it from agents (MCP, Claude Code hook, Python, CLI JSON) | [docs/agents.md](docs/agents.md) |
| RL environments and evals | [docs/rl-environments.md](docs/rl-environments.md) |
| Security work: untrusted files, scripts and tools | [docs/security-applications.md](docs/security-applications.md) |
| Security model, what was tested, known limits | [docs/security.md](docs/security.md) |
| Performance and where the time goes | [docs/performance.md](docs/performance.md) |
| Dependencies: commit, mounts, images | [docs/dependencies.md](docs/dependencies.md) |
| Interactive shells, systemd and Docker | [docs/systemd-docker.md](docs/systemd-docker.md) |
| Architecture | [docs/architecture.md](docs/architecture.md) |
| Design for AI workloads | [docs/design.md](docs/design.md) |
| vs Docker, Apple container, Lima | [docs/comparison.md](docs/comparison.md) |
| Roadmap | [docs/roadmap.md](docs/roadmap.md) |
| Contributing | [CONTRIBUTING.md](CONTRIBUTING.md) |

## License

Apache License 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
