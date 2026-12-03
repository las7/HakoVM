# Dependencies: how software gets into a sandbox

The guest is offline by default and disposable by design, so "install it in
the VM" has to be a deliberate act. HakoVM gives you three ways, from most to
least persistent. Pick by how often the dependency set changes.

```mermaid
flowchart LR
    subgraph once["once, with --network"]
        I["image"] --> S["pip / npm / apk install"] --> CM["--commit deps"]
    end
    subgraph many["every task, offline"]
        CM -->|"clone"| T1["task 1"]
        CM -->|"clone"| T2["task 2"]
        CM -->|"clone"| T3["task N"]
    end
    subgraph layer["layer when needed"]
        CM -->|"--from deps --commit deps-ml"| CM2["deps-ml"]
    end
```

## 1. Commit: install once into the machine, boot from it forever

```bash
hako run --network --image python:3.12-alpine --commit py-deps -- pip install numpy pandas requests
hako run --from py-deps -- python3 analysis.py          # offline, deps present, ~1 s
```

`--commit NAME` saves the run's root filesystem after the command exits 0.
`--from NAME` boots a fresh copy-on-write clone of it. Commits layer:

```bash
hako run --from py-deps --network --commit py-deps-ml -- pip install torch
```

`py-deps` is untouched. Every boot from a commit gets its own clone, so ten
parallel agents from the same commit never see each other's writes.

Storage is APFS clones. A commit costs only the blocks that differ from its
parent, and a run costs only the blocks it writes. `du` will lie to you and
show the full logical size; `hako commit ls` shows the same. Real usage is the
delta.

A commit keeps the disk size it was made with. When it fills up, grow it:
`hako commit resize py-deps --size 8192` grows it in place, and
`--from py-deps --fs-size 8192` grows only that run's clone. Both need
e2fsprogs (`hako setup` installs it with Homebrew) and neither shrinks a disk.

This is the right tool for a project's toolchain: language runtime, compilers,
the big packages that change monthly.

## 2. Mounted caches and environments: share host directories

```bash
hako run --network --image python:3.12-alpine \
  --mount ./venv:/venv --mount ~/.cache/pip:/root/.cache/pip \
  -- /bin/sh -c 'python3 -m venv /venv && /venv/bin/pip install requests'
hako run --image python:3.12-alpine --mount ./venv:/venv --mount .:/work --cwd /work -- /venv/bin/python main.py
```

The venv lives on the host, so it survives the VM and is shared by every run
that mounts it. Same for `node_modules`, cargo's `target`, Go's module cache.

This is the right tool for project-level dependencies that change with the
lockfile, and for package caches you want warm across images.

Caveats: writes go through virtiofs, slower than the guest's own disk for
install-heavy steps. And a mounted directory is shared state: two concurrent
runs writing the same `node_modules` will race just as they would on the host.

## 3. Image: bake it in

```bash
hako run --image ghcr.io/you/agent-python:2026.09 -- ...
```

Any OCI image works. Build with `container build`, Docker, or `nix`, push to a
registry, point `--image` at it. HakoVM flattens it to ext4 once and clones it
per run, so a big image costs nothing after the first boot.

This is the right tool when a team shares one environment, or for CI where
the image is the contract.

## Which one, quickly

| Changes how often | Use |
|---|---|
| Rarely (runtime, toolchain) | commit, or image |
| With the lockfile | mounted venv / node_modules |
| Every run (the code under test) | mounted workspace |
| Never, shared across a team | image in a registry |

## What is deliberately not offered

- **Installing into a running VM and keeping it.** A sandbox is destroyed on
  exit. If you want state, say so with `--commit`.
- **Network by default.** Every install above needed `--network` explicitly.
  The run that uses the dependencies did not.
- **Sharing a writable rootfs between concurrent VMs.** Clones only. Two VMs on
  one ext4 file would corrupt it.

## Roadmap

- `hako commit` from a running sandbox via the socket API, so an agent can
  snapshot mid-task.
- Content-addressed commits with garbage collection.
- Egress allowlists so `--network` can mean "PyPI and npm only".
