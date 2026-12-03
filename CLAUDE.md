# HakoVM

Firecracker-style microVM runtime for macOS, built on Apple's Containerization
framework. Purpose: disposable, hardware-isolated sandboxes for AI agent
workloads. Swift 6, Apple Silicon, macOS 26+.

## Architecture

```
Sources/HakoCore/         # Foundation only, unit-tested, no VM needed
  Basics.swift            # HakoError, ImageRef, CommitName, MountSpec, HostPath (kernel-accurate symlink resolve)
  Output.swift            # CappedBuffer (bounded capture), TerminalFilter (escape filtering)
  Deadline.swift          # withDeadline / shielded: time limits that hold even when the operation ignores cancellation; blocking
  GitConfig.swift         # strict git-config parser + allowlist of harmless keys
  Guard.swift             # ShareGuard (snapshot/restore protected paths), ShareSweep (outward links, nested git dirs)
  ShareRegistry.swift     # which sandboxes (any process) use which writable share; clean-up when the last one leaves
  ToolArgs.swift          # typed, range-checked access to MCP tool arguments
  TtyControl.swift        # parser for the `exec -t` lines a client sends after its request
Sources/hako/
  Hako.swift              # ArgumentParser CLI: setup, run, pull, commit, bench, gc, info; CommonOptions; HostTerminal
  Session.swift           # actor Session: boot once, exec many, snapshot, stop (+ share clean-up)
  Sandbox.swift           # Sandbox.run = Session start → exec → stop; RunResult
  Holder.swift            # persistent sandboxes without a daemon: up, _hold, exec, down, ps (Unix socket per sandbox)
  Watcher.swift           # _watch-shares: finishes the share clean-up after a hako process dies
  Mcp.swift               # MCP stdio server (hand-rolled JSON-RPC): hako_run, hako_commits, sandbox_*; McpPolicy
  Env.swift               # paths (HAKO_HOME), ContainerManager factory, image store, commits
  IO.swift                # writers, stdin streams, Once
Tests/HakoCoreTests/      # swift test
python/hakovm/            # stdlib-only client over `hako mcp`; gym.py = Gymnasium-style env
examples/                 # agent_tools.py, rl_env.py, untrusted_file_triage.py
hooks/claude-code-bash.py # PreToolUse hook: Bash → hako run / hako exec; test_hook.py
scripts/redteam.sh        # pass/fail security checks against real VMs (make redteam)
scripts/isobench.sh       # cross-runtime benchmark (docker/container/lima)
signing/vz.entitlements   # com.apple.security.virtualization
~/.hako/                  # data dir: kernel/, store/, snapshots/, commits/, run/, quarantine/
```

Stack: hako → Containerization (ContainerManager, LinuxContainer, exec over
vsock gRPC) → Virtualization.framework. Guest init is Apple's prebuilt
`ghcr.io/apple/containerization/vminit:<framework version>`; no Linux build.

## Key facts

- Framework pinned `exact: "0.58.0"` in Package.swift. Bump deliberately; the
  vminit image reference in Env.swift must match the framework version, and
  `Env.version` must match the release tag (the release workflow checks it).
- Binary must be codesigned with the virtualization entitlement or VM creation
  fails. `make build` does it. After a bare `swift build`, run `make sign`.
- **The guest is hostile.** Output, exit codes, file names and file contents
  in a writable share are attacker-controlled. Anything the host does with
  them belongs in HakoCore with a unit test. Only host-enforced controls
  count: a read-only mount inside the guest is not one, `Mount.share(options:
  ["ro"])` (a read-only VZ share) is.
- The share guard and the sweep run through `ShareRegistry`, only once no live
  sandbox uses the share or one overlapping it: from `Session.stop` after the VM
  has stopped, from the `_watch-shares` watcher after a hako process died, or
  from `hako gc`. They work on paths; never call them while a guest can still
  race them. Sessions register in `Session.start` before the VM boots.
- `.git/config` edits are judged by an allowlist (`GitConfig.isHarmless`); git
  directories the guest made deeper in a share by `isSafeInNewRepository`. The
  parser returns nil on anything it is not sure git reads the same way, and nil
  means "restore". Never loosen it without a parser-differential test.
- Networking is off by default. `--network` builds a `VmnetNetwork`; the guest
  then reaches the internet and host services bound to all interfaces.
- VM size goes through `VMResources` in `mgr.create(..., vm:)`. Base images
  are flattened once by `SnapshotManager` (cross-process locked) under
  `~/.hako/snapshots/<MiB>/` and cloned per run; `--commit` clones the run's
  disk to `~/.hako/commits/NAME.ext4` + `NAME.json` (tmp + rename).
- `hako setup` downloads `vmlinux-arm64` from this repo's `kernel-6.12`
  release (the tag is historical: the kernel inside reports 6.18.5) and
  verifies `Env.kernelSHA256`.
- `-t` passes a `TtyIO` (size, resizes, signals) to `Session.exec`; the guest
  pty merges stderr into stdout. `run -t` forwards SIGINT/SIGTERM/SIGHUP to the
  guest (SIGKILL 5 s after SIGHUP/SIGTERM) so a closed window still commits;
  raw mode and forwarding start only after boot; with a tty any non-timeout exit
  commits. `exec -t` sends `{"stdin"}`, `{"eof"}` and `{"resize"}` lines after
  the request on the holder socket, parsed by `TtyControl`; a dropped client
  cancels the command. A terminating signal hako does not forward resets the
  terminal and is re-raised (`HostTerminal.resetOnSignals`). Guest output under
  `-t` goes through `TerminalFilter(interactive: true)`, never raw, unless the
  user passes `--raw`. `Session.exec` sets `TERM` to `xterm`/`xterm-256color`
  when the request does not.
- hako's own failures exit 125 through the `cli {}` wrapper; a timeout is 124.
  `--json` must print exactly one JSON object on every path.
- Teardown is deadline-bounded (`withDeadline`, `shielded` in HakoCore). A
  fork bomb starves vminitd; the host-side deadline plus `vm.stop()` handles
  it. `HAKO_TRACE=1` prints phase timings to stderr; use it first for any hang.
- Async code that blocks (a walk of a share, a lock wait, a subprocess) runs it
  through `blocking {}`. Swift's thread pool has about one thread per core; a
  blocked one delays deadline timers (CI runners have three). Tests too: do the
  blocking part inside `blocking`, record issues outside it.
- MCP policy lives in `McpPolicy`; every tool argument goes through `ToolArgs`
  (no force casts, no unchecked integer conversions).
- The hook must fail closed: any exception becomes a `deny` decision.
- zsh is the shell here. Word-splitting loops need `bash` or an array.

## Build & test

```bash
make build                                   # release build + sign
make test                                    # swift test + hook test, no VM needed
make redteam                                 # security checks on real VMs (needs `hako setup`; python checks need a py-deps commit)
.build/release/hako bench --execs 20         # boot ~250 ms, exec ~10 ms expected
HAKO_HOME=/some/scratch/.hako .build/release/hako ...   # never test against a real ~/.hako
```

Record `hako bench` numbers in PRs touching boot or exec. CI compiles (debug,
dependencies cached) and runs the unit tests; it cannot boot VMs. The release
build is first made when a tag is pushed, so run `make build` before tagging.

## Reference source

Apple's framework source, including the `cctl` example client this was
modelled on, is at https://github.com/apple/containerization. Read
`Sources/cctl/RunCommand.swift` and `Sources/Containerization/ContainerManager.swift`
before touching the boot path.
