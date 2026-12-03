# Security model

## The boundary

```mermaid
flowchart LR
    subgraph host["macOS host (your user, no root)"]
        H1[hako process]
        H2["~/.hako/store/containers/&lt;id&gt;/rootfs.ext4<br/>(private clone)"]
        H3["directories you passed with --mount"]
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
    H3 -- "virtiofs (read-only when :ro)" --> K
    H4 -. "no path" .- vm
    style H4 fill:#eee,stroke:#999,color:#666
```

Three things cross the line: the vsock control channel to the guest agent, the
private disk, and the directories you named. There is no network device unless
you pass `--network`, no clipboard, no shared kernel.

## What hako assumes

**Everything inside the VM is hostile.** The command runs as root over its own
kernel. It can replace any guest binary, lie in its output, and return any exit
code. hako therefore treats as attacker-controlled:

- stdout, stderr and the exit code;
- every byte and every file name in a writable share;
- anything the guest agent reports.

Controls only count when the host enforces them. The ones hako relies on:

| Control | Enforced by |
|---|---|
| No host path is visible except the shares | Virtualization.framework |
| A `:ro` share cannot be written | Virtualization.framework (the share is read-only on the host side, not just mounted read-only in the guest) |
| No network without `--network` | no network device is attached |
| Timeouts | host-side deadline, then a stop at the hypervisor |
| Captured output is bounded | hako, on the host |
| Links out of a share are removed; protected files are put back | hako, on the host, after the VM has stopped |
| MCP policy (network, mounts, images, sizes, commit names) | hako, before any VM starts |

## The share guard

A writable share is the one place a guest can leave something behind on your
Mac. Two kinds of leftovers turn "the agent edited my project" into "code ran
on my Mac":

1. **Links that point out of the share.** A host tool that later reads or
   writes through one touches a file the guest never had access to. After each
   run hako removes every link in a writable share that leads outside it,
   including links to names that do not exist yet (a later write would create
   them). Links that stay inside the share are kept, and so are outward links
   that were there before the run and that nothing changed during it (a
   virtualenv's `python`, for example). hako tells them apart by the inode
   change time, which creating, renaming or retargeting a link updates and no
   program can set; on file systems other than APFS and HFS+ every outward
   link is removed.

2. **Files host tools obey without being asked.** `git status` runs the program
   named by `core.fsmonitor` in `.git/config`; any git command runs
   `.git/hooks`; editors and agents load project settings. hako records these
   paths before the VM starts and puts them back after it stops:

   `.git/config`, `.git/config.worktree`, `.git/commondir`, `.git/hooks`,
   submodule configs and hooks under `.git/modules`, `.git` itself when it is a
   file, `.claude/settings.json`, `.claude/settings.local.json`, `.mcp.json`,
   `.vscode/settings.json`, `.vscode/tasks.json`, `.cursor/mcp.json`.

   Edits to `.git/config` that cannot run anything are kept, so ordinary git
   use in the guest works: branch tracking (`branch.*.remote`, `merge`,
   `rebase`), `user.name` and `user.email`, and what `git init` writes. A
   config hako cannot parse with certainty is treated as dangerous.

   Whatever hako replaces is copied to `~/.hako/quarantine/<time>-<id>/` first
   (without execute bits), so nothing is lost if the change was yours, and you
   can read what the guest tried to plant. `hako gc --quarantine` clears it.
   Directories the guest locked (no read or search permission) are opened up
   for their owner first. A path hako cannot put back is reported as `COULD
   NOT BE PUT BACK`; check it before running git or other tools there.

3. **Git directories deeper in the share.** git obeys the nearest git
   directory, so a `.git` planted in a subdirectory, or a new submodule, works
   like the project's own. After the run hako looks for git directories
   anywhere in a writable share. In one the guest created or changed, the
   config keeps only what `git clone`, `git submodule` and `git worktree`
   write (remotes without transport helpers, branches, a work tree inside the
   share) and the hooks written during the run are removed. Both are copied to
   the quarantine first.

Add paths with `--protect PATH` (relative to the share), for example files that
steer agents (`CLAUDE.md`, `AGENTS.md`) or that your tools run (`.envrc`). Turn
the guard off with `--no-protect`.

**Several sandboxes on one share.** The first sandbox to share a directory
records its protected paths. The clean-up runs when the last sandbox that uses
the directory, or one inside or around it, has stopped; until then `hako down`
says it waits. A later sandbox never records what an earlier guest wrote as
yours.

**If hako is killed** (or crashes) the clean-up still runs: each hako that
shares a writable directory starts a small watcher process, which does it
seconds after hako exits. `hako gc` does it too, and the next run prints what
was put back. The record of who uses which share is in `~/.hako/run/shares/`.

The MCP server refuses a requested mount that lies inside a directory another
running sandbox shares writable: that guest could replace a parent directory
with a link between the server's check and the VM opening the path.

The guard has limits. Read them before relying on it:

- **It acts when the VM stops, not while it runs.** A host tool that reads a
  protected file during the run sees what the guest wrote. An editor that
  polls `git status` every few seconds is such a tool. For a persistent
  sandbox (`hako up`, MCP `sandbox_start`) "during the run" means until
  `hako down`. If that matters, share the project `:ro`.
- **Deeper in the share, only git is covered.** Settings files of other tools
  in subdirectories (`sub/.claude/settings.json`, `sub/.vscode/tasks.json`)
  are not, unless you add them with `--protect`.
- **It does not judge your code.** A guest can edit `Makefile`,
  `package.json` or a test file, and you may run them later. That is what a
  writable share is. Review what an agent changed before you run it; `git diff`
  shows everything outside `.git`.

Sharing your home directory, a parent of it, or `/` read-write is refused by
the MCP server and the Claude Code hook, and warned about by the CLI: the guest
would get your SSH keys and shell startup files.

## What was tested

Run on an M4, macOS 27.3, Containerization 0.58.0. `scripts/redteam.sh` repeats
the scripted checks and exits non-zero on any failure (`make redteam`); all pass
on the current `main`, 2 of them (G13, H6) fail on 0.4.0, and 6 fail on 0.3.0.

### Found in 0.3.0 and fixed in 0.4.0

| # | What an attacker in the guest (or a model driving the MCP server) could do | Fix |
|---|---|---|
| S1 | **Run code on the Mac through the project's git config.** With a writable project share (the Claude Code hook's default), a command in the VM appended `core.fsmonitor` to `.git/config`; the next `git status` on the host ran the planted script as the user. Hooks and tool settings worked the same way. | The share guard above. |
| S2 | **Redirect a later host write.** Links to files that did not exist yet survived the post-run sweep when the share was outside `/tmp` and `/var`, so a host tool writing "into the project" created a file elsewhere. | Links are resolved the way the kernel resolves them, including a missing tail. |
| S3 | **Exhaust host memory.** Captured output was unbounded: a guest printing 400 MB grew the hako process to 1.5 GB. | Output is capped (8 MiB for `--json`, 256 KiB per stream for MCP, both adjustable); the first and last halves are kept and the gap is marked. Host memory stays flat at ~80 MB. |
| S4 | **Crash the MCP server** with `"memory": -1` (the server died and dropped the other calls in flight). | Every numeric argument is range-checked; unknown arguments are rejected. |
| S5 | **Make the host connect out** through the MCP server without `--allow-network`: an `image` naming any registry made the host open a connection to it. | The MCP server only uses images already in the local store unless started with `--allow-pull`. |
| S6 | **Overwrite a commit** the user depends on through the MCP `commit` argument, so later runs of it execute the attacker's files. | Overwriting an existing commit needs `--allow-commit-overwrite`. |
| S7 | **Drive the user's terminal.** Escape sequences in guest output reached the terminal: window title, clipboard write (OSC 52), cursor and screen control. | When stdout is a terminal, hako passes text and colour and drops everything else. `--raw` turns that off. |
| S8 | Read-only shares did not exist; `--mount a:b:ro` was an error. | `:ro` shares, enforced by the host. |

Also fixed: concurrent first runs of one image failed (3 of 4) on a cache race;
`--json` printed nothing when a run could not start; the Claude Code hook let
the command through to the host unsandboxed if the hook itself crashed, and
shared the whole home directory when Claude Code was started there; the
installer did not check the published checksum.

The Containerization framework moved from 0.44.0 to 0.58.0, which brings in
upstream fixes including [GHSA-4587-w9mm-xxvh](https://github.com/apple/containerization/security/advisories/GHSA-4587-w9mm-xxvh),
[GHSA-rgqp-277h-gcwj](https://github.com/apple/containerization/security/advisories/GHSA-rgqp-277h-gcwj)
and [GHSA-vgrw-36j7-r93w](https://github.com/apple/containerization/security/advisories/GHSA-vgrw-36j7-r93w)
(image digests were not verified on pull).

### Found in 0.4.0 and fixed after it

Each was reproduced against 0.4.0 in a VM before it was fixed.

| # | What an attacker in the guest (or a model driving the MCP server) could do | Fix |
|---|---|---|
| A1 | **Run code on the Mac through `.git/config` despite the guard.** A section header that git reads differently from hako's parser (for example a NUL inside a quoted subsection) let `core.fsmonitor` through. | The parser follows git's grammar byte for byte and is tested against git itself on generated configs. |
| A2 | **Keep a planted hook** by removing read and search permission from `.git/hooks` (`chmod 0311`): the guard could not list it. | Locked directories are opened up for their owner; a path that cannot be put back is reported. |
| A3 | **Run code through a git directory deeper in the share** (`sub/.git` with `core.fsmonitor`). | Point 3 of the share guard above. |
| A4 | **Get a hook put back by hako.** With two sandboxes on one share, the second recorded the first guest's hook as yours and restored it when it stopped. | One record per share, kept until the last sandbox using it stops. |
| A5 | **Keep everything planted** by having hako killed (a tool timeout, `kill -9`): no clean-up ran. | The watcher process, `hako gc`, and the next run. |
| A6 | Keep what an init or the systemd probe planted when the sandbox then failed to start. | A failed start stops the VM within a bound and cleans up. |
| A7 | **Mount a host directory outside the MCP server's allowed root.** A guest retargeting a link inside its writable share could change what a requested path meant between the server's check and the VM opening it; 1 of 20 attempts mounted the outside directory. | The checked path is the one opened, and mounts inside a share another running sandbox writes to are refused. |
| A8 | Boot more VMs than `--max-sandboxes` by calling `sandbox_start` in parallel (the extras were stopped only after booting). | Starts in flight count against the limit. |
| A9 | Leave a VM running that `hako down` cannot reach: two `hako up NAME` at once both started. | Each holder keeps a lock on its name for its whole life. |

### Held in both versions

| # | Attempt | Result |
|---|---|---|
| G1 | List `/Users`, `/Volumes`; walk `..` above a share | Not present. `..` at a share root stays inside the share. |
| G2 | Reach the network without `--network` | No network device is attached; nothing is reachable. |
| G3 | vsock to host CID 2 on common ports, and to CIDs 1 and 3 | No connection. Only the framework's agent port is wired. |
| G5 | Fill the guest disk past its size | Stops at `--fs-size`. The host file is sparse. |
| G6 | Fork bomb plus CPU spin under `--timeout` | Stopped at the timeout (4.3 s for a 4 s limit), reported as a timeout. |
| G7 | Allocate 2 GB in a 256 MiB guest | Fails inside the guest. Host unaffected. |
| H1 | `--commit ../../../tmp/evil` | Names are one path segment of `[A-Za-z0-9._-]`. |
| H2 | Hostile command text through the Claude Code hook (quotes, `$( )`, backticks, newlines) | Passed to the guest verbatim; nothing is evaluated on the host. |
| H3 | `kill -9` hako mid-run | The VM dies with the process; the run directory is reaped by the next invocation. Since 0.4.0 the share clean-up also runs (H6). |

The guest's environment contains nothing from the host's: no variables are
forwarded unless you pass `--env`.

## Known limits

- **`--network` is all or nothing.** With it the guest reaches the internet and
  any service on the Mac that listens on all interfaces (through the NAT
  gateway, `192.168.64.1`). Services bound to `127.0.0.1` are not reachable.
  Hostname allowlists through a host-side proxy are on the roadmap. Until then:
  install with network, commit, run without.
- **Results come from the guest.** A grader, a CI gate or a script that trusts
  `exit 0` or a file the guest wrote is trusting the guest. Compute what
  matters on the host or in a second, clean VM ([RL environments](rl-environments.md)).
- **The in-run window of a writable share**, described above.
- **Host disk through a share.** A guest can fill the disk by writing into a
  writable share. There are no quotas.
- **CPU.** A spinning guest uses its vCPUs until the timeout. Size `--cpus` and
  always pass `--timeout`.
- **Apple's stack is the trust root.** A bug in Virtualization.framework, in
  the Containerization framework or in `vminitd` is outside what this project
  can fix. A VM is a strong boundary, not a perfect one: do not run code that
  is built to break hypervisors on a machine you care about.
- **Growing a disk parses guest-written metadata on the host.** `--fs-size`
  with `--from` and `hako commit resize` run Homebrew's `e2fsck` and
  `resize2fs` on a commit image the guest wrote. Each runs under
  `sandbox-exec`, denied by default: it reads system libraries, its own
  package and the libraries it links, writes only the image, and is killed
  after 600 s. Its output is stripped of control characters before hako
  prints it. An exploited tool could still corrupt that image or spend CPU
  until the deadline. Prefer not to grow commits made by untrusted code.
- **Guest init is fetched by tag.** `vminit:<framework version>` comes from
  Apple's registry by tag and is not pinned by digest in this repository.

## Options that widen what the guest can do

These are command-line options for your own work. The MCP server rejects them
as unknown arguments, and the Claude Code hook has no way to pass them.

- **`-t`** lets the guest draw on your terminal. Text, colour and cursor
  control pass. Clipboard writes, window titles, hyperlinks, graphics and every
  sequence that makes the terminal answer are dropped, unless `--raw`. Your
  terminal is put back when hako ends, also after a timeout or a signal.
- **`--privileged` and `--systemd`** give guest processes all capabilities and
  remove the masked `/proc` paths. The host-side controls are unchanged: the
  shared init disk is read-only on the host side, `:ro` shares are enforced by
  the host, and the share guard runs. Inside the guest, root can do anything.
  With `--network` and a writable share, that is an ordinary Linux machine with
  access to your directory and your network.

Details: [systemd-docker.md](systemd-docker.md).

## Reporting

Open a private security advisory on the GitHub repository. See
[SECURITY.md](../SECURITY.md) for what is in scope.
