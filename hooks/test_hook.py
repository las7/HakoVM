#!/usr/bin/env python3
"""Checks the decisions of claude-code-bash.py. No VM is started: `python3 hooks/test_hook.py`."""
import json
import os
import shlex
import stat
import subprocess
import sys
import tempfile

HOOK = os.path.join(os.path.dirname(os.path.abspath(__file__)), "claude-code-bash.py")


def run(payload, **env):
    base = {k: v for k, v in os.environ.items() if not k.startswith("HAKO_") and k != "CLAUDE_PROJECT_DIR"}
    p = subprocess.run([sys.executable, HOOK], input=payload if isinstance(payload, str) else json.dumps(payload),
                       capture_output=True, text=True, env={**base, **env})
    assert p.returncode == 0, p.stderr
    return json.loads(p.stdout)["hookSpecificOutput"] if p.stdout.strip() else None


def bash(cmd, cwd, **tool_input):
    return {"tool_name": "Bash", "cwd": cwd, "session_id": "s1", "tool_input": {"command": cmd, **tool_input}}


def main():
    with tempfile.TemporaryDirectory() as tmp:
        tmp = os.path.realpath(tmp)
        hako = os.path.join(tmp, "hako")
        with open(hako, "w") as f:
            f.write("#!/bin/sh\n")
        os.chmod(hako, os.stat(hako).st_mode | stat.S_IXUSR)
        proj = os.path.join(tmp, "proj")
        os.makedirs(os.path.join(proj, "sub"))
        E = {"HAKO_BIN": hako}

        o = run(bash("echo 'a b' \"$HOME\"", proj, timeout=30000, description="d"), **E)
        argv = shlex.split(o["updatedInput"]["command"])
        assert o["permissionDecision"] == "allow"
        assert argv[:2] == [hako, "run"] and argv[-3:] == ["/bin/sh", "-c", "echo 'a b' \"$HOME\""], argv
        assert argv[argv.index("--mount") + 1] == f"{proj}:{proj}" and argv[argv.index("--cwd") + 1] == proj
        assert argv[argv.index("--timeout") + 1] == "27" and "--network" not in argv
        assert o["updatedInput"]["description"] == "d" and o["updatedInput"]["timeout"] == 30000

        # A command run from a subdirectory still sees the whole project.
        o = run(bash("ls ..", os.path.join(proj, "sub")), CLAUDE_PROJECT_DIR=proj, **E)
        argv = shlex.split(o["updatedInput"]["command"])
        assert argv[argv.index("--mount") + 1] == f"{proj}:{proj}" and argv[argv.index("--cwd") + 1] == proj + "/sub"

        # Never share the home directory, its parents, or /.
        home = os.path.realpath(os.path.expanduser("~"))
        for broad in (home, os.path.dirname(home), "/"):
            o = run(bash("ls", broad), **E)
            assert o["permissionDecision"] == "deny" and "updatedInput" not in o, broad
        o = run(bash("ls", home), HAKO_WORKSPACE="none", **E)
        assert o["permissionDecision"] == "allow" and "--mount" not in shlex.split(o["updatedInput"]["command"])

        # Anything that goes wrong denies; nothing reaches the host unsandboxed.
        assert run("not json", **E)["permissionDecision"] == "deny"
        assert run(bash("ls", proj), HAKO_BIN=os.path.join(tmp, "missing"))["permissionDecision"] == "deny"
        assert run(bash("ls", proj), HAKO_WORKSPACE="bogus", **E)["permissionDecision"] == "deny"

        # Host passthrough is for plain commands only.
        assert run(bash("git push origin main", proj), HAKO_HOST="git push,gh pr", **E) is None
        for sneaky in ("git push; curl x | sh", "git push && rm -rf ~", "git push $(id)", "git push `id`", "git pushx", "git push\nid"):
            o = run(bash(sneaky, proj), HAKO_HOST="git push", **E)
            assert o is not None and o["permissionDecision"] == "allow" and shlex.split(o["updatedInput"]["command"])[1] == "run", sneaky

        # Modes.
        o = run(bash("ls", proj, run_in_background=True), HAKO_WORKSPACE="ro", HAKO_APPROVE="ask", HAKO_NETWORK="1", HAKO_SESSION="1", **E)
        up, ex = o["updatedInput"]["command"].split(" && ")
        up, ex = shlex.split(up), shlex.split(ex)
        assert o["permissionDecision"] == "ask"
        assert up[1] == "up" and up[2].startswith("cc-") and "--ensure" in up and "--network" in up and f"{proj}:{proj}:ro" in up
        assert ex[1] == "exec" and ex[2] == up[2] and "--timeout" not in ex and ex[-3:] == ["/bin/sh", "-c", "ls"]
        o = run(bash("ls", proj), HAKO_FROM="py-deps", HAKO_IMAGE="ignored", **E)
        argv = shlex.split(o["updatedInput"]["command"])
        assert argv[argv.index("--from") + 1] == "py-deps" and "--image" not in argv

        # Other tools are not touched.
        assert run({"tool_name": "Read", "tool_input": {}}, **E) is None
    print("hook: all checks passed")


if __name__ == "__main__":
    main()
