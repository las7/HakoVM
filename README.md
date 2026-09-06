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
  <a href="docs/architecture.md"><strong>Architecture</strong></a> · <a href="docs/design.md"><strong>Design</strong></a> · <a href="docs/performance.md"><strong>Performance</strong></a> · <a href="docs/roadmap.md"><strong>Roadmap</strong></a>
</p>

Boot a hardware-isolated Linux VM from any OCI image in about 300 ms, run
commands in it at ~10 ms each, throw it away. No daemon, no Docker, no root.
The guest has no network card unless you give it one.

```bash
make build                                  # swift build + codesign
.build/release/mvm pull                     # cache alpine:3.20
.build/release/mvm run --mount $PWD:/work -- /bin/sh -c 'ls /work'
```

```
$ mvm bench
rootfs prepare : 42 ms
boot to init   : 310 ms
exec p50/p90   : 11 / 12 ms  (n=20)
stop           : 8 ms
```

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
- **No NIC.** The guest has loopback only. Host access is exactly the mounts you declare.
- **No daemon, no root.** One signed binary. Images cache under `~/microvm/store`.

## CLI

```bash
mvm pull [image]                          # cache an image for offline boots
mvm run [opts] -- <cmd...>                # fresh VM, run one command, destroy
mvm run --mount /host/dir:/work -- ...    # share a directory
mvm run --cpus 1 --memory 256 -- ...      # size the VM
mvm run --kernel-arg quiet -- ...         # extra kernel command line
mvm bench [--execs N]                     # boot / exec / stop timings
```

## Requirements

- Apple Silicon, macOS 26 or later
- Xcode 26 / Swift 6.0 toolchain
- A Linux kernel with virtio built in (see [Setup](#setup))

## Setup

```bash
git clone https://github.com/las7/microvm && cd microvm

# Kernel (once). Kata Containers ships one with the right config.
mkdir -p kernel
curl -sSL -o /tmp/kata.tar.xz \
  https://github.com/kata-containers/kata-containers/releases/download/3.17.0/kata-static-3.17.0-arm64.tar.xz
tar -xf /tmp/kata.tar.xz -C /tmp ./opt/kata/share/kata-containers/
cp -L /tmp/opt/kata/share/kata-containers/vmlinux.container kernel/vmlinux-arm64

make build
.build/release/mvm bench
```

The guest init is Apple's prebuilt `vminit` image, pulled from GitHub's
container registry on first run. No Linux cross-build is needed.

The binary must carry the `com.apple.security.virtualization` entitlement.
`make build` ad-hoc signs it. No Apple developer account required.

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
