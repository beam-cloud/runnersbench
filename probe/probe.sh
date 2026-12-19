#!/usr/bin/env bash
# Where a Beam runner's time goes: network path, DNS, CPU wakeups, the
# virtio-fs root and a Redis build split by vmstat. Read-only apart from
# files under /tmp and /dev/shm.
set -u
GH_URL=https://github.com/lockyer-labs/runnersbench/releases/download/download-test/1g.bin
CF_DOWN=https://speed.cloudflare.com/__down
CF_UP=https://speed.cloudflare.com/__up
REDIS_VERSION=8.10.3
IF=$(ip -o -4 route show to default | awk '{print $5; exit}')

section() { printf '\n===== %s =====\n' "$*"; }
elapsed() { awk -v s="$1" -v e="$2" 'BEGIN {printf "%.3f", e - s}'; }

section system
nproc; lscpu | grep -E 'Model name|Thread|Core|Socket|MHz|Hypervisor|Flags' | cut -c1-200
uname -r; cat /proc/cmdline
echo "clocksource: $(cat /sys/devices/system/clocksource/clocksource0/current_clocksource)"
grep -H . /sys/devices/system/cpu/vulnerabilities/* | sed 's#.*/##' | cut -c1-120
sudo dmesg 2>/dev/null | grep -iE 'kvm|steal|clocksource|tsc|virtio|hypervisor' | head -30
mount | grep -E 'virtiofs| on / |/var/lib/docker|/home/runner|/tmp ' | cut -c1-200
free -m

section network config
echo "interface: $IF"
ip -d link show "$IF" | head -5; ip -4 addr show "$IF" | grep inet; ip route
sudo ethtool -i "$IF"; sudo ethtool -k "$IF" | grep -E 'segmentation|checksum|receive-offload|scatter'
sudo ethtool -l "$IF" 2>&1 | head -12; sudo ethtool -g "$IF" 2>&1 | head -12
echo "virtio features: $(cat /sys/class/net/$IF/device/features 2>/dev/null)"
tc qdisc show dev "$IF"
sysctl net.core.rmem_max net.core.wmem_max net.ipv4.tcp_rmem net.ipv4.tcp_wmem net.ipv4.tcp_congestion_control net.core.default_qdisc net.core.netdev_max_backlog net.ipv4.tcp_mtu_probing net.ipv4.tcp_ecn 2>&1
env | grep -i _proxy || echo "no proxy variables"

section path mtu
ip route get 1.1.1.1
for size in 1472 1452 1432 1400 1372 1352 1300 1252 1232 1200; do
  if ping -c1 -W2 -M do -s "$size" 1.1.1.1 >/dev/null 2>&1; then echo "largest DF ping payload to 1.1.1.1: $size (packet $((size + 28)))"; break; fi
done
ping -c1 -W2 -M do -s 1472 1.1.1.1 2>&1 | grep -iE 'mtu|frag|too long' | head -2
command -v tracepath >/dev/null && timeout 40 tracepath -n -m 12 1.1.1.1 2>&1 | head -16

section dns
cat /etc/resolv.conf | grep -v '^#'
resolvectl status 2>/dev/null | grep -E 'DNS Servers|Current DNS|Protocols' | head -6
for h in github.com codeload.github.com objects.githubusercontent.com registry-1.docker.io repo.hex.pm registry.npmjs.org archive.ubuntu.com; do
  s=$(date +%s.%N); getent ahostsv4 "$h" >/dev/null; e=$(date +%s.%N)
  printf '%-32s getent %ss\n' "$h" "$(elapsed "$s" "$e")"
done
for pass in 1 2; do
  for h in github.com codeload.github.com registry-1.docker.io repo.hex.pm registry.npmjs.org; do
    curl -s -o /dev/null -w "pass$pass %{url_effective} dns=%{time_namelookup} connect=%{time_connect} tls=%{time_appconnect} ttfb=%{time_starttransfer} ip=%{remote_ip}\n" "https://$h/"
  done
done
echo | openssl s_client -connect github.com:443 -servername github.com 2>/dev/null | openssl x509 -noout -issuer

counters() { nstat -z 2>/dev/null | awk '$1 ~ /^(TcpRetransSegs|TcpInSegs|TcpExtTCPLostRetransmit|TcpExtTCPOFOQueue|TcpExtTCPRcvQDrop|TcpExtTCPBacklogDrop|TcpExtTCPRcvCoalesce|TcpExtTCPSACKReorder|IpInDiscards|TcpExtTCPZeroWindowDrop|TcpExtTCPRcvCollapsed|TcpExtTCPRcvPruned)$/ {print $1, $2}'; ip -s link show "$IF" | sed -n '3,6p'; }
parallel() { # url-builder streams
  local f=$1 n=$2 start end
  start=$(date +%s.%N)
  for i in $(seq 0 $((n - 1))); do $f "$i" & done; wait
  end=$(date +%s.%N); echo "wall $(elapsed "$start" "$end")s"
}
gh_range() { curl -sL -r "$(( $1 * 50000000 ))-$(( ($1 + 1) * 50000000 - 1 ))" -o /dev/null -w "stream$1 %{speed_download} B/s %{http_code}\n" "$GH_URL"; }
cf_range() { curl -s -o /dev/null -w "stream$1 %{speed_download} B/s %{http_code}\n" "$CF_DOWN?bytes=50000000"; }
ln_range() { curl -s -o /dev/null -w "stream$1 %{speed_download} B/s %{http_code}\n" "$LINODE_URL"; }
LINODE_URL=http://speedtest.dallas.linode.com/100MB-dallas.bin

section download github cdn
curl -sL -r 0-199999999 -o /dev/null "$GH_URL"   # warm the edge
nstat -n >/dev/null 2>&1
curl -sL -r 0-199999999 -o /dev/null -w "single 200MB: %{speed_download} B/s in %{time_total}s %{http_code}\n" "$GH_URL" &
sleep 2; ss -tin state established '( dport = :443 )' | grep -E 'rtt|cwnd|mss' | head -4; wait
counters
nstat -n >/dev/null 2>&1
parallel gh_range 4
counters

section download cloudflare
curl -s -o /dev/null -w "single 50MB: %{speed_download} B/s in %{time_total}s %{http_code}\n" "$CF_DOWN?bytes=50000000"
nstat -n >/dev/null 2>&1
parallel cf_range 4
counters

section download linode dallas
curl -s -o /dev/null -w "single 100MB: %{speed_download} B/s in %{time_total}s %{http_code} ip=%{remote_ip} connect=%{time_connect}\n" "$LINODE_URL"
nstat -n >/dev/null 2>&1
parallel ln_range 4
counters

section upload cloudflare
head -c 100000000 /dev/urandom > /tmp/up.bin
curl -s -o /dev/null -X POST --data-binary @/tmp/up.bin -w "upload 100MB: %{speed_upload} B/s in %{time_total}s %{http_code}\n" "$CF_UP"
rm -f /tmp/up.bin

section cpu wakeups and process creation
python3 - <<'EOF'
import os, time
def pingpong(cpu_parent, cpu_child, n=20000):
    r1, w1 = os.pipe(); r2, w2 = os.pipe()
    pid = os.fork()
    if pid == 0:
        if cpu_child is not None: os.sched_setaffinity(0, {cpu_child})
        for _ in range(n): os.read(r1, 1); os.write(w2, b"x")
        os._exit(0)
    if cpu_parent is not None: os.sched_setaffinity(0, {cpu_parent})
    t = time.perf_counter()
    for _ in range(n): os.write(w1, b"x"); os.read(r2, 1)
    dt = time.perf_counter() - t
    os.waitpid(pid, 0); os.sched_setaffinity(0, set(range(os.cpu_count())))
    return dt / n * 1e6
print(f"pipe round trip, same vCPU:      {pingpong(0, 0):6.1f} us")
print(f"pipe round trip, across vCPUs:   {pingpong(0, 1):6.1f} us")
print(f"pipe round trip, unpinned:       {pingpong(None, None):6.1f} us")
EOF
s=$(date +%s.%N); for i in $(seq 2000); do /bin/true; done; e=$(date +%s.%N)
echo "fork+exec /bin/true: $(awk -v s="$s" -v e="$e" 'BEGIN {printf "%.1f", (e - s) / 2000 * 1e6}') us each"

section file lookups
python3 - <<'EOF'
import os, time
def stat_rate(path, n=100000):
    t = time.perf_counter()
    for i in range(n):
        try: os.stat(path % (i % 200) if "%" in path else path)
        except FileNotFoundError: pass
    return (time.perf_counter() - t) / n * 1e6
os.makedirs("/home/runner/probe-stat", exist_ok=True); open("/home/runner/probe-stat/f.h", "w").close()
open("/dev/shm/f.h", "w").close()
for label, path in [("root (virtio-fs), existing", "/usr/include/stdio.h"),
                    ("root (virtio-fs), missing", "/usr/include/nonexistent%d.h"),
                    ("home (block), existing", "/home/runner/probe-stat/f.h"),
                    ("home (block), missing", "/home/runner/probe-stat/nonexistent%d.h"),
                    ("tmpfs, existing", "/dev/shm/f.h"),
                    ("tmpfs, missing", "/dev/shm/nonexistent%d.h")]:
    print(f"stat {label:30s} {stat_rate(path):7.2f} us")
t = time.perf_counter(); n = 0
for root, dirs, files in os.walk("/usr/lib/gcc"): n += len(files)
print(f"walk /usr/lib/gcc: {n} files in {time.perf_counter() - t:.3f}s")
t = time.perf_counter(); n = 0
for root, dirs, files in os.walk("/usr/share/doc"): n += len(files)
print(f"walk /usr/share/doc: {n} files in {time.perf_counter() - t:.3f}s")
# The first lookup after the share's attribute and entry timeouts lapse goes
# back to virtiofsd; --cache=always keeps them for much longer than 1 s.
for label, path in [("existing", "/usr/include/stdlib.h"), ("missing", "/usr/include/nonexistent-reval.h")]:
    samples = []
    for _ in range(5):
        try: os.stat(path)
        except FileNotFoundError: pass
        time.sleep(1.5)
        t = time.perf_counter()
        try: os.stat(path)
        except FileNotFoundError: pass
        samples.append((time.perf_counter() - t) * 1e6)
    print(f"stat after 1.5 s idle, root {label}: " + " ".join(f"{s:.1f}" for s in samples) + " us")
EOF

section redis build
cd /tmp && curl -sL "https://github.com/redis/redis/archive/refs/tags/$REDIS_VERSION.tar.gz" -o redis.tgz
build() { # dir label [jobs]
  rm -rf "$1/redis-$REDIS_VERSION"; tar xzf /tmp/redis.tgz -C "$1"
  vmstat 1 > "/tmp/vmstat-$2.log" & local v=$!
  local s=$(date +%s.%N)
  make -s -C "$1/redis-$REDIS_VERSION/src" -j"${3:-$(nproc)}" MALLOC=libc BUILD_TLS=no >/dev/null 2>&1
  local e=$(date +%s.%N); kill $v
  awk -v label="$2" -v secs="$(elapsed "$s" "$e")" 'NR > 3 {us+=$13; sy+=$14; id+=$15; wa+=$16; st+=$17; n++} END {printf "%-22s %6.1fs  us %4.1f  sy %4.1f  idle %4.1f  iowait %4.1f  steal %4.1f\n", label, secs, us/n, sy/n, id/n, wa/n, st/n}' "/tmp/vmstat-$2.log"
}
mkdir -p /home/runner/probe-build /dev/shm/probe-build
build /home/runner/probe-build "block disk, first"
build /home/runner/probe-build "block disk, second"
build /dev/shm/probe-build "tmpfs"
build /dev/shm/probe-build "tmpfs, -j8" 8
cat /proc/pressure/cpu /proc/pressure/io 2>/dev/null
section done
