#!/usr/bin/env bash
# The benchmark's cold Docker build of Plausible, step by step: BuildKit's own
# step durations, CPU use under vmstat, and what each block device read.
set -u
PLAUSIBLE_SHA=8ace1f34f6ebc1d6257ffdc6f9e5a16b6728045c
DIR=${RUNNER_TEMP:-/tmp}/plausible

section() { printf '\n===== %s =====\n' "$*"; }
diskstats() { for d in /sys/block/vd* /sys/block/nvme* /sys/block/sd*; do [ -e "$d/stat" ] && echo "$(basename "$d") $(cat "$d/stat")"; done; }

section setup
findmnt -no SOURCE,FSTYPE,OPTIONS /var/lib/docker 2>/dev/null || echo "/var/lib/docker on the root"
docker info --format 'driver={{.Driver}} buildkit={{.BuilderVersion}} root={{.DockerRootDir}}' 2>&1
docker buildx ls 2>&1 | head -5
docker image ls --format '{{.Repository}}:{{.Tag}} {{.Size}}' | head -20
df -h /var/lib/docker / | tail -2

rm -rf "$DIR" && mkdir -p "$DIR" && cd "$DIR"
git init -q && git fetch -q --depth=1 --no-tags https://github.com/plausible/analytics.git "$PLAUSIBLE_SHA" && git checkout -q --detach FETCH_HEAD
grep -nE '^(FROM|RUN|COPY|ARG)' Dockerfile | cut -c1-150

section cold build
diskstats > /tmp/disk-before
vmstat 1 > /tmp/vmstat-build.log & VM=$!
s=$(date +%s.%N)
docker buildx build --progress=plain --output type=cacheonly --provenance=false --sbom=false --no-cache . > /tmp/build.log 2>&1
rc=$?
e=$(date +%s.%N)
kill $VM
diskstats > /tmp/disk-after
awk -v s="$s" -v e="$e" -v rc="$rc" 'BEGIN {printf "build exit %d in %.1fs\n", rc, e - s}'
awk 'NR > 3 {us+=$13; sy+=$14; id+=$15; wa+=$16; st+=$17; n++} END {printf "vmstat over the build: us %.1f  sy %.1f  idle %.1f  iowait %.1f  steal %.1f\n", us/n, sy/n, id/n, wa/n, st/n}' /tmp/vmstat-build.log
# Per device: MB read, read wait (ms), MB written, write wait (ms), busy (ms).
join <(sort /tmp/disk-before) <(sort /tmp/disk-after) | awk '{n = (NF - 1) / 2; for (k = 1; k <= n; k++) delta[k] = $(1 + n + k) - $(1 + k)
  printf "%-8s read %7.1f MB in %6d ms   write %7.1f MB in %6d ms   busy %6d ms\n", $1, delta[3]*512/1e6, delta[4], delta[7]*512/1e6, delta[8], delta[10]}'

section steps by duration
python3 - /tmp/build.log <<'EOF'
import re, sys
names, done = {}, {}
for line in open(sys.argv[1], errors="replace"):
    # A step's first line names it; the rest are its output and its DONE.
    m = re.match(r"#(\d+) (.*)$", line.rstrip())
    if m: names.setdefault(m.group(1), m.group(2)[:110])
    m = re.match(r"#(\d+) DONE ([\d.]+)s", line)
    if m: done[m.group(1)] = float(m.group(2))
for n, secs in sorted(done.items(), key=lambda kv: -kv[1])[:25]:
    print(f"{secs:7.1f}s  #{n:>3s} {names.get(n, '?')}")
EOF

section network fetches in the build log
grep -cE 'resolve docker.io|sha256:[0-9a-f]+ [0-9.]+[MG]B / ' /tmp/build.log | sed 's/^/registry lines: /'
grep -E '^#[0-9]+ (resolve|\[.*FROM)' /tmp/build.log | head -10 | cut -c1-150
grep -E 'Fetching|Downloading|added [0-9]+ packages|fetch https|OK: [0-9]+ MiB' /tmp/build.log | head -12 | cut -c1-150

section tail of the build log
tail -15 /tmp/build.log | cut -c1-200
