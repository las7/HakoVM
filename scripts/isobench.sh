#!/bin/bash
# Prints: name, fresh-env-to-/bin/true ms (5 runs), exec-in-running ms (p50 of 20)
ms() { python3 -c 'import time;print(int(time.time()*1000))'; }
timeit() { local s=$(ms); "$@" >/dev/null 2>&1; local e=$(ms); echo $((e-s)); }
p50() { sort -n | awk '{a[NR]=$1} END{print a[int(NR/2)+1]}'; }

echo "== fresh: /bin/true in a brand-new isolated environment (ms, 5 runs)"
printf "%-18s" "hako";               for i in 1 2 3 4 5; do printf "%s " $(timeit $HOME/microvm/.build/release/hako run --cpus 1 --memory 256 -- /bin/true); done; echo
printf "%-18s" "apple container";   for i in 1 2 3 4 5; do printf "%s " $(timeit container run --rm alpine:3.20 /bin/true); done; echo
printf "%-18s" "docker desktop";    for i in 1 2 3 4 5; do printf "%s " $(timeit docker run --rm alpine:3.20 /bin/true); done; echo
printf "%-18s" "sandbox-exec";      for i in 1 2 3 4 5; do printf "%s " $(timeit sandbox-exec -p '(version 1)(deny default)(allow process*)(allow file-read*)' /usr/bin/true); done; echo
printf "%-18s" "bare process";      for i in 1 2 3 4 5; do printf "%s " $(timeit /usr/bin/true); done; echo

echo
echo "== exec: /bin/true inside an already-running environment (ms, p50 of 20)"
docker run -d --name isob alpine:3.20 sleep 600 >/dev/null 2>&1
container run -d --name isob alpine:3.20 sleep 600 >/dev/null 2>&1
sleep 2
printf "%-18s" "apple container";   for i in $(seq 20); do timeit container exec isob /bin/true; done | p50
printf "%-18s" "docker desktop";    for i in $(seq 20); do timeit docker exec isob /bin/true; done | p50
if limactl list -f '{{.Status}}' tako-gvisor 2>/dev/null | grep -q Running; then
printf "%-18s" "lima (ssh)";        for i in $(seq 20); do timeit limactl shell tako-gvisor /bin/true; done | p50
fi
printf "%-18s" "hako";               $HOME/microvm/.build/release/hako bench --cpus 1 --memory 256 --execs 20 | grep exec | awk '{print $3}'
docker rm -f isob >/dev/null 2>&1; container rm -f isob >/dev/null 2>&1 || container stop isob >/dev/null 2>&1

echo
echo "== idle memory of the isolation layer (host RSS, MB)"
rss() { ps -o rss= -p "$@" 2>/dev/null | awk '{s+=$1} END{printf "%d", s/1024}'; }
container run -d --name isob alpine:3.20 sleep 600 >/dev/null 2>&1; sleep 3
printf "%-18s%s\n" "apple container" "$(rss $(pgrep -f 'container-runtime-linux|container-apiserver|container-core-images|container-network' | tr '\n' ' '))"
printf "%-18s%s\n" "docker desktop"  "$(rss $(pgrep -f 'com.docker.virtualization|com.docker.backend' | tr '\n' ' '))"
if limactl list -f '{{.Status}}' tako-gvisor 2>/dev/null | grep -q Running; then
printf "%-18s%s\n" "lima"            "$(rss $(pgrep -f 'lima.*hostagent|vz' | tr '\n' ' '))"
fi
container rm -f isob >/dev/null 2>&1 || container stop isob >/dev/null 2>&1
