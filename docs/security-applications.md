# Security work

A VM that boots in 0.3 s, has no network, sees only the directories you name
and is destroyed afterwards is a good place for the part of security work that
is "I need to open this, and I would rather not do it on my Mac".

## Look at files you do not trust

Parsers are attack surface. `file`, `7z`, `strings` on a file from an unknown
sender run inside the guest, on a read-only share, with no network:

```bash
hako run --network --commit triage-tools -- apk add --no-cache file binutils 7zip yara   # once
hako run --from triage-tools --mount ~/Downloads/suspicious:/samples:ro -- \
    sh -c 'cd /samples && sha256sum * && file * && 7z l *.zip'
```

`examples/untrusted_file_triage.py` does this for a whole directory and prints
a JSON report: hashes, types, archive listings, URLs and a few telling strings.
The host never parses the files; it only relays text. Treat that text as
attacker-controlled too: print it as data, do not paste it into a shell.

`:ro` matters here. The share is read-only on the host side, so nothing in the
guest can alter or delete evidence.

## See what an installer does before you let it near your machine

```bash
hako up try --network                       # it needs to download things
hako exec try -- sh -c 'touch /tmp/mark; wget -qO- https://example.com/install.sh | sh'
hako exec try -- sh -c 'find / -xdev -newer /tmp/mark -type f 2>/dev/null | head -100'   # what it wrote
hako exec try -- sh -c 'ps; netstat -ltn 2>/dev/null'                                    # what it left running
hako down try
```

This answers "what does this script do on a clean Linux box" for a script that
is merely careless. One that is built to deceive can hide from checks that run
next to it, and with `--network` it can talk to the internet and to services
on your Mac that listen on all interfaces. Keep the question modest.

## Run a tool from the internet with one directory visible

A linter, a converter, a scanner you have not audited, pointed at exactly the
directory it needs and nothing else:

```bash
hako run --network --image node:22-alpine --commit npx-tool -- npm install -g some-cli   # once
hako run --from npx-tool --mount "$PWD/docs:/in:ro" --mount "$PWD/out:/out" -- some-cli /in -o /out
```

No access to `~/.ssh`, the keychain, browser profiles or the rest of the
disk, and after the install step, no network either. This is the practical
answer to a compromised package: its postinstall script runs in a VM that has
nothing worth stealing.

## Reproduce a Linux issue in a clean room

`--from` a commit gives the same disk every time; `hako commit save` freezes a
state you can come back to; ten copies boot side by side.

```bash
hako up repro --image alpine:3.20
hako exec repro -- sh -c '...set up the service...'
hako commit save repro before-trigger
hako run --from before-trigger -- sh -c '...try input A...'
hako run --from before-trigger -- sh -c '...try input B...'
```

The guest is Linux on arm64 with a kernel built for fast boot, not for
debugging: no kernel modules, a fixed config. It suits userspace work.

## Contain an agent doing security tasks

An agent that runs scanners, builds proof-of-concept code or digs through a
codebase makes mistakes at machine speed. Give it `hako mcp` or the Claude
Code hook ([agents.md](agents.md)) and the mistakes land in a VM. Share the
target read-only and collect results through `sandbox_read_file` or a separate
output directory.

## Where this stops

- **It is not a malware lab.** hako does not monitor the guest, capture its
  traffic or hide that it is a VM. The guest is Linux on arm64: it will not run
  Windows or macOS binaries, or x86 code.
- **A VM is a strong boundary, not a perfect one.** Hypervisor escapes exist.
  For samples built by capable attackers, use a dedicated, disposable machine.
- **Output is hostile.** Terminal escape sequences are filtered when stdout is
  a terminal, and captured output is size-capped, but a file name or a string
  from a sample is still attacker-controlled text when your own script handles
  it.
- **`--network` exposes more than the internet.** The guest can reach services
  on the Mac that listen on all interfaces. Check what you have listening
  (`lsof -iTCP -sTCP:LISTEN -n -P | grep '\*:'`) before giving an untrusted
  guest a network.
- **A writable share is trust.** See the share guard and its limits in
  [security.md](security.md). For untrusted inputs, share `:ro` and write
  results to a separate, empty directory.
