# Using HakoVM from an agent

Four ways in, from least to most integrated. All of them give the agent the
same thing: a fresh Linux machine per call that cannot see the host.

```mermaid
flowchart TB
    A["Agent / framework"]
    A -->|"shell out"| C1["hako run --json"]
    A -->|"MCP stdio"| C2["hako mcp"]
    A -->|"Claude Code Bash tool"| C3["PreToolUse hook<br/>hooks/claude-code-bash.py"]
    A -->|"Swift"| C4["Sandbox.run(...)"]
    C1 & C2 & C3 & C4 --> S["Sandbox.run"]
    S --> V["fresh microVM<br/>~250 ms boot · ~8 ms exec"]
    V --> R["stdout · stderr · exit · files in mounted dirs"]
    R --> A
```

## 1. Shell out, parse JSON

Works from any language. One process per call, no daemon.

```bash
hako run --json --timeout 60 --from py-deps --mount "$PWD:/work" --cwd /work -- python3 main.py
```

```json
{"bootMs":247,"exit":0,"stderr":"","stdout":"...","timedOut":false,"totalMs":690,"quarantinedSymlinks":[]}
```

`exit` is the command's exit code, `124` on timeout. Non-zero exits also set
hako's own exit status, so `if hako run ...; then` works without parsing.

## 2. MCP server

One binary, stdio transport, two tools. Register once:

```bash
claude mcp add hako -- hako mcp --image python:3.12-alpine --mount "$PWD:/work"
```

Tools the model sees:

| Tool | Arguments | Returns |
|---|---|---|
| `hako_run` | `command`, optional `image`, `from`, `commit`, `cwd`, `timeout`, `memory`, `network`, `mounts` | stdout, stderr, exit code as text; `isError` when exit ≠ 0 |
| `hako_commits` | none | names usable in `from` |

Security defaults: `network` and extra `mounts` are refused unless you start
the server with `--allow-network` / `--allow-mounts`. Every call is `--lean`.

A typical agent trace:

```
hako_run(command="pip install pandas", image="python:3.12-alpine", network=true, commit="pandas")
hako_run(command="python3 analyze.py", from="pandas", cwd="/work")
```

## 3. Claude Code hook

Every Bash call the agent makes runs in a VM with only the project mounted.
The agent's prompt is unchanged; paths are identical inside and out.

`.claude/settings.json`:

```json
{"hooks": {"PreToolUse": [{"matcher": "Bash",
  "hooks": [{"type": "command", "command": "python3 ~/hakovm/hooks/claude-code-bash.py"}]}]}}
```

Environment knobs: `HAKO_IMAGE`, `HAKO_NETWORK=1`, `HAKO_MOUNT=host:guest,...`,
`HAKO_MEMORY`. Cost is one boot per call, ~0.5 s. A warm pool is the next
roadmap item and brings that to the exec latency.

```mermaid
sequenceDiagram
    participant CC as Claude Code
    participant H as hook
    participant K as hako
    participant VM as microVM
    CC->>H: PreToolUse Bash {command, cwd}
    H-->>CC: updatedInput: hako run --mount cwd:cwd --cwd cwd -- sh -c command
    CC->>K: runs the rewritten command
    K->>VM: boot clone, exec
    VM-->>K: stdout / stderr / exit
    K-->>CC: same, passed through
```

## 4. Swift library

`Sandbox.run(opts:cwd:command:env:timeout:commit:stream:)` returns a
`RunResult`. The CLI and MCP server are thin wrappers over it. A SwiftPM
library product is planned once the API settles.

## Patterns that work well

- **Install once, run many.** `--network --commit deps` in a setup step, then
  `--from deps` for every task. Offline by default is a feature.
- **Mount the workspace at the same path.** Agents reason about absolute paths.
  `--mount "$PWD:$PWD" --cwd "$PWD"` makes the guest look like the host.
- **Always pass a timeout.** Agents write infinite loops. `--timeout` turns
  that into `exit 124` instead of a stuck tool call.
- **Read outputs from the mounted dir, not stdout, when they are files.**
  stdout is for the model; artifacts go through the mount.
- **Check `quarantinedSymlinks`.** If it is non-empty the guest tried to plant
  a link outside the share. Worth logging.
