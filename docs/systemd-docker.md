# Interactive shells, systemd and Docker

Three options make a hako VM behave more like an ordinary Linux machine:

| Option | What it does |
|---|---|
| `-t` | Attaches your terminal to the command, for an interactive shell (`hako run`, `hako exec`) |
| `--privileged` | Gives every guest process all Linux capabilities (`hako run`, `hako up`) |
| `--systemd` | Boots systemd as the guest's main process, so `systemctl` and services work; implies `--privileged` (`hako run`, `hako up`) |

They are for your own work. They exist only on the command line: the MCP server
and the Claude Code hook cannot turn them on, and `scripts/redteam.sh` checks
that the MCP server refuses them.

## Interactive shell: `-t`

```bash
hako run -t -- /bin/sh
hako run -t --image ubuntu:26.04 -- /bin/bash
hako run -t --mount "$PWD:/work" --cwd /work -- /bin/sh
```

- Keys go to the guest, and Ctrl-C goes to the guest command, not to hako.
- The guest's window size follows your terminal, including resizes.
- Standard input and output must both be a terminal. For piped input, use `-i`.
- SIGINT, SIGTERM and SIGHUP sent to hako go to the guest command. After
  SIGTERM or SIGHUP, hako sends SIGKILL 5 s later if the command is still
  running. Closing the window therefore ends the run through a clean stop.
- When hako ends, your terminal is put back as it was. This also happens after
  a timeout or a signal hako does not forward, such as SIGQUIT.
- `TERM` in the guest is `xterm-256color` when yours ends in `256color`,
  otherwise `xterm`. Set `--env TERM=...` to choose.

The guest decides what is drawn on your terminal. Its output passes through a
filter first:

- **Passes:** text, colour, cursor movement, erasing, scrolling, and screen modes
  such as the alternate screen, so shells and editors work.
- **Dropped:**
  - clipboard writes (OSC 52)
  - window titles, hyperlinks and inline graphics
  - every sequence that makes your terminal type a reply

`--raw` turns the filter off.

With `-t` and `--commit`, the commit is saved when the session ends in any of
these ways: `exit`, Ctrl-D, `poweroff` inside the VM, or closing the terminal.
The shell's exit status does not matter, because it is the status of the last
command you typed. hako does not commit after `--timeout` expires or if the VM
does not stop cleanly. It prints the reason instead of `committed NAME`.

To work interactively in a sandbox that stays up, use `hako exec -t NAME`.
Each `hako exec` starts a new process in the same VM, with its own PID
namespace. Closing the terminal of a `hako exec -t` stops that command only.

## All capabilities: `--privileged`

```bash
hako run --privileged -- mount -t tmpfs none /mnt
```

Every guest process gets all Linux capabilities. The masked and read-only
`/proc` paths are removed. Programs that manage the machine need this, for
example `dockerd`, `mount` and network configuration.

The VM is still the boundary:

- read-only shares are enforced on the host side
- the guest init disk, which all VMs share, is attached read-only on the host side
- the guest disk is a private copy

What changes is inside the guest. Root there can do whatever root can do on a
Linux machine. With `--network` and a writable share, a `--privileged` guest is
an ordinary Linux machine with access to that directory and to your network.
That is fine for your own work, but not for code you do not trust.

## systemd: `--systemd`

By default the guest's main process is `sleep infinity`, so there is no
`systemctl`. With `--systemd`, hako boots systemd instead:

- It starts `/sbin/init` as the guest's main process, with `container=hako` set.
- It turns on everything `--privileged` turns on.
- It mounts tmpfs on `/run` (mode 755), `/run/lock` and `/tmp` (mode 1777).
- It waits up to 30 s for systemd to report that boot is finished, then runs
  your command. When systemd reports `degraded`, hako prints the hint
  `systemctl --failed`. When the wait runs out, hako says so and runs the
  command anyway.

The image must contain systemd. Otherwise hako stops with
`the image has no systemctl; install systemd and systemd-sysv in it first`.
`--systemd` cannot be combined with `--lean`, because a lean guest does not
mount `/sys` or cgroups.

On an M4 with Ubuntu 26.04, booting to systemd `running` takes about 1.9 s,
compared with 0.3 s without `--systemd`. Stopping takes about 0.1 s. To pay the
boot once, use a sandbox that stays up:

```bash
hako up dev --systemd --network --memory 2048 --from u26-systemd
hako exec dev -- systemctl status
hako down dev
```

### Make an image with systemd and Docker

Official images such as `ubuntu:26.04` do not include systemd. Install it once
and save the result as a commit. This example also installs Docker and creates
a `ubuntu` user with passwordless `sudo`. It takes about 90 s:

```bash
hako run --network --privileged --fs-size 8192 --memory 2048 \
  --image ubuntu:26.04 --commit u26-systemd -- /bin/bash -c '
set -e
export DEBIAN_FRONTEND=noninteractive
apt-get -o Acquire::Retries=5 update -qq
apt-get -o Acquire::Retries=5 install -y -qq systemd systemd-sysv dbus sudo docker.io >/dev/null
id ubuntu >/dev/null 2>&1 || useradd -m -s /bin/bash ubuntu
echo "ubuntu ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/ubuntu
chmod 440 /etc/sudoers.d/ubuntu
usermod -aG docker ubuntu
apt-get clean'
hako commit ls     # u26-systemd is listed
```

The commit is saved only if the command exits 0. If `apt-get` fails on a
network problem, run the command again.

### Use Docker in it

As an interactive shell:

```bash
hako run -t --systemd --network --memory 2048 --from u26-systemd -- su - ubuntu
```

```bash
sudo systemctl enable --now docker
systemctl is-active docker        # active
docker run --rm hello-world
exit                              # destroys the VM
```

Or in a sandbox that stays up:

```bash
hako up dk --systemd --network --memory 2048 --from u26-systemd
hako exec dk -- systemctl enable --now docker
hako exec dk -- docker run --rm hello-world
hako exec -t dk -- su - ubuntu                 # a shell; open more in other terminals
hako down dk --commit u26-systemd              # stop, saving the disk
```

Docker 29 runs with the overlayfs storage driver and cgroup v2. To get a root
shell instead, use `-- /bin/bash` in place of `-- su - ubuntu`.

Each run starts from a fresh copy of the commit. Everything changed inside the
VM is lost when it stops, including enabled services and pulled images. To keep
a change, make it in a run that has `--commit NAME`, or snapshot a running
sandbox with `hako commit save`, then boot with `--from NAME`.
