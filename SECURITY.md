# Security

hako's isolation boundary is a hardware virtual machine created by
Virtualization.framework. The guest shares no kernel with the host and has no
network device by default. The model, the tests and the known limits are in
[docs/security.md](docs/security.md).

## Reporting

Please report privately by opening a GitHub security advisory on this
repository rather than a public issue. Fixes land in the latest release; older
releases are not patched.

In scope:

- a guest process reaching the host beyond the shares and the control channel
  the host configured;
- anything a guest leaves in a writable share that makes the host run code or
  write outside the share after the VM stops, with the share guard on;
- a client of `hako mcp` getting more than the server's flags allow (network,
  mounts, images, sizes, overwriting commits), or crashing the server;
- guest-controlled data (output, file names, file contents) causing memory
  exhaustion, a crash or command execution in the hako process;
- the Claude Code hook letting a command reach the host unsandboxed.

Not vulnerabilities in hako: bugs in the Linux kernel you supply, bugs in
Apple's Containerization framework or Virtualization.framework (report those to
Apple), data exposure through a directory you chose to share, what a guest does
with `--network` when you turned it on, and anything that needs
`--no-protect`.
