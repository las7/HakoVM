# Performance

Measured on an M4 MacBook, macOS 27.3, hako 0.4.0 (Containerization 0.58.0),
alpine 3.20, warm image cache. Wall-clock times include starting the `hako`
process.

## Summary

| Operation | Time |
|---|---|
| `hako run -- /bin/true`, fresh VM, end to end | p50 299 ms (277 ms at 1 vCPU / 256 MiB with `--lean`) |
| Boot to guest agent ready | p50 256 ms (2 vCPU / 1 GiB) |
| Command in a running sandbox, through MCP or the Python client | p50 8–13 ms, p90 13–17 ms |
| Command in a running sandbox, through `hako exec` (a new process each time) | p50 40 ms |
| `hako up` | ~0.5 s |
| Snapshot of a running sandbox (`hako commit save`) | ~70 ms |
| Stop | ~10 ms |
| `hako --help` | 12 ms |

The practical consequence: **a fresh VM per command costs ~300 ms, a command in
a VM that is already up costs ~10 ms.** For multi-step work (an agent session,
an RL episode) boot once and exec many times.

## What changed in 0.4.0

| | 0.3.0 | 0.4.0 |
|---|---|---|
| `hako run`, no share | p50 313 ms | p50 299 ms (unchanged within noise) |
| `hako run` with a writable share of 100,000 files | 643 ms | 365 ms |
| Host memory when the guest prints 400 MB (`--json`) | 1,494 MB | 84 MB |
| Eight first-ever runs of one image started together | 3 of 4 failed in the 0.3.0 test | 8 of 8 succeed |
| Many commands against one VM | not possible; ~300 ms each | ~10 ms each |

The share figure is the post-run scan for links that leave the share. It used
to stat every entry through Foundation; it now walks directories with
`readdir` and only looks at links.

## Boot

Boot to guest agent ready, 12 runs each:

| vCPUs | Memory | Other | p50 | min–max |
|---|---|---|---|---|
| 1 | 256 MiB | `--lean`, `quiet` | 234 ms | 203–238 |
| 1 | 256 MiB | | 244 ms | 218–280 |
| 1 | 1 GiB | | 238 ms | 232–265 |
| 2 | 1 GiB | default | 256 ms | 236–303 |
| 2 | 1 GiB | `quiet loglevel=0` | 262 ms | 230–278 |
| 4 | 4 GiB | | 284 ms | 257–303 |

VM size moves boot by about 50 ms from smallest to largest. Kernel command line
flags make no measurable difference.

### Where the time goes

From the guest's own log (`dmesg`) and a host trace (`HAKO_TRACE=1`):

| Phase | Approx. |
|---|---|
| Host: configure and start the VM | 70–90 ms |
| Kernel: boot to `init` (about 10 ms per virtio device probed) | 90 ms |
| Guest agent: connect to the host, mount the root disk, ready | 75 ms |
| Host: start the container's init process | 60 ms |

Everything in this table belongs to Virtualization.framework, the kernel or
Apple's guest agent. hako's own share of a run is the image lookup and the
`clonefile` of the root disk: 3 ms.

```mermaid
gantt
    dateFormat X
    axisFormat %L ms
    title One `hako run` (~300 ms)
    section host
    lookup + clone disk  :0, 3
    configure + start VM :3, 85
    section guest
    kernel boot          :85, 175
    agent + mounts       :175, 250
    section command
    start init, exec     :250, 285
    section teardown
    stop VM, clean share :285, 300
```

## Running many at once

Each VM is its own process tree and its own clone of the disk, so runs do not
share state and scale with cores and memory:

- 8 one-shot runs through one MCP server, 4 at a time: 0.83 s in total.
- 8 RL episodes (each boots a task VM and a judge VM, see
  [rl-environments.md](rl-environments.md)), 4 at a time: 4.0 s.

A parked sandbox costs about 35 MB in the hako process and about 300 MB
resident in the VM's own Virtualization.framework process (280 MB for a
256 MiB guest, 306 MB for a 1 GiB guest: the guest kernel touches most of a
small VM's memory at boot). Budget 0.3 GB of host memory per sandbox you keep
up.

## Levers still open

1. **Warm pool.** A sandbox booted ahead of time turns the 300 ms of
   `hako run` into the 10 ms of an exec. `hako up` already gives you this by
   hand; a pool would do it for one-shot runs. The share list is fixed when a
   VM is created, so a pool has to be keyed on it.
2. **Fewer virtio devices and a trimmed kernel.** Each probed device costs
   about 10 ms and the kernel config still carries drivers a sandbox never
   uses. Worth perhaps 30–50 ms.
3. **Skip the placeholder init.** Every sandbox starts `sleep infinity` as
   PID 1 before the first exec. Using the first command as init would save one
   round trip, ~10 ms, for one-shot runs.
4. **A long-lived socket for `hako exec`.** The 40 ms is mostly process start
   and connection setup on the host; MCP and the Python client already avoid
   it.

## Not available

Virtualization.framework can save and restore VM state, but the
Containerization framework does not expose it for these guests. If that
changes, restoring from a memory snapshot would replace both boot and the warm
pool. Until then, disk-level clones plus persistent sandboxes are the design.

## Reproduce

```bash
make build
.build/release/hako bench --execs 50            # boot, exec p50/p90, stop
HAKO_TRACE=1 .build/release/hako run -- true    # phase timings on stderr
hako run -- dmesg                               # the guest's view of its boot
```

Record `hako bench` before and after in any change to the boot or exec path.
