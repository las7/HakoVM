# microvm

Firecracker-style microVM runtime for macOS, built on Apple's Containerization
framework. Purpose: disposable, hardware-isolated sandboxes for AI agent
workloads. Swift 6, Apple Silicon, macOS 26+.

## Architecture

```
Sources/mvm/
  MVM.swift    # ArgumentParser CLI: Pull, Run, Bench
  Env.swift    # Env (paths, ContainerManager factory), BufferWriter,
               # HandleWriter (Writer impls), Clock
signing/vz.entitlements   # com.apple.security.virtualization
kernel/vmlinux-arm64      # gitignored; Kata 3.17.0 kernel
docs/                     # architecture, design, performance, roadmap
```

Stack: mvm → Containerization (ContainerManager, LinuxContainer, exec over
vsock gRPC) → Virtualization.framework. Guest init is Apple's prebuilt
`ghcr.io/apple/containerization/vminit:<framework version>`; no Linux build.

## Key facts

- Framework pinned `exact: "0.44.0"` in Package.swift. Bump deliberately;
  the vminit image reference in Env.swift must match the framework version.
- Binary must be codesigned with the virtualization entitlement or VM creation
  fails. `make build` does it. After a bare `swift build`, run `make sign`.
- Networking is off (`network: nil`, `networking: false`). Guest has loopback
  only. Do not add a NIC without a design note.
- `run` strips a leading `--` from the passthrough args; ArgumentParser leaves
  it in.
- zsh is the shell here. Word-splitting loops need `bash` or an array.

## Build & test

```bash
make build
.build/release/mvm bench --execs 20         # boot ~300ms, exec ~10ms expected
.build/release/mvm run --mount /tmp/x:/work -- /bin/sh -c 'ls /work'
```

There are no unit tests yet. `bench` is the regression check; record numbers
in PRs touching boot or exec.

## Reference source

Apple's framework source, including the `cctl` example client this was
modelled on, is at https://github.com/apple/containerization. Read
`Sources/cctl/RunCommand.swift` and `Sources/Containerization/ContainerManager.swift`
before touching the boot path.
