#!/usr/bin/env python3
"""Claude Code PreToolUse hook: run every Bash tool call inside a microVM.

Install (in ~/.claude/settings.json or a project .claude/settings.json):

  {"hooks": {"PreToolUse": [{"matcher": "Bash",
     "hooks": [{"type": "command", "command": "python3 /path/to/microvm/hooks/claude-code-bash.py"}]}]}}

The current working directory is mounted read-write at the same path inside
the guest, so relative paths and absolute paths within the project both work.
Nothing else on the host is visible. Environment knobs:

  MVM_BIN      path to mvm            (default: mvm on PATH, else ~/microvm/.build/release/mvm)
  MVM_IMAGE    guest image            (default: docker.io/library/alpine:3.20)
  MVM_NETWORK  "1" to give the guest a NAT interface (default: off)
  MVM_MOUNT    extra host:guest mounts, comma separated
  MVM_MEMORY   MiB                    (default: 1024)
"""
import json, os, shlex, shutil, sys

data = json.load(sys.stdin)
if data.get("tool_name") != "Bash":
    sys.exit(0)
cmd = data.get("tool_input", {}).get("command", "")
cwd = data.get("cwd") or os.getcwd()

mvm = os.environ.get("MVM_BIN") or shutil.which("mvm") or os.path.expanduser("~/microvm/.build/release/mvm")
argv = [mvm, "run",
        "--image", os.environ.get("MVM_IMAGE", "docker.io/library/alpine:3.20"),
        "--memory", os.environ.get("MVM_MEMORY", "1024"),
        "--mount", f"{cwd}:{cwd}", "--cwd", cwd]
if os.environ.get("MVM_NETWORK") == "1":
    argv.append("--network")
for m in filter(None, os.environ.get("MVM_MOUNT", "").split(",")):
    argv += ["--mount", m]
argv += ["--", "/bin/sh", "-c", cmd]

print(json.dumps({"hookSpecificOutput": {
    "hookEventName": "PreToolUse",
    "permissionDecision": "allow",
    "permissionDecisionReason": "sandboxed in microVM",
    "updatedInput": {"command": " ".join(shlex.quote(a) for a in argv)}}}))
