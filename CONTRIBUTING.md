# Contributing

## Build

```bash
make build      # swift build -c release + ad-hoc codesign
make sign       # re-sign after a plain `swift build`
make clean
```

You need Apple Silicon, macOS 26, and a kernel at `kernel/vmlinux-arm64`
(see the README). CI only compiles; it cannot boot VMs on GitHub's runners.

## Layout

```
Sources/hako/
  Hako.swift     # CLI: pull, run, bench
  Env.swift     # paths, ContainerManager factory, Writer helpers
signing/        # entitlements
docs/           # architecture, design, performance, roadmap
```

## Conventions

- Pin the Containerization framework to an exact version in `Package.swift`.
  Its API moves between releases.
- Every change to boot or exec paths gets a `hako bench` before/after in the PR.
- Networking stays off by default. Anything that gives the guest a NIC needs a
  design note first.
- Commit messages: short imperative subject, body explains why.
