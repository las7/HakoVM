# Architecture

microvm is three layers. Two of them are Apple's.

```
┌──────────────────────────────────────────────┐
│ mvm (this repo, Swift)                       │
│   CLI · bench · (soon) pool · socket API     │
├──────────────────────────────────────────────┤
│ Containerization framework (Apple, Swift)    │
│   ContainerManager · LinuxContainer · exec   │
│   OCI pull · ext4 writer · vsock gRPC client │
├──────────────────────────────────────────────┤
│ Virtualization.framework (Apple, system)     │
│   vCPUs · memory · virtio-blk/fs/vsock       │
└──────────────────────────────────────────────┘
          │ boots
          ▼
┌──────────────────────────────────────────────┐
│ Guest: Linux 6.12 (Kata config)              │
│   /sbin/vminitd (Apple, static Swift)        │
│     gRPC over vsock: exec, signals, stdio    │
│   rootfs: OCI image flattened to ext4        │
│   no NIC — loopback only                     │
└──────────────────────────────────────────────┘
```

## Boot path

1. `ContainerManager` resolves the image from the local store, or pulls it.
2. The image layers are flattened into an ext4 block file per sandbox.
3. `LinuxContainer.create()` builds a `VZVirtualMachineConfiguration`:
   kernel, initfs (read-only ext4 with `vminitd`), rootfs block, virtiofs
   shares, a vsock device. No network device is attached.
4. `start()` boots the VM. The kernel command line is
   `console=hvc0 tsc=reliable panic=0 init=/sbin/vminitd ro rootfstype=ext4 root=/dev/vda`.
5. `vminitd` mounts the rootfs, sets up the container's mount namespace, and
   opens a gRPC server on vsock. The host connects and starts the container's
   init process, which in mvm is a placeholder `sleep infinity`.
6. `exec()` calls spawn processes through that same gRPC channel. Stdout and
   stderr stream back over vsock; exit status is returned by `wait()`.

## Host filesystem layout

```
~/microvm/
  kernel/vmlinux-arm64      # you provide this
  store/                    # image store (OCI blobs, unpacked ext4, initfs)
```

## Security boundary

The guest is a real VM. It shares no kernel with the host. What crosses the
boundary is exactly:

- vsock, to `vminitd`, for control and stdio
- virtiofs shares you pass with `--mount`
- nothing else. There is no NIC, no serial console to a pty, no clipboard.

This is why the default is "no network". Adding egress is a deliberate act,
and the design routes it through a host-side proxy so the policy lives outside
the guest's reach. See [design.md](design.md).

## Signing

Virtualization.framework refuses to create VMs from a binary without the
`com.apple.security.virtualization` entitlement. `make sign` applies it with
an ad-hoc signature, which macOS accepts for local use.
