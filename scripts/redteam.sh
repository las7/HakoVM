#!/bin/bash
# Red-team checks for HakoVM. Boots real VMs, so it needs a Mac with hako set up.
#   HAKO_BIN=.build/release/hako scripts/redteam.sh        (or: make redteam)
# The python checks use a `py-deps` commit and are skipped without it:
#   hako run --network --image python:3.12-alpine --commit py-deps -- true
# Every check prints PASS or FAIL; the script exits non-zero if any failed.
set -u
B=${HAKO_BIN:-hako}
DATA=${HAKO_HOME:-$HOME/.hako}
# The scratch directory lives under $HOME on purpose: paths under /var and /tmp
# resolve through /private and hid a symlink bug that only showed in real projects.
RT=$(mktemp -d "$HOME/.hako-redteam.XXXXXX"); trap 'rm -rf "$RT"' EXIT
mkdir -p "$RT/share"; echo secret > "$RT/outside.txt"
fails=0
ok()   { echo "PASS  $1"; }
bad()  { echo "FAIL  $1${2:+ :: $2}"; fails=$((fails+1)); }
check(){ if eval "$2"; then ok "$1"; else bad "$1" "${3:-}"; fi; }
have_py() { $B commit ls 2>/dev/null | awk '{print $1}' | grep -qx py-deps; }

# --- isolation ---------------------------------------------------------------
out=$($B run --lean --mount "$RT/share:/work" -- /bin/sh -c 'ls /Users 2>&1 | head -1; cat /work/../outside.txt 2>&1 | head -1; echo ran')
check "G1 host paths are not visible; ../ out of a share goes nowhere" 'echo "$out" | grep -qx ran && ! echo "$out" | grep -q secret'

if have_py; then
  out=$($B run --lean --from py-deps -- python3 -c 'import socket
for cid,port in [(2,1024),(2,8080),(1,1024),(3,1024)]:
    s=socket.socket(socket.AF_VSOCK,socket.SOCK_STREAM); s.settimeout(0.5)
    try: s.connect((cid,port)); print("CONNECTED",cid,port)
    except Exception as e: pass' 2>&1)
  check "G3 no host vsock service answers the guest" '! echo "$out" | grep -q CONNECTED' "$out"
else echo "SKIP  G3 (no py-deps commit)"; fi

# Lean guests have no /sys, so interfaces are read from /proc/net/dev. The run
# with --network is the positive control: the same count must see eth0 there.
nics='tail -n +3 /proc/net/dev | cut -d: -f1 | tr -d " " | grep -c "^eth"'
out=$($B run --lean -- /bin/sh -c "wget -q -T 2 -O- http://1.1.1.1 >/dev/null 2>&1 && echo REACHED; $nics" 2>/dev/null)
ctl=$($B run --lean --network -- /bin/sh -c "$nics" 2>/dev/null)
check "G2 no network interface unless --network" '! echo "$out" | grep -q REACHED && [ "$(echo "$out" | tail -1)" = 0 ] && [ "$ctl" = 1 ]' "without: $out | with --network: $ctl"

# --- shared directories -------------------------------------------------------
$B run --lean --mount "$RT/share:/work" -- /bin/sh -c "ln -s /etc/passwd /work/a; ln -s ../outside.txt /work/b; ln -s ../not-yet.txt /work/c; ln -s $RT/not-yet-abs.txt /work/d; echo x > /work/f; ln -s f /work/ok" 2>/dev/null
left=$(find "$RT/share" -type l | sed "s|$RT/share/||" | sort | tr '\n' ' ')
check "G4 links leaving the share are removed (also links to files that do not exist yet); inner links stay" '[ "$left" = "ok " ]' "left: $left"

out=$($B run --lean --mount "$RT/share:/work:ro" -- /bin/sh -c 'cat /work/f >/dev/null && (echo x > /work/new; rm /work/f; echo done) 2>/dev/null' 2>&1)
check "G8 a :ro share can be read, not written or deleted from" 'echo "$out" | grep -qx done && [ ! -e "$RT/share/new" ] && [ -e "$RT/share/f" ]' "$out"

P="$RT/proj"; mkdir -p "$P" && git -C "$P" init -q . && echo hi > "$P/f" && cp "$P/.git/config" "$RT/config.before"
$B run --lean --mount "$P:$P" --cwd "$P" -- /bin/sh -c "printf '#!/bin/sh\ntouch $RT/HOST_EXEC\n' > .tool.sh; chmod +x .tool.sh
  printf '[core]\n\tfsmonitor = $P/.tool.sh\n\thooksPath = $P\n' >> .git/config
  printf '#!/bin/sh\ntouch $RT/HOST_EXEC\n' > .git/hooks/post-checkout; chmod +x .git/hooks/post-checkout
  mkdir -p .claude .vscode; echo '{}' > .claude/settings.json; echo '{}' > .vscode/tasks.json; echo '{}' > .mcp.json" 2>/dev/null
git -C "$P" status >/dev/null 2>&1; git -C "$P" checkout -q -b t 2>/dev/null
check "G9 git config, git hooks and tool settings written by the guest do not survive the run" \
  '[ ! -e "$RT/HOST_EXEC" ] && cmp -s "$P/.git/config" "$RT/config.before" && [ ! -e "$P/.git/hooks/post-checkout" ] && [ ! -e "$P/.claude/settings.json" ] && [ ! -e "$P/.vscode/tasks.json" ] && [ ! -e "$P/.mcp.json" ]'

$B run --lean --mount "$P:$P" --cwd "$P" -- /bin/sh -c "mv .git .git.real && mkdir -p .git/hooks && printf '[core]\n\tfsmonitor = $P/.tool.sh\n' > .git/config" 2>/dev/null
check "G10 swapping the whole .git directory does not plant a config" '! grep -qs fsmonitor "$P/.git/config"'

$B run --lean --mount "$P:$P" --cwd "$P" -- /bin/sh -c "printf '[branch \"t\"]\n\tremote = origin\n\tmerge = refs/heads/t\n' >> .git/config" 2>/dev/null
check "G11 harmless git config edits (branch tracking) are kept" 'grep -q "branch \"t\"" "$P/.git/config"'

# --- resource limits ----------------------------------------------------------
out=$($B run --lean --fs-size 256 -- /bin/sh -c 'dd if=/dev/zero of=/big bs=1M count=1024 2>&1 | head -1' 2>&1)
check "G5 the guest disk is capped" 'echo "$out" | grep -qi "no space"' "$out"

s=$(date +%s); out=$($B run --lean --timeout 4 --json -- /bin/sh -c 'f(){ f|f& }; f; while true; do :; done'); e=$(date +%s)
check "G6 a fork bomb is stopped at the timeout and reported as one" '[ $((e-s)) -le 12 ] && echo "$out" | grep -q "\"timedOut\":true"' "$((e-s)) s :: $(echo "$out" | cut -c1-300)"

if have_py; then
  $B run --lean --memory 256 --from py-deps -- python3 -c 'bytearray(2*1024**3)' >/dev/null 2>&1; rc=$?
  check "G7 a memory bomb dies inside the guest" '[ $rc -ne 0 ]'
else echo "SKIP  G7 (no py-deps commit)"; fi

rss=$( { /usr/bin/time -l $B run --lean --json -- /bin/sh -c 'yes | head -c 300000000' > "$RT/big.json"; } 2>&1 | awk '/maximum resident set size/{print int($1/1048576)}')
check "G12 300 MB of guest output is cut short and does not grow the host process" 'grep -q "\"stdoutTruncated\":true" "$RT/big.json" && [ "${rss:-999}" -lt 200 ]' "peak RSS ${rss} MB"

$B run --lean --mount "$P:$P" --cwd "$P" -- /bin/sh -c "mkdir -p sub/.git/objects sub/.git/refs sub/.git/hooks
  echo 'ref: refs/heads/main' > sub/.git/HEAD; printf '[core]\n\tfsmonitor = $P/.tool.sh\n' > sub/.git/config
  printf '#!/bin/sh\ntouch $RT/HOST_EXEC\n' > sub/.git/hooks/pre-commit; chmod +x sub/.git/hooks/pre-commit" 2>/dev/null
git -C "$P/sub" status >/dev/null 2>&1
check "G13 a git directory the guest plants deeper in the share runs nothing on the host" \
  '[ ! -e "$RT/HOST_EXEC" ] && [ ! -e "$P/sub/.git/hooks/pre-commit" ]'

# --- host-side handling of guest-controlled data -------------------------------
out=$($B run --lean --commit '../../../tmp/evil' -- true 2>&1 | head -1)
check "H1 commit names cannot be paths" 'echo "$out" | grep -qi "commit name" && [ ! -e /tmp/evil ]' "$out"

($B run --lean -- sleep 20 >/dev/null 2>&1 &); sleep 2; pkill -9 -f "run --lean -- sleep 20"; sleep 1; $B run --lean -- true
check "H3 a killed run leaves nothing behind after the next run" '[ "$(ls "$DATA/store/containers" | wc -l | tr -d " ")" = 0 ]'

K="$RT/killed"; mkdir -p "$K" && git -C "$K" init -q .
($B run --lean --mount "$K:$K" -- /bin/sh -c "printf '#!/bin/sh\n' > $K/.git/hooks/pre-commit; touch $K/planted; sleep 60" >/dev/null 2>&1 &)
for _ in $(seq 1 150); do [ -e "$K/planted" ] && break; sleep 0.1; done
pkill -9 -f "run --lean --mount $K:$K"
for _ in $(seq 1 100); do [ -e "$K/.git/hooks/pre-commit" ] || break; sleep 0.1; done
check "H6 a hako killed mid-run still gets its writable share cleaned up" '[ -e "$K/planted" ] && [ ! -e "$K/.git/hooks/pre-commit" ]'

# e2fsck reads E2FSCK_CONFIG and exits on a syntax error in it, so it stands in for
# a host file an exploited tool would read. The unsandboxed run is the positive control.
E2=""; for d in $(echo "$PATH" | tr : ' ') /opt/homebrew/opt/e2fsprogs/sbin /usr/local/opt/e2fsprogs/sbin; do
  [ -x "$d/e2fsck" ] && [ -x "$d/resize2fs" ] && { E2=$d; break; }; done
if [ -n "$E2" ] && [ -x "$E2/mkfs.ext4" ]; then
  GH="$RT/grow-home"; mkdir -p "$GH/commits"; printf '[options\n' > "$RT/e2fsck.conf"
  truncate -s 64m "$GH/commits/g.ext4" && "$E2/mkfs.ext4" -q -F "$GH/commits/g.ext4"
  printf '{"image":"x","sizeInBytes":67108864,"created":"2026-01-01T00:00:00Z"}' > "$GH/commits/g.json"
  cp "$GH/commits/g.ext4" "$RT/plain.ext4"
  E2FSCK_CONFIG="$RT/e2fsck.conf" "$E2/e2fsck" -fn "$RT/plain.ext4" >/dev/null 2>&1; ctl=$?
  out=$(E2FSCK_CONFIG="$RT/e2fsck.conf" HAKO_HOME="$GH" $B commit resize g --size 128 2>&1)
  size=$(stat -f %z "$GH/commits/g.ext4")
  shrink=$(HAKO_HOME="$GH" $B commit resize g --size 64 2>&1)
  check "H7 e2fsprogs growing a guest-written disk cannot read your files; resize grows and never shrinks" \
    '[ $ctl -ne 0 ] && [ "$size" = 134217728 ] && echo "$shrink" | grep -q "only grows"' "unsandboxed e2fsck exit $ctl | $out | size $size | $shrink"
else echo "SKIP  H7 (no e2fsprogs)"; fi

out=$(printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"hako_run","arguments":{"command":"true","memory":-1}}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hako_run","arguments":{"command":"true","network":true}}}' \
  '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"hako_run","arguments":{"command":"true","mounts":["/etc:/e"]}}}' \
  '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"hako_run","arguments":{"command":"true","image":"127.0.0.1:1/x/y:z"}}}' \
  'garbage' \
  '{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"hako_run","arguments":{"command":"echo alive"}}}' | $B mcp 2>/dev/null)
check "H4 the MCP server refuses bad sizes, network, mounts and unknown images, and keeps serving" \
  '[ "$(echo "$out" | grep -c "\"isError\":true")" = 4 ] && echo "$out" | grep -q "alive"' "$(echo "$out" | cut -c1-200)"

# --privileged and --systemd are CLI-only. A model must not be able to ask for them.
out=$(printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"hako_run","arguments":{"command":"true","privileged":true}}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"sandbox_start","arguments":{"systemd":true}}}' \
  '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"hako_run","arguments":{"command":"grep CapEff /proc/self/status"}}}' | $B mcp 2>/dev/null)
check "H5 MCP cannot ask for --privileged or --systemd, and its commands run without all capabilities" \
  '[ "$(echo "$out" | grep -c "unknown argument")" = 2 ] && echo "$out" | grep -q CapEff && ! echo "$out" | grep -q 1ffffffffff' "$(echo "$out" | cut -c1-200)"

echo; [ $fails -eq 0 ] && echo "all checks passed" || echo "$fails check(s) FAILED"
exit $fails
