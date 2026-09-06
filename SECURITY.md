# Security

microvm's isolation boundary is a hardware virtual machine created by
Virtualization.framework. The guest shares no kernel with the host and has no
network device by default.

If you find a way for a guest process to reach the host beyond the mounts and
vsock channel the host explicitly configured, please report it privately by
opening a GitHub security advisory on this repository rather than a public
issue.

Things that are not vulnerabilities in microvm: bugs in the Linux kernel you
supply, bugs in Apple's Containerization framework or Virtualization.framework
(report those to Apple), and data exposure through a directory you chose to
mount.
