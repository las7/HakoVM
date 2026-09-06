# hako

Firecracker-style microVM runtime for macOS, built on Apple's Containerization
framework. Purpose: disposable, hardware-isolated sandboxes for AI agent
workloads. Swift 6, Apple Silicon, macOS 26+.

## Architecture

```
Sources/hako/
  Hako.swift    # ArgumentParser CLI: Setup, Pull, Run, Bench
  Env.swift    # Env (paths, ContainerManager factory), BufferWriter,
               # HandleWriter (Writer impls), Clock
signing/vz.entitlements   # com.apple.security.virtualization
kernel/vmlinux-arm64      # gitignored; Kata 3.17.0 kernel
docs/                     # architecture, design, performance, comparison, roadmap
hooks/claude-code-bash.py # PreToolUse hook: Bash → hako run
scripts/isobench.sh       # cross-runtime benchmark (docker/container/lima)
install.sh                # curl | sh installer, pulls latest GitHub release
```

Stack: hako → Containerization (ContainerManager, LinuxContainer, exec over
vsock gRPC) → Virtualization.framework. Guest init is Apple's prebuilt
`ghcr.io/apple/containerization/vminit:<framework version>`; no Linux build.

## Key facts

- Framework pinned `exact: "0.44.0"` in Package.swift. Bump deliberately;
  the vminit image reference in Env.swift must match the framework version.
- Binary must be codesigned with the virtualization entitlement or VM creation
  fails. `make build` does it. After a bare `swift build`, run `make sign`.
- Networking is off by default. `--network` builds a `VmnetNetwork` (macOS 26
  API; Package.swift declares `.macOS("26.0")`) and sets DNS. Works with the
  ad-hoc signature, no vmnet entitlement needed.
- Short image names are normalized Docker-style in `Env.normalize`
  (`python:3.12-alpine` → `docker.io/library/python:3.12-alpine`). The
  framework rejects unqualified refs.
- `hako setup` downloads the Kata tarball and extracts the whole
  `kata-containers/` dir; `vmlinux.container` is a relative symlink, so
  extracting it alone yields a dangling link.
- `hooks/claude-code-bash.py` is a PreToolUse hook returning `updatedInput`;
  test it by piping a JSON tool call into it and running the printed command.
- `run` strips a leading `--` from the passthrough args; ArgumentParser leaves
  it in.
- zsh is the shell here. Word-splitting loops need `bash` or an array.

## Build & test

```bash
make build
.build/release/hako bench --execs 20         # boot ~300ms, exec ~10ms expected
.build/release/hako run --mount /tmp/x:/work -- /bin/sh -c 'ls /work'
```

There are no unit tests yet. `bench` is the regression check; record numbers
in PRs touching boot or exec.

## Reference source

Apple's framework source, including the `cctl` example client this was
modelled on, is at https://github.com/apple/containerization. Read
`Sources/cctl/RunCommand.swift` and `Sources/Containerization/ContainerManager.swift`
before touching the boot path.
