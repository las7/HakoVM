# Roadmap

Order matters. Each step is used for real before the next starts.

| # | Milestone | Status |
|---|---|---|
| 0 | Boot from OCI image, exec over vsock, virtiofs mount, benchmark | done |
| 0.1 | `hako setup`, installer, opt-in `--network`, Claude Code hook, cross-runtime benchmark | done |
| 0.2 | Apple-config kernel, `--lean`, base rootfs cache + APFS clone per run | done |
| 0.3 | `--json`, `--timeout` with hard stop, `hako mcp` server, `--commit` / `--from` | done |
| 0.4 | Persistent sandboxes (`up` / `exec` / `down`, MCP `sandbox_*` tools), live snapshots, read-only shares, share guard, bounded output, MCP policy flags, Python client, Gymnasium-style environment, unit tests and a pass/fail red-team suite, Containerization 0.58 | done |
| 1 | **Overlay workspace.** The guest works on a copy-on-write view of the project; hako shows the diff and applies it on request. Closes the in-run window of a writable share and makes "review what the agent changed" the default. | next |
| 2 | **Egress allowlist.** `--network` through a host-side proxy with hostname allowlists, and no route to the Mac's own services. | |
| 3 | **Warm pool** for one-shot runs: `hako run` at exec latency. | |
| 4 | Interactive terminal: `hako run -t` is done; `hako exec -t` is open. | |
| 5 | Adapters for eval frameworks (Inspect's sandbox interface and similar) on top of the Python client. | |
| 6 | Credential broker: the guest asks the host to make an authenticated request; the secret never enters the VM. | |
| 7 | Browser profile with request/response evidence capture; MCP-host profile. | |

Maintenance that runs alongside:

- Rebuild the guest kernel from the current upstream config, with a trimmed
  device list (see [performance.md](performance.md)); publish it under a tag
  that matches its version.
- Pin the guest init image by digest.
- Follow new MCP protocol revisions; the server negotiates 2024-11-05 through
  2025-11-25 today.
- Quotas for writable shares.
