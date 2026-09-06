# Roadmap

Order matters. Each step is used for real before the next starts.

| # | Milestone | Status |
|---|---|---|
| 0 | Boot from OCI image, exec over vsock, virtiofs mount, benchmark | done |
| 0.1 | `hako setup`, installer, opt-in `--network`, Claude Code hook, cross-runtime benchmark | done |
| 0.2 | Apple-config kernel, `--lean`, base rootfs cache + APFS clone per run | done |
| 0.3 | `--json`, `--timeout` with hard stop, `hako mcp` server, red-team fixes (symlink quarantine, name validation, crash reaping) | done |
| 1 | Warm pool and Unix-socket API: `acquire`, `exec`, `put`, `get`, `release` | next |
| 2 | Mounted workspace profile plus Claude Code PreToolUse hook. Daily use. | |
| 3 | vsock-only egress: host userspace TCP stack, hostname allowlists, credential broker | |
| 4 | `commit` and fork via APFS clones (`--commit`, `--from`, `hako commit`) | done |
| 4.1 | Run an eval round on commits; commit from a running sandbox | |
| 5 | Browser profile with request/response evidence capture | |
| 6 | MCP-host profile | |

Performance work runs alongside: custom kernel, trimmed guest init, clone-based
rootfs. See [performance.md](performance.md).
