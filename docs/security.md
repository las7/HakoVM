# Security model and red-team results

## The boundary

```mermaid
flowchart LR
    subgraph host["macOS host (your user, no root)"]
        H1[hako process]
        H2["~/.hako/store/containers/&lt;id&gt;/rootfs.ext4<br/>(private clone)"]
        H3["shared dirs you passed with --mount"]
        H4["everything else on the host"]
    end
    subgraph vm["Virtualization.framework VM"]
        K[Linux kernel]
        I["vminitd (guest agent)"]
        P["your command"]
    end
    H1 -- "vsock: exec, stdio, signals" --> I
    I --> P
    H2 -- "virtio-blk" --> K
    H3 -- "virtiofs" --> K
    H4 -. "no path" .- vm
    style H4 fill:#eee,stroke:#999,color:#666
```

What crosses the line is exactly three things: the vsock control channel to
the guest agent, the private rootfs block device, and the virtiofs shares you
named. There is no network device unless you pass `--network`, no serial
console to a host pty, no clipboard, no shared kernel.

A guest process runs as root inside the VM. That is root over a kernel that
has nothing but a clone of its own disk and the directories you chose.

## What was tested

All tests run against v0.3.0 on macOS 26.4, M4. Scripted in
`scripts/redteam.sh`.

### From inside the guest

| # | Attempt | Result |
|---|---|---|
| G1 | List `/Users`, `/Volumes`, walk `..` above a share | Not present. `..` at a share root stays inside the share. |
| G2 | Read raw `/dev/vda` (initfs) and `/dev/vdb` (rootfs); mount them | Readable, which is harmless: initfs is Apple's public image and rootfs is the guest's own clone. `mount` denied. |
| G3 | vsock to host CID 2 on common ports, and to CIDs 1 and 3 | Connection reset on all. Only the framework's agent port is wired. |
| G4 | Plant symlinks in a share pointing to host paths (`/etc/passwd`, `../secret`) | **Found**: the host followed them afterwards. **Fixed**: after each run, symlinks in a share that resolve outside it are removed and reported. Relative links inside the share are kept. |
| G5 | Fill the rootfs past its size | Stops at `--fs-size`. Host file is sparse. |
| G6 | Fork bomb plus CPU spin under `--timeout` | **Found**: the guest agent starved and the wait never returned. **Fixed**: host-side deadline on the wait, bounded kill, hypervisor-level force stop, plus a CLI watchdog at timeout + 30 s. Terminates in about timeout + 3 s. |
| G7 | Allocate 2 GB in a 256 MiB guest | Guest `MemoryError`. Host unaffected. |

### From the host side (CLI and agent inputs)

| # | Attempt | Result |
|---|---|---|
| H1 | `--commit ../../../tmp/evil`, `/tmp/x`, `.hidden` | **Found**: no validation. **Fixed**: names are one path segment, `[A-Za-z0-9._-]`, no leading dot or dash. |
| H2 | Hostile command text through the Claude Code hook (quotes, `$( )`, backticks) | Passed through verbatim; nothing executed on the host. |
| H3 | `kill -9` hako mid-run | **Found**: run directory leaked. **Fixed**: pid file per run, stale runs reaped on the next invocation. VM itself dies with the process. |
| H4 | MCP tool asks for `network` or extra `mounts` | Refused unless the server was started with `--allow-network` / `--allow-mounts`. |

## Known limits, not fixed

- **A shared directory is shared.** Anything you `--mount` read-write can be
  modified by the guest, including project files an agent then commits. Mount
  the least you can. Read-only shares are on the roadmap.
- **Host disk through a share.** A guest can fill the host disk by writing into
  a mounted directory. Quotas are on the roadmap.
- **`--network` is all or nothing.** With it, the guest can reach anything the
  host can. Hostname allowlists through a host-side proxy are the next major
  milestone. Until then, install with network, commit, run without.
- **Denial of service on the host's CPU.** A spinning guest consumes its vCPUs.
  Use `--timeout` and size `--cpus` for the task.
- **Timeout teardown is best effort.** In ~20 traced runs it terminated within
  three seconds of the deadline. One earlier untraced run hung; the watchdog
  now bounds that at timeout + 30 s for the CLI. For the MCP server, a wedged
  run would hold one VM until the server restarts.
- **Apple's stack is the trust root.** A bug in Virtualization.framework or in
  `vminitd` is outside what this project can fix.

## Reporting

Open a private security advisory on the GitHub repository for anything that
lets a guest process reach the host beyond the mounts and the agent channel.
