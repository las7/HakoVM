#!/usr/bin/env python3
"""Claude Code PreToolUse hook: run every Bash tool call inside a hako microVM.

Install (in ~/.claude/settings.json or a project's .claude/settings.json):

  {"hooks": {"PreToolUse": [{"matcher": "Bash",
     "hooks": [{"type": "command", "command": "python3 /path/to/HakoVM/hooks/claude-code-bash.py"}]}]}}

The project directory is shared with the guest at the same path, so relative and
absolute paths inside the project both work. Nothing else on the Mac is visible
to the command. When the hook cannot build a sandboxed command it denies the
call; it never lets the original command through to the host by accident.

Environment (set in the shell that starts Claude Code, or in settings "env"):

  HAKO_BIN        path to hako             default: hako on PATH, else ~/.local/bin/hako
  HAKO_IMAGE      guest image              default: hako's default (alpine)
  HAKO_FROM       boot this commit instead of an image (see `hako run --commit`)
  HAKO_WORKSPACE  rw | ro | none           default rw. ro: the guest cannot change project files.
                                           none: no project files in the guest at all.
  HAKO_NETWORK    1 gives the guest a NAT interface. It can then reach the internet and
                  any service on this Mac that listens on all interfaces.  default: off
  HAKO_APPROVE    allow | ask              default allow: sandboxed commands run without a prompt.
                                           ask: Claude Code still asks before each one.
  HAKO_SESSION    1 keeps one VM per Claude Code session, so installed packages and
                  background processes survive between commands and each command starts
                  in ~40 ms instead of ~300 ms. Protected project files (git config,
                  hooks, tool settings) are then put back when the VM stops, not after
                  every command.           default: off (a fresh VM per command)
  HAKO_HOST       comma-separated command prefixes to leave on the host, under Claude
                  Code's normal permission rules, e.g. "git push,gh pr". Only plain
                  commands qualify: anything with ; | & $ ( ) < > or a backquote is sandboxed.
  HAKO_MOUNT      extra host:guest[:ro] shares, comma separated
  HAKO_PROTECT    extra project-relative paths to put back after each run, comma
                  separated, e.g. "CLAUDE.md,AGENTS.md,.envrc"
  HAKO_MEMORY     MiB                      default 1024
  HAKO_CPUS       vCPUs                    default 2
  HAKO_TIMEOUT    seconds before a command is killed; default: the tool call's own
                  timeout, else 115
"""
import hashlib
import json
import math
import os
import shlex
import shutil
import sys


def decide(decision, reason, updated=None):
    out = {"hookEventName": "PreToolUse", "permissionDecision": decision, "permissionDecisionReason": reason}
    if updated is not None:
        out["updatedInput"] = updated
    print(json.dumps({"hookSpecificOutput": out}))
    sys.exit(0)


def real(p):
    return os.path.realpath(os.path.expanduser(p))


def inside(path, root):
    return path == root or path.startswith(root.rstrip("/") + "/")


def too_broad(path):
    """A share that contains the home directory hands the guest your keys and shell startup files."""
    home = real("~")
    return path == "/" or inside(home, path)


def main():
    data = json.load(sys.stdin)
    if data.get("tool_name") != "Bash":
        sys.exit(0)
    tool_input = dict(data.get("tool_input") or {})
    cmd = tool_input.get("command")
    if not isinstance(cmd, str) or not cmd.strip():
        sys.exit(0)
    env = os.environ

    # Commands the user chose to keep on the host go through the normal permission flow.
    plain = not any(c in cmd for c in ";|&$()<>`\n\\")
    for prefix in filter(None, (p.strip() for p in env.get("HAKO_HOST", "").split(","))):
        if plain and (cmd.strip() == prefix or cmd.strip().startswith(prefix + " ")):
            sys.exit(0)

    hako = env.get("HAKO_BIN") or shutil.which("hako") or os.path.expanduser("~/.local/bin/hako")
    if not (os.path.isfile(hako) and os.access(hako, os.X_OK)):
        decide("deny", f"hako sandbox hook: no hako binary at {hako}. Install hako or set HAKO_BIN; the command was not run.")

    cwd = real(data.get("cwd") or os.getcwd())
    project = real(env.get("CLAUDE_PROJECT_DIR") or cwd)
    workspace = env.get("HAKO_WORKSPACE", "rw")
    if workspace not in ("rw", "ro", "none"):
        decide("deny", "hako sandbox hook: HAKO_WORKSPACE must be rw, ro or none; the command was not run.")

    spec = []                                   # arguments that describe the VM
    if env.get("HAKO_FROM"):
        spec += ["--from", env["HAKO_FROM"]]
    elif env.get("HAKO_IMAGE"):
        spec += ["--image", env["HAKO_IMAGE"]]
    spec += ["--memory", env.get("HAKO_MEMORY", "1024"), "--cpus", env.get("HAKO_CPUS", "2")]
    guest_cwd = None
    if workspace != "none":
        shares = [project] if inside(cwd, project) else [project, cwd]
        for d in shares:
            if too_broad(d):
                decide("deny", f"hako sandbox hook: refusing to share {d} with the sandbox because it contains your home "
                               "directory. Start Claude Code inside a project directory, or set HAKO_WORKSPACE=none to run "
                               "commands with no shared files. The command was not run.")
            spec += ["--mount", f"{d}:{d}" + (":ro" if workspace == "ro" else "")]
        guest_cwd = cwd
    if env.get("HAKO_NETWORK") == "1":
        spec.append("--network")
    for m in filter(None, (m.strip() for m in env.get("HAKO_MOUNT", "").split(","))):
        spec += ["--mount", m]
    for rel in filter(None, (r.strip() for r in env.get("HAKO_PROTECT", "").split(","))):
        spec += ["--protect", rel]

    run = []                                    # arguments that describe this command
    if guest_cwd:
        run += ["--cwd", guest_cwd]
    timeout = env.get("HAKO_TIMEOUT")
    if not timeout and not tool_input.get("run_in_background"):
        ms = tool_input.get("timeout")
        # Stop a little before Claude Code's own limit, so the partial output comes back.
        timeout = str(max(1, math.ceil(ms / 1000) - 3)) if isinstance(ms, (int, float)) and ms > 0 else "115"
    if timeout:
        run += ["--timeout", timeout]
    shell = ["--", "/bin/sh", "-c", cmd]

    session = data.get("session_id") if env.get("HAKO_SESSION") == "1" else None
    if isinstance(session, str) and session:
        name = "cc-" + hashlib.sha256(f"{session}\0{project}".encode()).hexdigest()[:12]
        up = [hako, "up", name, "--ensure", *spec]
        ex = [hako, "exec", name, *run, *shell]
        new = shlex.join(up) + " && " + shlex.join(ex)
        how = f"persistent microVM {name}"
    else:
        new = shlex.join([hako, "run", *spec, *run, *shell])
        how = "a fresh microVM"

    approve = "ask" if env.get("HAKO_APPROVE") == "ask" else "allow"
    tool_input["command"] = new
    decide(approve, f"sandboxed in {how}" + ("" if env.get("HAKO_NETWORK") == "1" else ", no network"), tool_input)


if __name__ == "__main__":
    try:
        main()
    except SystemExit:
        raise
    except BaseException as e:                  # fail closed: a broken hook must not mean an unsandboxed command
        decide("deny", f"hako sandbox hook failed ({type(e).__name__}: {e}); the command was not run.")
