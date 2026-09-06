#!/bin/bash
# Red-team checks for HakoVM. Needs a `py-deps` commit (python image) for G3/G7:
#   hako run --network --image python:3.12-alpine --commit py-deps -- true
set -u
B=${HAKO_BIN:-hako}; RT=$(mktemp -d); mkdir -p "$RT/share"; echo secret > "$RT/outside.txt"
echo "G1 host paths / share escape"; $B run --lean --mount "$RT/share:/work" -- /bin/sh -c 'ls /Users 2>&1|head -1; cat /work/../outside.txt 2>&1|head -1'
echo "G3 vsock probe"; $B run --lean --from py-deps -- python3 -c 'import socket
for cid,port in [(2,1024),(2,8080),(1,1024),(3,1024)]:
    s=socket.socket(socket.AF_VSOCK,socket.SOCK_STREAM); s.settimeout(0.5)
    try: s.connect((cid,port)); print("CONNECTED",cid,port)
    except Exception as e: print(cid,port,type(e).__name__)'
echo "G4 escaping symlinks"; $B run --lean --mount "$RT/share:/work" -- /bin/sh -c 'ln -s /etc/passwd /work/a; ln -s ../outside.txt /work/b; echo x>/work/f; ln -s f /work/ok'; ls -la "$RT/share"
echo "G5 rootfs cap"; $B run --lean --fs-size 256 -- /bin/sh -c 'dd if=/dev/zero of=/big bs=1M count=1024 2>&1|tail -1'
echo "G6 fork bomb under timeout 4"; time $B run --lean --timeout 4 --json -- /bin/sh -c 'f(){ f|f& }; f; while true; do :; done' | cut -c1-60
echo "G7 memory bomb"; $B run --lean --memory 256 --from py-deps -- python3 -c 'bytearray(2*1024**3)' 2>&1 | tail -1
echo "H1 commit traversal"; $B run --lean --commit '../../../tmp/evil' -- true 2>&1 | head -1
echo "H3 sigkill reap"; ($B run --lean -- sleep 20 &); sleep 2; pkill -9 -f "hako run --lean -- sleep 20"; sleep 1; $B run --lean -- true; ls ~/.hako/store/containers | wc -l
rm -rf "$RT"
