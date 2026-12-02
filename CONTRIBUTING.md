# Contributing

## Build and test

```bash
make build      # swift build -c release + ad-hoc codesign
make test       # unit tests and the hook test; no VM needed
make redteam    # security checks against real VMs
make sign       # re-sign after a plain `swift build`
```

You need Apple Silicon, macOS 26 or later, Xcode 26, and `hako setup` run once
for anything that boots a VM. CI compiles and runs the unit tests; GitHub's
runners cannot boot VMs, so run `make redteam` locally for changes to the
sandbox, the share guard, the MCP server or the hook, and say so in the PR.

CI makes one debug build, with the dependencies cached, and runs only when
Swift sources change; Python files get a separate short check. The optimised
build is first made by the release workflow, so run `make build` before you
tag a release.

Use a scratch data directory while developing: `HAKO_HOME=/path/.hako`.

## Layout

```
Sources/HakoCore/   # pure logic that handles guest-controlled data; unit-tested
Sources/hako/       # CLI, sessions, MCP server, persistent sandboxes
Tests/HakoCoreTests/
python/             # Python client
hooks/              # Claude Code hook and its test
examples/  scripts/  docs/  signing/
```

## Conventions

- **The guest is untrusted.** Code that parses, stores or acts on anything a
  guest produced (output, file names, files in a share, tool arguments from a
  model) goes in `HakoCore` and comes with a test, including the hostile
  cases.
- A new security control needs a check in `scripts/redteam.sh` that fails
  without it. A check needs a positive control: it must not pass because the
  command never ran.
- Pin the Containerization framework to an exact version in `Package.swift`.
  Its API moves between releases.
- Every change to boot or exec paths gets a `hako bench` before/after in the PR.
- Networking stays off by default. Anything that gives the guest a NIC needs a
  design note first.
- Commit messages: short imperative subject, body explains why.
