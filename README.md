<p align="center">
  <h1 align="center">microvm</h1>
</p>

<p align="center">
  <strong>Firecracker-class microVMs for macOS. Built for AI agents.</strong>
</p>

<p align="center">
  <a href="https://github.com/las7/microvm/actions"><img src="https://github.com/las7/microvm/actions/workflows/build.yml/badge.svg" alt="Build"></a>
  <a href="https://github.com/las7/microvm/blob/main/LICENSE"><img src="https://img.shields.io/badge/license-Apache%202.0-blue" alt="License"></a>
  <img src="https://img.shields.io/badge/platform-macOS%2026%20%7C%20Apple%20Silicon-lightgrey" alt="Platform">
  <img src="https://img.shields.io/badge/swift-6.0-orange" alt="Swift">
</p>

<p align="center">
  <a href="#install"><strong>Install</strong></a> · <a href="docs/comparison.md"><strong>vs Docker / Apple container / Lima</strong></a> · <a href="docs/design.md"><strong>Design</strong></a> · <a href="docs/performance.md"><strong>Performance</strong></a> · <a href="docs/roadmap.md"><strong>Roadmap</strong></a>
</p>

Boot a hardware-isolated Linux VM from any OCI image in about 300 ms, run
commands in it at ~10 ms each, throw it away. No daemon, no Docker, no root.
The guest has no network card unless you give it one.

```bash
curl -fsSL https://raw.githubusercontent.com/las7/microvm/main/install.sh | sh
mvm run --mount $PWD:/work --cwd /work -- python3 -c 'print("hello from a VM")'
```

```
$ mvm bench
rootfs prepare : 42 ms
boot to init   : 310 ms
exec p50/p90   : 11 / 12 ms  (n=20)
stop           : 8 ms
```

| Fresh env → first command | Exec in running env | Isolation layer RSS |
|---|---|---|
| **~360 ms** (Docker: ~200, Apple `container`: ~900, Lima: 12 s) | **8 ms** (Lima: 48, Docker: 75, Apple: 93) | **~20 MB** per VM (Docker Desktop: ~430) |

Full numbers and caveats in [docs/comparison.md](docs/comparison.md).

## Why microvm?

Firecracker needs KVM, so it does not run on a Mac. Docker Desktop, OrbStack
and Lima give you one big shared VM. Apple's `container` CLI is close, but it
is a general container tool with a daemon and a network stack you may not want.

microvm is a thin Swift runtime on Apple's open-source
[Containerization](https://github.com/apple/containerization) framework, shaped
for one job: giving an AI agent a disposable machine it cannot escape from.

| | Docker / OrbStack | Apple `container` | microvm |
|---|---|---|---|
| Isolation boundary | shared kernel | per-container VM | per-sandbox VM |
| Boot from OCI image | n/a | ~0.9 s | ~0.3 s |
| Guest network by default | yes | yes | **none** |
| Daemon | yes | yes | no |
| Root / sudo | Docker: yes | install only | no |
| Designed for | dev containers | dev containers | agent sandboxes |

## What it does today

- **Boots a Linux microVM** from any OCI image via Virtualization.framework.
- **Runs commands** over vsock with streamed stdout/stderr and exit codes.
- **Shares host directories** into the guest with virtiofs, read-write.
- **No NIC by default.** Loopback only. Host access is exactly the mounts you declare.
  `--network` opts one run into a NAT interface.
- **No daemon, no root.** One signed binary. Images cache under `~/microvm/store`.
- **Claude Code hook** that routes every Bash call into a VM with only the project mounted.

## Using it for AI work

**Code interpreter.** Run model-generated code, get stdout, exit code and files back.
The guest cannot reach the network or any host path you did not mount.

```bash
mvm run --image python:3.12-alpine --mount ./out:/work --cwd /work -- python3 /work/task.py
echo "exit=$?"; cat out/result.json
```

**Dependencies.** The guest is offline by default, so install once with
`--network` into a mounted directory, then every later run reuses it offline:

```bash
mvm run --network --image python:3.12-alpine --mount ./venv:/venv --mount ~/.cache/pip:/root/.cache/pip \
  -- /bin/sh -c 'python3 -m venv /venv && /venv/bin/pip install requests rich'
mvm run --image python:3.12-alpine --mount ./venv:/venv --mount .:/work --cwd /work -- /venv/bin/python main.py
```

Same pattern works for `npm` with `node_modules`, `cargo` with `target`, `apk`
with a mounted overlay. Baking deps into an image and pointing `--image` at it
also works with any registry. Commit/fork of a prepared rootfs is on the
[roadmap](docs/roadmap.md) so this becomes one command.

**Claude Code.** Put every Bash call the agent makes inside a VM. Add to
`.claude/settings.json`:

```json
{"hooks": {"PreToolUse": [{"matcher": "Bash",
  "hooks": [{"type": "command", "command": "python3 ~/microvm/hooks/claude-code-bash.py"}]}]}}
```

The project directory is mounted at the same path, so the agent's relative and
absolute paths keep working. `MVM_IMAGE`, `MVM_NETWORK=1` and `MVM_MOUNT`
tune it. Round trip per command is about 0.7 s including the boot; a warm pool
is next on the roadmap to bring that to the exec latency.

**Agent SDK / any language.** Shell out to `mvm run`. Exit code and stdio are
passed through unchanged. A Unix-socket API with `acquire`/`exec`/`release` is
the next milestone.

## CLI

```bash
mvm setup                                 # one-time: kernel + guest init + alpine
mvm pull [image]                          # cache an image for offline boots
mvm run [opts] -- <cmd...>                # fresh VM, run one command, destroy
mvm run --image python:3.12-alpine -- ... # any OCI image; short names resolve like Docker
mvm run --mount /host/dir:/work -- ...    # share a directory (repeatable)
mvm run --network -- ...                  # give this run a NAT interface
mvm run --cpus 1 --memory 256 -- ...      # size the VM
mvm run --kernel-arg quiet -- ...         # extra kernel command line
mvm bench [--execs N]                     # boot / exec / stop timings
```

## Install

Apple Silicon and macOS 26 or later. No sudo, no developer account.

```bash
curl -fsSL https://raw.githubusercontent.com/las7/microvm/main/install.sh | sh
```

That drops `mvm` in `~/.local/bin` and runs `mvm setup`, which downloads a
Linux kernel from the Kata Containers project and caches Apple's guest init
plus alpine. About 300 MB of downloads, once.

From source, with Xcode 26:

```bash
git clone https://github.com/las7/microvm && cd microvm
make install          # build, sign with the virtualization entitlement, copy to ~/.local/bin
mvm setup
```

## Where it is going

microvm is being built around six agent workloads: coding-agent shell, code
interpreter, parallel fan-out, browser agent, eval runs, and hosting untrusted
MCP servers. The [design doc](docs/design.md) describes the primitives that
serve them: profiles, warm pools, host-terminated egress with hostname
allowlists, a credential broker, and commit/fork of prepared rootfs images.

See the [roadmap](docs/roadmap.md) for order and status.

## Documentation

| Topic | Link |
|---|---|
| Architecture | [docs/architecture.md](docs/architecture.md) |
| Design for AI workloads | [docs/design.md](docs/design.md) |
| Performance and tuning | [docs/performance.md](docs/performance.md) |
| Roadmap | [docs/roadmap.md](docs/roadmap.md) |
| Contributing | [CONTRIBUTING.md](CONTRIBUTING.md) |

## License

Apache License 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
