#!/usr/bin/env python3
"""Give an agent a computer it cannot hurt yours with.

This file is the glue between any tool-calling model and a hako sandbox: three
tool definitions in JSON Schema (the shape every major model API accepts) and
a dispatcher that executes a tool call in a microVM. There is no model in this
file; `main` replays a scripted list of tool calls so it runs as is:

    python3 examples/agent_tools.py

In a real agent, pass TOOLS to your model, and for every tool call it makes,
return `dispatch(sandbox, name, arguments)` as the tool result. Everything
that comes back is text from an untrusted machine: show it to the model, do not
act on it yourself.

If your agent speaks MCP (Claude Code, Claude Desktop, Cursor, ...) you do not
need this file: register `hako mcp` as a server instead. See docs/agents.md.
"""
import json
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "python"))
from hakovm import Hako, HakoError  # noqa: E402

TOOLS = [
    {"name": "bash",
     "description": "Run a shell command in a Linux sandbox. Files and background processes persist between calls. "
                    "No network. Returns stdout, stderr and the exit code.",
     "input_schema": {"type": "object", "required": ["command"],
                      "properties": {"command": {"type": "string"},
                                     "timeout": {"type": "integer", "description": "seconds, default 60"}}}},
    {"name": "write_file",
     "description": "Create or replace a text file in the sandbox.",
     "input_schema": {"type": "object", "required": ["path", "content"],
                      "properties": {"path": {"type": "string", "description": "absolute path"}, "content": {"type": "string"}}}},
    {"name": "read_file",
     "description": "Read a text file from the sandbox.",
     "input_schema": {"type": "object", "required": ["path"],
                      "properties": {"path": {"type": "string", "description": "absolute path"}}}},
]


def dispatch(sandbox, name, args):
    """Run one tool call. Always returns a string for the model; never raises on the model's mistakes."""
    try:
        if name == "bash":
            r = sandbox.exec(args["command"], timeout=int(args.get("timeout", 60)))
            out = r.stdout + (("\n[stderr]\n" + r.stderr) if r.stderr else "")
            return f"{out.rstrip()}\n[exit {r.exit}{', timed out' if r.timed_out else ''}]".lstrip()
        if name == "write_file":
            sandbox.write_file(args["path"], args["content"])
            return f"wrote {len(args['content'])} characters to {args['path']}"
        if name == "read_file":
            return sandbox.read_file(args["path"], max_bytes=65536)
        return f"error: unknown tool {name}"
    except (HakoError, KeyError, TypeError, ValueError) as e:
        return f"error: {e}"


SCRIPTED_CALLS = [
    ("write_file", {"path": "/work/fib.py", "content": "def fib(n):\n    a, b = 0, 1\n    for _ in range(n):\n        a, b = b, a + b\n    return a\n\nprint(fib(30))\n"}),
    ("bash", {"command": "cd /work && python3 fib.py"}),
    ("bash", {"command": "cat /etc/os-release | head -2; ls /Users 2>&1"}),          # the Mac is not there
    ("bash", {"command": "wget -q -T 3 -O- http://example.com 2>&1 | head -1"}),      # no network
    ("read_file", {"path": "/work/missing.txt"}),                                     # mistakes come back as text
    ("bash", {"command": "sleep 30", "timeout": 2}),
]


def main():
    image = os.environ.get("HAKO_IMAGE", "python:3.12-alpine")
    with Hako() as hk:
        try:
            sandbox = hk.sandbox(image=image)
        except HakoError as e:
            sys.exit(f"{e}\n(images are only fetched when you ask: `hako pull {image}`)")
        with sandbox:
            print(f"sandbox {sandbox.id} booted in {sandbox.boot_ms} ms; tools: {[t['name'] for t in TOOLS]}\n")
            for name, args in SCRIPTED_CALLS:
                print(f"-> {name} {json.dumps(args)[:100]}")
                print("   " + dispatch(sandbox, name, args).strip().replace("\n", "\n   ") + "\n")


if __name__ == "__main__":
    main()
