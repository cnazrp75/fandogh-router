#!/bin/sh
set -u

BASE="${BASE:-https://raw.githubusercontent.com/cnazrp75/fandogh-router/main}"
VPN_IF="${VPN_IF:-vpn}"

say() { echo "[fandogh] $*"; }
retry() {
  for t in 1 2 3; do
    "$@" >/tmp/vpnroute-install.log 2>&1 && return 0
    sleep 3
  done
  tail -5 /tmp/vpnroute-install.log >&2
  return 1
}
die() { echo "[fandogh] ERROR: $*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "run as root"
[ -f /etc/openwrt_release ] || die "this is not OpenWrt"
uci -q get "network.$VPN_IF.proto" >/dev/null || die "no interface named '$VPN_IF'. Do step 3 first, or run with VPN_IF=<name>"

WORK=$(mktemp -d)
RULES="$WORK/rules"
touch "$RULES"

cleanup() {
  while read -r r; do ip rule del $r 2>/dev/null; done < "$RULES"
  [ -f "$WORK/resolv.conf" ] && cat "$WORK/resolv.conf" > /tmp/resolv.conf
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 1' INT TERM

rule() { ip rule add "$@" && echo "$*" >> "$RULES"; }

FILES="usr/bin/vpnroute-lists usr/bin/vpnroute-nft usr/bin/vpnroute-apply usr/bin/vpnroute-test etc/init.d/vpnroute etc/hotplug.d/iface/99-vpnroute etc/vpnroute/manual.txt etc/vpnroute/exclude.txt"

BACKUP="/etc/vpnroute/backup-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP"
cp /etc/config/network /etc/config/firewall /etc/config/dhcp "$BACKUP/"
chmod 700 "$BACKUP"
say "config backup: $BACKUP"

say "configuring the VPN interface"
uci set "network.$VPN_IF.ip4table=100"
uci set "network.$VPN_IF.peerdns=0"
[ -n "$(uci -q get "network.$VPN_IF.mtu")" ] || uci set "network.$VPN_IF.mtu=1300"
[ "$(uci -q get "network.$VPN_IF.proto")" = openconnect ] && uci set "network.$VPN_IF.no_dtls=1"
uci commit network

say "connecting the VPN"
/etc/init.d/network reload
sleep 2
ifdown "$VPN_IF"
ifup "$VPN_IF"
n=0
until ifstatus "$VPN_IF" | jsonfilter -e '@.up' | grep -q true; do
  n=$((n + 1))
  [ "$n" -ge 45 ] && die "the VPN did not connect. Check it in LuCI, then run this again"
  sleep 1
done
sleep 2

say "sending this installer's own downloads through the VPN"
DEV=$(ifstatus "$VPN_IF" | jsonfilter -e '@.l3_device')
SERVER=$(uci -q get "network.$VPN_IF.uri" || uci -q get "network.$VPN_IF.server")
SERVER=$(echo "$SERVER" | sed -e 's#^[a-z]*://##' -e 's#[:/].*##')
{
  echo "$SERVER" | grep -E '^[0-9.]+$' || nslookup "$SERVER" 2>/dev/null | awk '/^Name:/ { seen = 1 } seen && /^Address/ { print $NF }'
  ip route show | awk '$2 == "via" { print $1 }'
} | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | sort -u > "$WORK/servers"
[ -s "$WORK/servers" ] || die "could not find the VPN server address"
while read -r a; do rule to "$a" table main priority 28000; done < "$WORK/servers"
for net in $(ip route show | awk '$1 ~ /\// { print $1 }'); do rule to "$net" table main priority 28000; done
rule iif lo table 100 priority 28001
cat /tmp/resolv.conf > "$WORK/resolv.conf"
vpn_dns() { echo "nameserver 8.8.8.8" > /tmp/resolv.conf; }
vpn_dns
ip route get 8.8.8.8 | grep -q "dev $DEV" || die "traffic does not reach the VPN"

say "downloading files"
for f in $FILES; do
  mkdir -p "$WORK/$(dirname "$f")"
  retry wget -O "$WORK/$f" "$BASE/files/$f" || die "download failed: $f"
  [ -s "$WORK/$f" ] || die "empty download: $f"
done

say "installing packages"
if command -v apk >/dev/null; then
  retry apk update || die "apk update failed"
  retry apk add curl jq ca-bundle ip-full || die "package install failed"
  if ! apk info -e dnsmasq-full >/dev/null 2>&1; then
    cp /etc/config/dhcp "$WORK/dhcp"
    apk del dnsmasq >/dev/null 2>&1
    vpn_dns
    if ! retry apk add dnsmasq-full; then
      apk add dnsmasq >/dev/null 2>&1
      cp "$WORK/dhcp" /etc/config/dhcp
      /etc/init.d/dnsmasq restart
      die "dnsmasq-full install failed, the old dnsmasq is back"
    fi
    cp "$WORK/dhcp" /etc/config/dhcp
  fi
else
  retry opkg update || die "opkg update failed"
  retry opkg install curl jq ca-bundle ip-full || die "package install failed"
  if ! opkg list-installed | grep -q '^dnsmasq-full '; then
    (cd "$WORK" && opkg download dnsmasq-full >/dev/null) || die "could not download dnsmasq-full"
    cp /etc/config/dhcp "$WORK/dhcp"
    opkg install libnettle8 libnetfilter-conntrack3 nftables-json >/dev/null
    opkg remove dnsmasq >/dev/null
    opkg install "$WORK"/dnsmasq-full*.ipk >/dev/null || die "dnsmasq-full install failed"
    cp "$WORK/dhcp" /etc/config/dhcp
  fi
fi
dnsmasq --version | grep -qw nftset || die "this dnsmasq has no nftset support"

say "installing scripts"
for f in $FILES; do
  case "$f" in
    etc/vpnroute/*) [ -f "/$f" ] && continue ;;
  esac
  mkdir -p "/$(dirname "$f")"
  cp "$WORK/$f" "/$f"
done
chmod 755 /usr/bin/vpnroute-* /etc/init.d/vpnroute /etc/hotplug.d/iface/99-vpnroute
echo "VPN_IF=$VPN_IF" > /etc/vpnroute/vpnroute.conf

say "configuring the firewall"
LAN_ZONE=""
VPN_ZONE=""
i=0
while uci -q get "firewall.@zone[$i]" >/dev/null; do
  [ "$(uci -q get "firewall.@zone[$i].name")" = lan ] && LAN_ZONE="firewall.@zone[$i]"
  for n in $(uci -q get "firewall.@zone[$i].network"); do
    [ "$n" = "$VPN_IF" ] && VPN_ZONE="firewall.@zone[$i]"
  done
  i=$((i + 1))
done
[ -n "$LAN_ZONE" ] || die "no firewall zone named lan"
if [ -n "$(uci -q get network.lan.gateway)" ]; then
  uci set "$LAN_ZONE.masq=1"
  uci set "$LAN_ZONE.masq_allow_invalid=1"
fi
if [ -z "$VPN_ZONE" ]; then
  uci set firewall.vpnroute_zone=zone
  uci set firewall.vpnroute_zone.name=vpnzone
  uci set firewall.vpnroute_zone.input=REJECT
  uci set firewall.vpnroute_zone.output=ACCEPT
  uci set firewall.vpnroute_zone.forward=REJECT
  uci set firewall.vpnroute_zone.masq=1
  uci set firewall.vpnroute_zone.mtu_fix=1
  uci set "firewall.vpnroute_zone.network=$VPN_IF"
  uci set firewall.vpnroute_fwd=forwarding
  uci set firewall.vpnroute_fwd.src=lan
  uci set firewall.vpnroute_fwd.dest=vpnzone
fi
uci set firewall.vpnroute_dns=redirect
uci set firewall.vpnroute_dns.name=Force-LAN-DNS-to-router
uci set firewall.vpnroute_dns.src=lan
uci set firewall.vpnroute_dns.src_dport=53
uci set firewall.vpnroute_dns.dest_port=53
uci set firewall.vpnroute_dns.proto='tcp udp'
uci set firewall.vpnroute_dns.family=ipv4
uci set firewall.vpnroute_dns.target=DNAT
uci set firewall.vpnroute_dot=rule
uci set firewall.vpnroute_dot.name=Block-DoT-853
uci set firewall.vpnroute_dot.src=lan
uci set firewall.vpnroute_dot.dest='*'
uci set firewall.vpnroute_dot.dest_port=853
uci set firewall.vpnroute_dot.proto='tcp udp'
uci set firewall.vpnroute_dot.target=REJECT
uci commit firewall

say "configuring DNS"
mkdir -p /etc/dnsmasq.d
uci set dhcp.@dnsmasq[0].confdir=/etc/dnsmasq.d
uci set dhcp.@dnsmasq[0].filter_aaaa=1
uci commit dhcp

touch /etc/crontabs/root
grep -q vpnroute-apply /etc/crontabs/root || echo '17 4 * * 1 /usr/bin/vpnroute-apply >/dev/null 2>&1' >> /etc/crontabs/root
/etc/init.d/cron enable
/etc/init.d/cron restart

touch /etc/sysupgrade.conf
for p in /etc/vpnroute/ /etc/dnsmasq.d/ /usr/bin/vpnroute-lists /usr/bin/vpnroute-nft /usr/bin/vpnroute-apply /usr/bin/vpnroute-test /etc/init.d/vpnroute /etc/hotplug.d/iface/99-vpnroute; do
  grep -qxF "$p" /etc/sysupgrade.conf || echo "$p" >> /etc/sysupgrade.conf
done

say "starting"
cleanup_rules() { while read -r r; do ip rule del $r 2>/dev/null; done < "$RULES"; : > "$RULES"; rm -f "$WORK/resolv.conf"; }
cleanup_rules
/etc/init.d/vpnroute enable
/etc/init.d/vpnroute start || die "nft table failed to load"
/etc/init.d/firewall restart >/dev/null 2>&1
say "building the list (takes a minute)"
/usr/bin/vpnroute-apply || die "building the list failed. Run again later: vpnroute-apply"

say "testing"
/usr/bin/vpnroute-test youtube.com digikala.com
say "done"
