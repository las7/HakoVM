# Changelog

## Unreleased

### Added

- `hako run -t` attaches your terminal to the command, for an interactive
  shell. The guest's window size follows yours, Ctrl-C goes to the guest, and
  your terminal is put back however hako ends. Output passes a filter that
  keeps cursor control and drops clipboard writes, titles and terminal queries
  (`--raw` turns it off).
- `--privileged` (run, up): all Linux capabilities in the guest, for example to
  run `dockerd`.
- `--systemd` (run, up): boots systemd as the guest's main process and waits
  for it, so `systemctl` and services such as Docker work. See
  [docs/systemd-docker.md](docs/systemd-docker.md).

- `hako ls`: running `hako up` sandboxes and saved commits in one table, with
  image, disk size and creation time.

These options are command-line only; the MCP server rejects them. Contributed
by Reski Rukmantiyo (#2).

- Growing a disk: `hako commit resize NAME --size MIB` grows a commit in place,
  and `--fs-size` with `--from` grows that run's clone before boot. Neither
  shrinks. The guest cannot grow its own root, so hako does it on the host
  with e2fsprogs, which `hako setup` installs from a terminal. The tools run
  under `sandbox-exec`, denied by default, with a 600 s limit, because the
  image is guest-written. Without `--fs-size`, `--from` keeps the commit's
  size as before.

### Security

Fixes for issues found in 0.4.0; [docs/security.md](docs/security.md) has the
details (A1-A9).

- `.git/config` is parsed the way git parses it. A section header git read
  differently let `core.fsmonitor` through the share guard (#22).
- A guest can no longer hide a hook by locking `.git/hooks`; outward links that
  were in the share before the run and were not touched are kept (#23).
- Git directories the guest makes or changes deeper in a share are checked:
  only settings that cannot run a program stay, and hooks written during the
  run are removed.
- Sandboxes sharing one directory share one record of its protected paths; the
  clean-up runs when the last of them stops.
- The share clean-up runs when hako is killed (a watcher process), when a start
  fails after the guest ran, and in `hako gc`.
- MCP: a requested mount inside a directory another running sandbox shares
  writable is refused, and the path checked is the path opened. Parallel
  `sandbox_start` calls cannot boot more than `--max-sandboxes` VMs.
- Two `hako up NAME` at once start one sandbox, not two.

### Fixed

- Teardown deadlines hold even when the guest agent ignores cancellation (#20).
- `hako run --help` prints help; a commit that fails is reported instead of
  failing the whole stop; `--commit` without overwrite cannot replace a commit
  saved meanwhile; the Python client's `stop()` can be retried (#21).

## 0.4.0

A security and reliability release with new ways to use a VM. Read "Changed
defaults" before upgrading an automated setup.

### Security

- **Share guard.** After a run, files in a writable share that host tools obey
  without being asked are put back: `.git/config` (except harmless edits),
  `.git/hooks`, submodule configs and hooks, and editor and agent settings. In
  0.3.0 a command in the VM could add `core.fsmonitor` to the project's git
  config and the next `git status` on the Mac ran its script. What the guard
  replaces is kept under `~/.hako/quarantine`. `--protect PATH` adds paths,
  `--no-protect` turns it off.
- Links that point out of a share are now also removed when their target does
  not exist yet; in 0.3.0 those survived for shares outside `/tmp` and `/var`.
- Captured output is bounded (`--max-output`, default 8 MiB for `run --json`,
  256 KiB per stream for MCP). In 0.3.0 a guest could grow the hako process
  without limit.
- Guest output written to a terminal is filtered: text and colour pass, other
  escape sequences (window title, clipboard, cursor control) are dropped.
  `--raw` restores the old behaviour.
- MCP server: numeric arguments are range-checked (a negative `memory` crashed
  0.3.0), unknown arguments are rejected, images are not pulled without
  `--allow-pull`, existing commits are not overwritten without
  `--allow-commit-overwrite`, and mounts can be limited with
  `--allow-mount-under DIR`. The home directory and `/` are never shared.
- Claude Code hook: fails closed (0.3.0 let the command run on the host if the
  hook crashed), refuses to share the home directory, shares the project
  rather than only the current directory.
- Installer verifies the release checksum; releases carry a build attestation.
  GitHub Actions are pinned by commit.
- Containerization framework 0.44.0 → 0.58.0, which includes upstream security
  fixes (GHSA-4587-w9mm-xxvh, GHSA-rgqp-277h-gcwj, GHSA-vgrw-36j7-r93w).

### Added

- **Persistent sandboxes**: `hako up`, `hako exec`, `hako down`, `hako ps`.
  No daemon; each sandbox is its own background process and stops itself when
  idle (`--idle-timeout`).
- **MCP**: `sandbox_start`, `sandbox_exec`, `sandbox_write_file`,
  `sandbox_read_file`, `sandbox_snapshot`, `sandbox_stop`, `sandbox_list`;
  structured results with output schemas; concurrent calls; cancellation;
  limits on sandboxes, concurrency, time and output.
- **Read-only shares**: `--mount host:guest:ro`, enforced on the host side.
- **Live snapshots**: `hako commit save SANDBOX NAME` and `hako down --commit`.
- `hako run -i` forwards stdin; `--env`; `hako info`; `hako gc`;
  `hako pull --update`; `hako bench --json`; `HAKO_HOME` to move the data
  directory.
- **Python client** (`python/`, no dependencies) with `Hako`, `Sandbox` and a
  Gymnasium-style `HakoEnv`.
- Examples: an agent tool loop, an RL task with a grader in a separate VM,
  triage of untrusted files.
- Unit tests (`swift test`), a hook test, and `scripts/redteam.sh` as a
  pass/fail suite (`make test`, `make redteam`).

### Fixed

- Concurrent first runs of one image no longer fail on the base-image cache.
- `--json` always prints a JSON object, also when the run cannot start.
- `--commit` after a failing command reports the command's exit code and
  output instead of a usage error.
- `hako commit rm` of a missing commit is an error.
- A command killed at its timeout is reported as a timeout (exit 124) in every
  case; the post-run scan of a large share is several times faster.

### Changed defaults

- hako's own failures exit **125** (was 1 or 64). The command's exit code and
  124 for a timeout are unchanged.
- The CLI's default image is `docker.io/library/alpine:3.20`, the same as
  setup, MCP and the hook (the CLI used `ghcr.io/linuxcontainers/alpine:3.20`).
- MCP: `image` must already be in the local store unless the server has
  `--allow-pull`; an existing `commit` name is refused unless it has
  `--allow-commit-overwrite`; unknown tool arguments are errors.
- Claude Code hook: Bash calls are denied when Claude Code runs in the home
  directory (set `HAKO_WORKSPACE=none` to run them with no share); the project
  directory (`CLAUDE_PROJECT_DIR`) is shared instead of the current directory;
  commands get a timeout.
- Writable shares are guarded (see Security). Edits a guest makes to git
  remotes, hooks or tool settings do not survive the run.
- The base-image cache moved from `~/.hako/rootfs` to `~/.hako/snapshots`;
  `hako gc` removes the old one. The first run after upgrading fetches the new
  guest init image.

## 0.3.0

`--json`, `--timeout` with a hard stop, the `hako mcp` server, `--commit` and
`--from`, symlink quarantine, commit name validation, crash reaping.
