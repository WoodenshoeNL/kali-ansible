#!/usr/bin/env bash
# configure-network.sh — make a fresh Ubuntu VM network exactly like ubuntu-hermes.
#
# What "the same way" means on this VM:
#   * netplan renderer NetworkManager, DHCP (ipv4 auto) on the primary interface,
#     IPv6 ignored (vmware NAT has no router), systemd-networkd disabled
#   * systemd-resolved stub resolver (/etc/resolv.conf -> stub-resolv.conf)
#   * no direct internet: http/https/ftp proxy via /etc/environment
#   * apt proxy via /etc/apt/apt.conf.d/95proxies (DIRECT for mnemonic.no)
#   * /etc/gai.conf pins IPv4 (AAAA records exist but IPv6 is unrouted)
#
# Usage (on the NEW vm):  sudo ./configure-network.sh
# Idempotent: safe to run more than once.

set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then echo "Run as root: sudo $0" >&2; exit 1; fi

PROXY_HOST="ekstern-proxy.mnemonic.no"
PROXY_URL="http://${PROXY_HOST}:8080"
# 10.0.0.0/8 + .htb: in-scope lab/HTB traffic must bypass the proxy
# (curl>=7.83 honors the CIDR; Go tools only honor the .htb suffix, use
# RedDagger tools/no-proxy for IP-based scans with Go scanners).
NO_PROXY_LIST=".mnemonic.no,mnemonic.no,localhost,127.0.0.1,::1,host.docker.internal,10.255.255.254,10.0.0.0/8,.htb"

# ---------------------------------------------------------------------------
# 0. Pick the primary interface: the one carrying the default route, else the
#    first non-lo/non-bridge ethernet interface (fresh VM: ens33 / enp0s1 ...).
# ---------------------------------------------------------------------------
IFACE="$(ip -o route get 1.1.1.1 2>/dev/null | grep -oP 'dev \K\S+' | head -1 || true)"
if [ -z "$IFACE" ]; then
  IFACE="$(ls -1 /sys/class/net | grep -E '^(en|eth)' | grep -vE '^(docker|br-|vnet)' | head -1 || true)"
fi
[ -n "$IFACE" ] || { echo "No candidate network interface found." >&2; exit 1; }
echo "==> Primary interface: $IFACE"

# ---------------------------------------------------------------------------
# 1. Netplan: one file, NetworkManager renderer, DHCPv4, no IPv6.
#    Written as a single merged file (01-...) so a leftover cloud-init file
#    (50-cloud-init.yaml, which netplan would merge on top) cannot re-add
#    IPv6/SLAAC; the old file is moved aside, not deleted.
# ---------------------------------------------------------------------------
echo "==> Writing /etc/netplan/01-network-manager-all.yaml"
chmod 600 /etc/netplan/01-network-manager-all.yaml 2>/dev/null || true   # readable below
if [ -f /etc/netplan/50-cloud-init.yaml ]; then
  mv /etc/netplan/50-cloud-init.yaml /etc/netplan/50-cloud-init.yaml.disabled
  echo "    moved 50-cloud-init.yaml aside (netplan merges it otherwise)"
fi
for f in /etc/netplan/*.yaml; do
  [ -e "$f" ] || continue
  [ "$f" = "/etc/netplan/01-network-manager-all.yaml" ] && continue
  mv "$f" "$f.disabled"
  echo "    moved $(basename "$f") aside"
done

# No ipv6-method key here: it needs netplan >= 0.105 (older Ubuntu rejects the
# file). dhcp6:false with no ipv6 addresses makes netplan generate
# ipv6.method=ignore in the NM profile anyway, and the sysctl below keeps
# IPv6 off regardless.
cat > /etc/netplan/01-network-manager-all.yaml <<EOF
# Managed by configure-network.sh — NetworkManager + DHCP, no IPv6 (see header).
network:
  version: 2
  renderer: NetworkManager
  ethernets:
    ${IFACE}:
      dhcp4: true
      dhcp6: false
EOF
chmod 600 /etc/netplan/01-network-manager-all.yaml

# ---------------------------------------------------------------------------
# 2. Services: NetworkManager + systemd-resolved on, systemd-networkd off.
# ---------------------------------------------------------------------------
echo "==> Enabling services"
systemctl enable --now NetworkManager systemd-resolved >/dev/null 2>&1
systemctl disable --now systemd-networkd >/dev/null 2>&1 || true

# IPv6 stays off across reboots even if something re-enables it in netplan.
cat > /etc/sysctl.d/90-disable-ipv6.conf <<'EOF'
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
EOF

# ---------------------------------------------------------------------------
# 3. Proxy environment for every shell (/etc/environment).
# ---------------------------------------------------------------------------
echo "==> Proxy environment -> /etc/environment"
sed -i '/^\s*\(#\)\?\(http\|https\|ftp\|no\)_\?[Pp][Rr][Oo][Xx][Yy]\?=/Id; /^\s*\(#\)\?\(HTTP\|HTTPS\|FTP\|NO\)_PROXY=/d' /etc/environment
cat >> /etc/environment <<EOF
http_proxy="${PROXY_URL}"
https_proxy="${PROXY_URL}"
ftp_proxy="${PROXY_URL}"
HTTP_PROXY="${PROXY_URL}"
HTTPS_PROXY="${PROXY_URL}"
FTP_PROXY="${PROXY_URL}"
no_proxy="${NO_PROXY_LIST}"
NO_PROXY="${NO_PROXY_LIST}"
EOF

# ---------------------------------------------------------------------------
# 4. Apt proxy.
# ---------------------------------------------------------------------------
echo "==> Apt proxy -> /etc/apt/apt.conf.d/95proxies"
cat > /etc/apt/apt.conf.d/95proxies <<EOF
Acquire::http::Proxy "${PROXY_URL}";
Acquire::https::Proxy "${PROXY_URL}";
Acquire::http::Proxy::mnemonic.no "DIRECT";
Acquire::https::Proxy::mnemonic.no "DIRECT";
Acquire::http::Proxy::localhost "DIRECT";
Acquire::https::Proxy::localhost "DIRECT";
EOF

# ---------------------------------------------------------------------------
# 5. IPv4 preference: AAAA records exist but IPv6 is unrouted here, so pin A
#    records (otherwise curl/wget burn time on Errno 101 "Network unreachable").
# ---------------------------------------------------------------------------
echo "==> IPv4 preference -> /etc/gai.conf"
grep -q '^\s*precedence\s*::ffff:0:0/96' /etc/gai.conf 2>/dev/null || \
  echo 'precedence ::ffff:0:0/96  100' >> /etc/gai.conf

# ---------------------------------------------------------------------------
# 6. Apply.
# ---------------------------------------------------------------------------
echo "==> Applying"
sysctl --system >/dev/null 2>&1 || true
systemctl restart systemd-resolved NetworkManager
netplan try --timeout=30 >/dev/null 2>&1 || netplan apply
sleep 3

# ---------------------------------------------------------------------------
# 7. Verify.
# ---------------------------------------------------------------------------
echo "==> Result"
ip -br addr show "$IFACE"
ip route | grep default || echo "    WARNING: no default route yet (give it a moment: dhclient/reconnect)"
resolvectl status "$IFACE" 2>/dev/null | grep -E 'DNS Server' || true
if curl -fsS --max-time 15 -o /dev/null https://deb.debian.org/ ; then
  echo "    internet via proxy: OK"
else
  echo "    WARNING: https via proxy failed — check proxy reachability: curl -v ${PROXY_URL}"
fi
echo "Done."
