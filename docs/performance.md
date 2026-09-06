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

```mermaid
gantt
    dateFormat X
    axisFormat %L ms
    title One `hako run` on python:3.12-alpine from a commit (~450 ms total)
    section host
    clone rootfs        :0, 1
    VZ configure+start  :1, 100
    section guest
    kernel boot         :100, 200
    vminitd + mounts    :200, 245
    section command
    exec /bin/true      :245, 253
    section teardown
    stop VM             :253, 263
```

## Where the time goes

From the guest's own clock at first exec (`/proc/uptime` ≈ 0.29 s):

| Phase | Approx. |
|---|---|
| Host: VZ configuration and VM start | 100 ms |
| Kernel: boot to virtio devices ready | 110 ms |
| Guest: `vminitd` up, rootfs mounted, gRPC ready, init process spawned | 180 ms |

VM sizing barely moves this. The floor is kernel and init work.

## Applied so far

| Change | Boot before → after | Notes |
|---|---|---|
| `--lean`: no overhead vCPU/RAM, 4 mounts instead of 7, no masked paths | ~280 → ~250 ms | opt-in flag; sandbox-shaped guests don't need cgroup2/sysfs/mqueue |
| Apple Containerization kernel config instead of Kata's | ~250 → ~225 ms | guest reaches init 40 ms sooner; 28 MB vs 290 MB download |
| Base ext4 per image + APFS clone per run | rootfs prepare 145 → 0 ms (python image) | also what makes `--commit`/`--from` free |

Together, python:3.12-alpine from a commit: 1 ms prepare, ~240 ms boot,
8 ms exec, 453 ms for the whole bench including stop.

## Levers still open, in order of expected payoff

1. **Warm pool.** Hides boot entirely. Acquire becomes a queue pop, well under
   1 ms. Costs memory per parked VM: ~30 MB guest RSS for alpine at idle, plus
   host-side overhead. This is the first thing on the roadmap.

2. **Skip the placeholder init.** Every sandbox spawns `sleep infinity` as
   PID 1 before the first exec. Treating the first exec as the init process
   saves one process spawn round trip, ~10 ms.

3. **Kernel command line and config.** The Apple config still enables things
   an agent sandbox never uses (sound, input, most filesystems). A further
   trimmed config plus `quiet` could take kernel time under 50 ms. Diminishing.

4. **Persistent shell per sandbox.** Exec at ~10 ms is a gRPC round trip plus a
   process spawn in the guest. For agents that issue many tiny commands, a
   long-lived `sh` with a sentinel protocol gets under 2 ms. Trades exit-code
   cleanliness for speed; keep both paths.

5. **Smaller guest images.** A busybox-only rootfs boots the same but unpacks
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
