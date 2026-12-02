# Using HakoVM from an agent

Four ways in. All of them give the agent a Linux machine that cannot see the
Mac beyond the directories you share.

```mermaid
flowchart TB
    A["Agent / framework"]
    A -->|"MCP stdio"| C2["hako mcp"]
    A -->|"Claude Code Bash tool"| C3["PreToolUse hook"]
    A -->|"Python"| C4["hakovm.Hako"]
    A -->|"shell out"| C1["hako run --json · hako exec"]
    C2 & C3 & C4 & C1 --> V["microVM<br/>fresh per call (~300 ms) or kept up (~10 ms per command)"]
    V --> R["stdout · stderr · exit · files in shared dirs"]
    R --> A
```

Two shapes of sandbox, everywhere:

- **One-shot**: a fresh VM per command. Nothing carries over except files in
  shared directories. Simplest to reason about.
- **Persistent**: a VM that stays up. Installed packages, files and background
  processes survive between commands, and each command costs ~10 ms instead of
  a boot. Use it for multi-step work.

## 1. MCP server

One binary, stdio transport. Register once:

```bash
claude mcp add hako -- hako mcp --image python:3.12-alpine --mount "$PWD:/work"
```

| Tool | What it does |
|---|---|
| `hako_run` | One command in a fresh VM. Arguments: `command`, optional `image`, `from`, `commit`, `cwd`, `env`, `stdin`, `timeout`, `memory`, `cpus`, `network`, `mounts`. |
| `hako_commits` | Names usable as `from`. |
| `sandbox_start` | Boot a VM that stays up; returns a `sandbox_id`. |
| `sandbox_exec` | One command in a running sandbox. |
| `sandbox_write_file`, `sandbox_read_file` | Put a file in, get one out (text or base64), without a share. |
| `sandbox_snapshot` | Save the running sandbox's disk as a commit. |
| `sandbox_stop`, `sandbox_list` | Destroy, list. |

Results carry `structuredContent` (`exit`, `stdout`, `stderr`, `timedOut`,
truncation flags) next to the text, tools declare an `outputSchema` and
read-only/destructive annotations, calls run concurrently, and
`notifications/cancelled` stops the command in the guest. The server speaks
protocol revisions 2024-11-05 through 2025-11-25.

The model is not the user, so the server starts closed and you open what the
task needs:

| Flag | Default without it |
|---|---|
| `--allow-network` | `network: true` is refused |
| `--allow-pull` | only images already in the local store (`hako pull` them yourself) |
| `--allow-mount-under DIR` (or `--allow-mounts` for any path) | `mounts` beyond the server's own `--mount` list are refused; the home directory and `/` always are |
| `--allow-commit-overwrite` | a `commit` name that already exists is refused |
| `--max-memory`, `--max-cpus`, `--max-timeout`, `--max-output` | 4096 MiB, 4, 600 s, 256 KiB per stream |
| `--max-sandboxes`, `--max-concurrent`, `--idle-timeout` | 8 persistent sandboxes, 4 one-shot runs at a time, idle sandboxes stopped after 900 s |

A typical trace:

```
sandbox_start(image="python:3.12-alpine")                 -> sb-1a2b3c4d
sandbox_write_file(sandbox_id, "/work/main.py", "...")
sandbox_exec(sandbox_id, "python3 /work/main.py", timeout=60)
sandbox_stop(sandbox_id)
```

## 2. Claude Code hook

Every Bash call the agent makes runs in a VM with only the project shared, at
the same path, so the agent's relative and absolute paths keep working.

`.claude/settings.json`:

```json
{"hooks": {"PreToolUse": [{"matcher": "Bash",
  "hooks": [{"type": "command", "command": "python3 /path/to/HakoVM/hooks/claude-code-bash.py"}]}]}}
```

```mermaid
sequenceDiagram
    participant CC as Claude Code
    participant H as hook
    participant K as hako
    participant VM as microVM
    CC->>H: PreToolUse Bash {command, cwd}
    H-->>CC: updatedInput: hako run --mount project:project --cwd cwd -- sh -c command
    CC->>K: runs the rewritten command
    K->>VM: boot clone, exec
    VM-->>K: stdout / stderr / exit
    K-->>CC: same, passed through
    K->>K: remove links leaving the project, put protected files back
```

| Variable | Meaning | Default |
|---|---|---|
| `HAKO_WORKSPACE` | `rw`, `ro` (the guest cannot change project files) or `none` (no project files in the guest) | `rw` |
| `HAKO_SESSION` | `1`: one VM per Claude Code session instead of one per command | off |
| `HAKO_NETWORK` | `1`: NAT interface. The guest then reaches the internet and services on the Mac that listen on all interfaces | off |
| `HAKO_APPROVE` | `allow` (no prompt for sandboxed commands) or `ask` | `allow` |
| `HAKO_HOST` | command prefixes that stay on the host under Claude Code's normal permission rules, e.g. `git push,gh pr` | none |
| `HAKO_IMAGE`, `HAKO_FROM` | image, or commit, to boot | alpine |
| `HAKO_PROTECT` | extra project files to put back after each run, e.g. `CLAUDE.md,AGENTS.md` | none |
| `HAKO_MOUNT`, `HAKO_MEMORY`, `HAKO_CPUS`, `HAKO_TIMEOUT` | extra shares, VM size, per-command limit | |

Things to know:

- **The hook fails closed.** If it cannot build a sandboxed command (no hako
  binary, unreadable input, a bug) it denies the call. The command never runs
  on the host by accident.
- **It will not share your home directory.** Start Claude Code in a project
  directory. From `~` or `/` the hook denies Bash calls and says why, unless
  `HAKO_WORKSPACE=none`.
- **`git push` and friends need the host.** The guest has no network and no
  credentials. List such commands in `HAKO_HOST`; only plain commands qualify,
  anything with `;`, `|`, `&`, `$`, parentheses, redirection or a backquote is
  sandboxed.
- **Read-write is a choice.** With the default `rw` the agent can edit the
  project, and hako puts back the files host tools obey (git config and hooks,
  editor and agent settings) when the VM stops. During the run those files
  are whatever the guest wrote; with `HAKO_SESSION=1` "the run" lasts until the
  session's VM is stopped. Claude Code's own Edit and Write tools work on the
  host either way, so `HAKO_WORKSPACE=ro` still lets the agent change files; it
  only stops shell commands from doing so. See [security.md](security.md).

`python3 hooks/test_hook.py` checks the hook's decisions without starting a VM.

## 3. Python

No dependencies; it starts `hako mcp` and speaks to it over stdio, so the
server's limits apply to everything the client does.

```bash
pip install "git+https://github.com/las7/HakoVM#subdirectory=python"
```

```python
from hakovm import Hako

with Hako(allow_mount_under=["/Users/me/project"]) as hk:
    r = hk.run("uname -a")                       # one-shot
    print(r.exit, r.stdout)

    with hk.sandbox(from_="py-deps", mounts=["/Users/me/project:/work:ro"]) as sb:
        sb.write_file("/tmp/task.py", "print(6 * 7)")
        r = sb.exec("python3 /tmp/task.py", timeout=30).check()   # raises on non-zero exit
        data = sb.read_file("/tmp/out.bin", binary=True)
        sb.snapshot("after-step-1")
```

`Hako` is thread-safe: calls from several threads run in parallel VMs.
`examples/agent_tools.py` shows the glue for a tool-calling model: three tool
definitions in JSON Schema and a dispatcher that turns the model's mistakes
into text instead of exceptions.

## 4. Shell out

Works from any language. No daemon.

```bash
hako run --json --timeout 60 --from py-deps --mount "$PWD:/work" --cwd /work -- python3 main.py
```

```json
{"bootMs":247,"exit":0,"stderr":"","stdout":"...","timedOut":false,"totalMs":690,
 "stdoutTruncated":false,"stderrTruncated":false,"quarantinedSymlinks":[],"restoredPaths":[]}
```

`--json` always prints one object, also when the run could not start (`exit`
125 and an `error` field). `exit` is the command's code, 124 at the timeout.
The same codes are hako's own exit status, so `if hako run ...; then` works
without parsing. For several commands against one VM:

```bash
hako up job1 --from py-deps --mount "$PWD:/work"
hako exec job1 --json --timeout 60 -- python3 /work/step1.py
hako exec job1 -- python3 /work/step2.py
hako down job1
```

## Patterns that work well

- **Install once, run many.** `--network --commit deps` in a setup step, then
  `--from deps` for every task. Offline by default is a feature.
- **Share the workspace at the same path.** Agents reason about absolute
  paths. `--mount "$PWD:$PWD" --cwd "$PWD"` makes the guest look like the host.
- **Share read-only when the task only reads.** Tests, linters, analysis.
- **Always pass a timeout.** Agents write infinite loops. A timeout turns
  that into `exit 124` instead of a stuck tool call.
- **Treat what comes back as untrusted text.** Output and exit codes are
  produced inside the guest. Show them to the model; do not let a script act
  on them as facts.
- **Look at `restoredPaths` and `quarantinedSymlinks`.** Non-empty means the
  guest wrote somewhere it had no business writing. Worth logging; the
  replaced files are kept under `~/.hako/quarantine`.
