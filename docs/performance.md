# Performance

Measured on an M4 MacBook, macOS 26.4, alpine 3.20, warm image cache,
Kata 3.17.0 kernel. Five runs each, boot-to-init in milliseconds.

| vCPUs | Memory | Boot (5 runs) |
|---|---|---|
| 1 | 128 MiB | 276 277 304 270 274 |
| 1 | 256 MiB | 270 289 288 278 273 |
| 2 | 1 GiB | 314 311 287 330 280 |
| 4 | 4 GiB | 326 361 310 375 325 |

Exec latency for `/bin/true` through vsock: p50 11 ms, p90 12 ms. Stop: 8 ms.

Kernel command line flags `quiet`, `loglevel=0`, `mitigations=off`, `nokaslr`
and `init_on_alloc=0` made no measurable difference.

## Where the time goes

From the guest's own clock at first exec (`/proc/uptime` ≈ 0.29 s):

| Phase | Approx. |
|---|---|
| Host: VZ configuration and VM start | 100 ms |
| Kernel: boot to virtio devices ready | 110 ms |
| Guest: `vminitd` up, rootfs mounted, gRPC ready, init process spawned | 180 ms |

VM sizing barely moves this. The floor is kernel and init work.

## Levers, in order of expected payoff

1. **Warm pool.** Hides boot entirely. Acquire becomes a queue pop, well under
   1 ms. Costs memory per parked VM: ~30 MB guest RSS for alpine at idle, plus
   host-side overhead. This is the first thing on the roadmap.

2. **Custom kernel.** The Kata kernel is a general-purpose 14 MB build with
   drivers for hardware we never expose. Apple ships a minimal config in the
   framework's `kernel/` directory tuned for exactly this device set. Expected:
   kernel phase from ~110 ms to ~50 ms, smaller memory footprint. Needs a Linux
   build environment, which the `container` CLI provides.

3. **Trim the guest phase.** `vminitd` sets up a full OCI-style mount namespace
   (proc, sys, dev, cgroups, masked paths). For an interpreter profile most of
   that is unnecessary. Options: fewer default mounts via `LinuxContainer.
   Configuration.mounts`, and skipping the placeholder init process by treating
   the first `exec` as init. Expected: 180 ms to under 100 ms.

4. **APFS clone for rootfs.** Rootfs prepare is already ~40 ms warm. Replacing
   the copy with `clonefile` makes it ~1 ms and copy-on-write, which is also
   what commit/fork needs.

5. **Persistent shell per sandbox.** Exec at ~10 ms is a gRPC round trip plus a
   process spawn in the guest. For agents that issue many tiny commands, a
   long-lived `sh` with a sentinel protocol gets under 2 ms. Trades exit-code
   cleanliness for speed; keep both paths.

6. **Smaller guest images.** A busybox-only rootfs boots the same but unpacks
   faster and uses less page cache. Matters for fan-out density, not latency.

## Not available

Virtualization.framework can save and restore VM state on recent macOS, but
the Containerization framework does not expose it and its device support for
Linux guests is restricted. If that changes, Firecracker-style restore from
snapshot would replace the warm pool. Until then, disk-level fork plus a pool
is the design.

## Reproduce

```bash
make build
.build/release/hako bench --cpus 1 --memory 256 --execs 50
```
