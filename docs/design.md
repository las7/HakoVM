# Design: a microVM runtime shaped for AI workloads

This is the target design. The [roadmap](roadmap.md) says what exists.

## Use cases

1. **Coding agent shell.** Every shell call from an agent runs in a VM with the
   repo mounted. Must feel local: same paths, sub-100 ms exec, streaming output.
2. **Code interpreter.** Run a generated script, return stdout plus produced
   files. Stateless, disposable.
3. **Parallel fan-out.** Ten agents on one repo, each in its own VM on its own
   branch. Results merged on the host.
4. **Browser agent.** Headless Chromium in the guest, every request through a
   host proxy that records evidence.
5. **Eval and CI rounds.** Hundreds of short runs from an identical starting
   state, results collected.
6. **Hosting untrusted MCP servers.** Third-party tools run in a VM, exposed to
   the agent over a socket, never on the host.

```mermaid
flowchart TB
    subgraph agents["Agents"]
        A1[coding agent]
        A2[code interpreter]
        A3[eval runner]
        A4[browser agent]
    end
    subgraph api["Runtime API"]
        P["profiles: coder · interpreter · eval · browser · mcp-host"]
        Q["acquire → exec → release"]
    end
    subgraph pool["Warm pool (per profile)"]
        W1[VM]:::vm
        W2[VM]:::vm
        W3[VM]:::vm
    end
    subgraph host["Host-side services"]
        N["egress proxy<br/>hostname allowlist"]
        C["credential broker"]
        L["audit log"]
    end
    agents --> api --> pool
    pool -- "vsock only" --> N
    N --> C
    api --> L
    classDef vm fill:#e8f4ff,stroke:#5b9bd5
```

## Primitives

**Profile.** A named recipe: base image, CPU and memory, mounts, network
policy, credentials, lifetime. `coder`, `interpreter`, `browser`, `eval`,
`mcp-host`. Agents ask for a profile, never for raw VM settings.

**Sandbox.** One VM from a profile. Lifecycle is acquire, use, release.
Release always destroys. Nothing persists except declared outputs.

**Warm pool.** Booted VMs waiting at init, per profile. Acquire is a pop.

**Exec.** Command, cwd, env, stdin, timeout. Streams stdout and stderr,
returns exit code. `--detach` for servers.

**Files.** Per profile: a mounted workspace over virtiofs (`coder`), copy-in
and copy-out (`interpreter`, `eval`), or a declared output directory exported
on release.

**Fork.** Apple's hypervisor has no memory snapshot for Linux guests that we
can use through the framework, so fork is disk-level: a sandbox that has done
expensive setup can `commit` its rootfs. Later acquires clone that ext4 file
with APFS `clonefile` and boot in ~300 ms with the work already done.

```mermaid
flowchart LR
    G["guest process"] -->|"TCP"| T["guest TCP stack"]
    T -->|"vsock (no NIC)"| U["host userspace TCP stack"]
    U -->|"allowlisted hostname"| I["internet"]
    U -.->|"anything else"| X["dropped + logged"]
    U -->|"api.github.com, registry"| C["credential broker injects token"]
    C --> I
```

**Network policy.** The guest has no NIC. Its only link is vsock to a
host-side userspace TCP stack. Every connection terminates on the host, so
policy is by hostname:

| Profile | Egress |
|---|---|
| `coder` | package registries, GitHub, the model API |
| `interpreter` | none |
| `browser` | allowlist, full request/response capture |
| `eval` | none, or a local mirror |

**Credential broker.** The guest holds no secrets. Git, package managers and
API calls hit a host proxy that injects tokens per profile.

**Audit log.** Every exec, outbound connection and exported file, append-only,
per sandbox.

## Integration surfaces

- **MCP server** exposing `sandbox_acquire`, `exec`, `put`, `get`, `release`.
- **Claude Code hook** (PreToolUse) that rewrites Bash calls into `exec`
  against the current sandbox. The agent does not know it is in a VM.
- **CLI** for humans and CI.
- **Swift library** that the above are built on.

## Resource model

Fixed memory per VM, no ballooning. CPU shares by profile. A global cap on
concurrent VMs; acquire blocks rather than fails. Idle sandboxes are killed
after a profile-defined timeout.

## Out of scope

Live migration, memory snapshots, x86 guests, GPU, multi-host.
