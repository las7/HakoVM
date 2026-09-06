# microvm

Firecracker-style microVM runtime for macOS, built on Apple's Containerization
framework. Target use: sandboxing AI agent workloads (coding agents, code
interpreters, browser agents, eval runs).

## Status: v0, VM layer only

- Boots a Linux microVM from any OCI image via Virtualization.framework.
- Guest has no NIC (loopback only). All host access is via explicit virtiofs mounts.
- Kernel: kata 3.17.0 arm64 `vmlinux.container` at `kernel/vmlinux-arm64`.
- Guest init: Apple's prebuilt `ghcr.io/apple/containerization/vminit:0.44.0`.

Measured on M4, macOS 26.4, alpine 3.20, warm image cache:
boot ~440 ms, exec ~10 ms p50, stop ~10 ms.

## Setup

    # kernel (once)
    mkdir -p kernel && curl -sSL -o /tmp/kata.tar.xz \
      https://github.com/kata-containers/kata-containers/releases/download/3.17.0/kata-static-3.17.0-arm64.tar.xz
    tar -xf /tmp/kata.tar.xz -C /tmp ./opt/kata/share/kata-containers/
    cp -L /tmp/opt/kata/share/kata-containers/vmlinux.container kernel/vmlinux-arm64

    make build          # swift build + ad-hoc codesign with virtualization entitlement
    .build/release/mvm pull
    .build/release/mvm bench
    .build/release/mvm run --mount $PWD:/work -- /bin/sh -c 'ls /work'

Requires Apple Silicon and macOS 26. The binary must be signed with
`com.apple.security.virtualization`; `make sign` does this ad-hoc.

## Next

1. Warm pool + acquire/release over a Unix socket.
2. vsock-only egress through a host-side userspace TCP stack with hostname allowlists.
3. Commit/fork of prepared rootfs via APFS clones.
4. MCP server + Claude Code PreToolUse hook.
