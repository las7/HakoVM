# How microvm compares on macOS

Every option for isolating code on a Mac makes a different trade between
boundary strength, startup time, and how much machinery you carry around.
Numbers below were measured on one M4 MacBook, macOS 26.4, same day, same
alpine 3.20 image. Timings include process launch; treat them as relative.

## Fresh environment to first command

"How long until an agent's first command runs in a *brand new* isolated
environment." This is the number that matters for disposable sandboxes.

| Runtime | Boundary | ms (5 runs) |
|---|---|---|
| bare process | none | 18 18 17 17 17 |
| `sandbox-exec` | macOS seatbelt, same kernel | 30 28 29 27 23 |
| Docker Desktop `run --rm` | Linux namespaces in one shared VM | 330 188 206 194 208 |
| **microvm** `mvm run` | **new VM, own kernel** | 483 357 409 358 362 |
| Apple `container run --rm` | new VM, own kernel | 1251 885 935 942 862 |
| Lima `limactl start` | new VM, full distro | 12,110 |

Docker is faster because it does not boot anything: its VM has been running
since the app launched, and a "new container" is a namespace inside it. Every
container shares that one kernel. microvm boots a fresh kernel each time and is
still within 2x of Docker, and 2.5x faster than Apple's own CLI doing the same
thing.

## Command latency inside a running environment

"How long does each subsequent command take." Agents issue hundreds of these.

| Runtime | p50 ms |
|---|---|
| **microvm** exec over vsock | **8** |
| Lima `limactl shell` (ssh) | 48 |
| Docker `docker exec` | 75 |
| Apple `container exec` | 93 |

microvm talks straight to the guest init over vsock from the same process.
The others go through a daemon or an ssh handshake first.

## Memory of the isolation layer

Host-side resident memory with one idle sandbox up.

| Runtime | Host RSS |
|---|---|
| **microvm**, one VM | **~20 MB** (physical footprint) |
| Lima hostagent | ~35 MB |
| Apple `container` daemons + runtime | ~85 MB |
| Docker Desktop backend + UI | ~430 MB |

Guest memory is separate and set per sandbox; alpine idles at ~30 MB inside.

## What the numbers do not show

**Boundary.** `sandbox-exec` and Docker share a kernel with whatever they are
isolating. A kernel bug is a full escape. microvm, Apple `container` and Lima
put a hypervisor between the guest and the host. Only microvm ships with no
NIC by default, so a compromised guest has nothing to talk to except the
mounts you gave it.

**Daemons.** Docker, Apple `container`, Lima and OrbStack all keep a resident
service. microvm is a single binary; when your command exits, nothing is left
running.

**Root.** Docker Desktop needs privileged helpers. Apple `container` needs
`sudo` to install. microvm runs entirely as your user, including the install.

**Shape.** The others are container or VM *tools* for developers. microvm is a
*runtime* for programs: its API is acquire, exec, release, and the roadmap is
warm pools, hostname-level egress policy and a credential broker, none of
which the general tools are trying to be.

## When to use something else

- You want a long-lived dev VM with a full distro and ssh: **Lima** or **OrbStack**.
- You need Docker Compose, Kubernetes, or x86 images with volumes: **Docker Desktop** or **Apple `container`**.
- You only need to keep a trusted process from touching files, with no VM cost: **`sandbox-exec`**.
- You need memory snapshots and restore in tens of milliseconds: nothing on
  macOS does this today. Run Linux with Firecracker.

## Reproduce

```bash
git clone https://github.com/las7/microvm && cd microvm && make build
bash scripts/isobench.sh      # needs docker, container, lima on PATH for those rows
```
