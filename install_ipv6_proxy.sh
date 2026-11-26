#!/usr/bin/env bash
# HTTP CONNECT proxy over IPv4 ingress / IPv6 egress. Run as root on your own VPS.
set -Eeuo pipefail
umask 077
trap 'echo "ERROR at line $LINENO; inspect the output above." >&2' ERR

WORKDIR=/home/proxy-installer
CONFDIR=/etc/3proxy-v6
BIN=/usr/local/bin/3proxy-v6
SERVICE=3proxy-v6.service
VERSION=0.9.9.4
FIRST_PORT=${FIRST_PORT:-10000}
COUNT=${COUNT:-${1:-}}
IP6_PREFIX=${IP6_PREFIX:-${2:-}}
IP4=${PUBLIC_IPV4:-}
IFACE=${IFACE:-}
fail() { echo "ERROR: $*" >&2; exit 1; }
[[ $EUID == 0 ]] || fail 'Run with sudo bash.'
[[ -d /run/systemd/system ]] || fail 'This installer requires systemd.'
if [[ -e "$WORKDIR/data.txt" || -e "$CONFDIR/3proxy.cfg" ]]; then
  fail 'Existing proxy data found. Back it up and remove the old installation before creating a new pool; no credentials were changed.'
fi
if command -v apt-get >/dev/null; then
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y build-essential curl ca-certificates iproute2 python3 tar
elif command -v dnf >/dev/null; then
  dnf install -y gcc make curl ca-certificates iproute python3 tar gzip
elif command -v yum >/dev/null; then
  yum install -y gcc make curl ca-certificates iproute python3 tar gzip
else
  fail 'Supported package managers: apt, dnf, yum.'
fi

[[ -n $IFACE ]] || IFACE=$(ip -6 route show default | awk 'NR==1{for(i=1;i<NF;i++)if($i=="dev"){print $(i+1);break}}')
[[ -n $IFACE ]] || fail 'No IPv6 default route; enable IPv6 on the VPS first.'
ip link show dev "$IFACE" >/dev/null
[[ -n $IP4 ]] || IP4=$(curl -4fsS --max-time 15 https://icanhazip.com)
IP4=$(python3 -c 'import ipaddress,sys; print(ipaddress.IPv4Address(sys.argv[1].strip()))' "$IP4")
if [[ -z $COUNT ]]; then read -r -p 'Number of proxies: ' COUNT; fi
if [[ -z $IP6_PREFIX ]]; then
  echo 'Current global IPv6 addresses:'
  ip -6 addr show dev "$IFACE" scope global
  read -r -p 'Enter the IPv6 subnet assigned/routed by your VPS provider (e.g. 2001:db8:1234:5678::/64): ' IP6_PREFIX
fi
# Validate before creating files. Only public global-unicast prefixes, not arbitrary addresses.
python3 - "$IP6_PREFIX" "$FIRST_PORT" "$COUNT" <<'PY'
import ipaddress, sys
try:
    prefix = ipaddress.IPv6Network(sys.argv[1], strict=True)
    first, count = map(int, sys.argv[2:])
    assert prefix.subnet_of(ipaddress.IPv6Network('2000::/3')), 'Use your provider-assigned global IPv6 prefix.'
    assert prefix.prefixlen <= 120, 'Subnet too small (use /120 or larger).'
    assert 1024 <= first <= 65535 and 1 <= count <= 65536-first, 'Invalid port range or count.'
    assert count < prefix.num_addresses-1, 'Not enough IPv6 addresses.'
except (ValueError, AssertionError) as e:
    sys.exit(str(e) or 'Invalid settings')
PY
LAST_PORT=$((FIRST_PORT + COUNT - 1))
echo "IPv4 endpoint: $IP4 | interface: $IFACE | subnet: $IP6_PREFIX | ports: $FIRST_PORT-$LAST_PORT"
# Do not replace the operating system's existing proxy service or binary.
if [[ ! -x $BIN ]]; then
  BUILD=$(mktemp -d)
  trap 'rm -rf "$BUILD"' EXIT
  curl -fL --retry 3 "https://github.com/3proxy/3proxy/archive/refs/tags/${VERSION}.tar.gz" -o "$BUILD/source.tar.gz"
  tar -xzf "$BUILD/source.tar.gz" -C "$BUILD"
  make -C "$BUILD/3proxy-$VERSION" -f Makefile.Linux -j2
  SOURCE_BIN=$(find "$BUILD/3proxy-$VERSION" -type f -name 3proxy -executable -print -quit)
  [[ -n $SOURCE_BIN ]] || fail '3proxy binary not found after build.'
  install -m 0755 "$SOURCE_BIN" "$BIN"
fi
id nobody >/dev/null || fail 'System account nobody missing.'
GROUP=$(id -gn nobody)
install -d -m 0700 "$WORKDIR"
install -d -m 0750 -o root -g "$GROUP" "$CONFDIR"
# Record assigned addresses and occupied TCP ports to avoid collisions.
ip -6 -o addr show > "$WORKDIR/existing-ipv6.txt"
ss -H -ltn > "$WORKDIR/existing-ports.txt"
python3 - "$IP6_PREFIX" "$FIRST_PORT" "$COUNT" "$IP4" "$WORKDIR" "$CONFDIR" <<'PY'
import ipaddress, pathlib, re, secrets, sys
prefix, first, count, public, work, conf = sys.argv[1:]
network = ipaddress.IPv6Network(prefix)
first, count = int(first), int(count)
work, conf = pathlib.Path(work), pathlib.Path(conf)
used = {int(ipaddress.IPv6Address(x)) for x in re.findall(r'\binet6\s+([^/\s]+)', (work/'existing-ipv6.txt').read_text())}
for line in (work/'existing-ports.txt').read_text().splitlines():
    cols = line.split()
    if len(cols) >= 4:
        p = cols[3].rsplit(':', 1)[-1]
        if p.isdigit() and first <= int(p) < first+count:
            sys.exit(f'TCP port {p} is already in use.')
if count > network.num_addresses - 1 - sum(x in network for x in map(ipaddress.IPv6Address, used) if int(x) != int(network.network_address)):
    sys.exit('Not enough unused IPv6 addresses.')
records = []
for port in range(first, first+count):
    while True:
        n = int(network.network_address) + 1 + secrets.randbelow(network.num_addresses-1)
        if n not in used:
            used.add(n)
            break
    records.append((f'usr{port}_{secrets.token_hex(4)}', secrets.token_hex(16), public, port, str(ipaddress.IPv6Address(n))))
with (work/'data.txt').open('w') as f, (work/'proxy.txt').open('w') as out, (conf/'3proxy.cfg').open('w') as cfg:
    cfg.write('maxconn 100\nnscache 65536\nnscache6 65536\ntimeouts 1 5 30 60 180 1800 15 60\nlog\n')
    for user, password, ip, port, ipv6 in records:
        f.write(f'{user}/{password}/{ip}/{port}/{ipv6}\n')
        out.write(f'{ip}:{port}:{user}:{password}\n')
        cfg.write(f'users {user}:CL:{password}\n')
    cfg.write('auth strong\n')
    for user, password, ip, port, ipv6 in records:
        # Refuse destinations in local/private/special-use ranges; only allow the assigned user.
        cfg.write('flush\ndeny * * 127.0.0.0/8,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,169.254.0.0/16,::1/128,fc00::/7,fe80::/10,::ffff:0:0/96\n')
        cfg.write(f'allow {user}\nproxy -6 -n -a -p{port} -i0.0.0.0 -e{ipv6}\n')
    cfg.write('flush\n')
PY
chmod 0600 "$WORKDIR/data.txt" "$WORKDIR/proxy.txt"
chown root:"$GROUP" "$CONFDIR/3proxy.cfg"
chmod 0640 "$CONFDIR/3proxy.cfg"
# Use /128 assignments to avoid replacing the existing subnet route. Restore on reboot.
printf '#!/usr/bin/env bash\nset -euo pipefail\nIFACE=%q\n' "$IFACE" > "$CONFDIR/add-addresses.sh"
cat >> "$CONFDIR/add-addresses.sh" <<'EOF'
while IFS=/ read -r user password ip port ipv6; do
  ip -6 addr replace "$ipv6/128" dev "$IFACE"
done < /home/proxy-installer/data.txt
# Give IPv6 duplicate address detection time to complete.
for ((i=0;i<20;i++)); do
  if ! ip -6 addr show dev "$IFACE" tentative | grep -q 'inet6'; then break; fi
  sleep 1
done
EOF
chmod 0700 "$CONFDIR/add-addresses.sh"
cat > /etc/systemd/system/3proxy-v6.service <<EOF
[Unit]
Description=Authenticated IPv6 egress HTTP proxy pool
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=nobody
Group=$GROUP
ExecStartPre=+$CONFDIR/add-addresses.sh
ExecStart=$BIN $CONFDIR/3proxy.cfg
Restart=on-failure
RestartSec=5
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now "$SERVICE"
systemctl is-active --quiet "$SERVICE" || fail 'Service not active; inspect journalctl -u 3proxy-v6.'
# Do not alter existing firewall rules automatically. Allow inbound range from trusted clients only.
IFS=/ read -r TEST_USER TEST_PASS TEST_IP TEST_PORT TEST_V6 < "$WORKDIR/data.txt"
if TEST_OUT=$(curl -fsS --max-time 20 --proxy "http://127.0.0.1:$TEST_PORT" --proxy-user "$TEST_USER:$TEST_PASS" https://api6.ipify.org); then
  if [[ $(python3 -c 'import ipaddress,sys; print(ipaddress.IPv6Address(sys.argv[1].strip()) == ipaddress.IPv6Address(sys.argv[2]))' "$TEST_OUT" "$TEST_V6" 2>/dev/null || true) == True ]]; then
    echo "First proxy egress test passed: $TEST_OUT"
  else
    echo 'WARNING: IPv6 egress differs from expected; verify routing.' >&2
  fi
else
  echo 'WARNING: local proxy egress test failed. Verify routed subnet, IPv6 connectivity and service logs.' >&2
fi
printf '\nProxy list (%s entries): %s/proxy.txt\nFormat: IP:PORT:USER:PASSWORD\n' "$COUNT" "$WORKDIR"
echo "Allow inbound TCP $FIRST_PORT-$LAST_PORT from trusted client IPs in your VPS firewall/security group."
echo "Read the list with: sudo cat $WORKDIR/proxy.txt"
