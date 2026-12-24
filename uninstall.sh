#!/bin/sh
/etc/init.d/vpnroute stop
/etc/init.d/vpnroute disable
sed -i '/vpnroute-apply/d' /etc/crontabs/root
/etc/init.d/cron restart
for s in zone fwd dns dot; do uci -q delete "firewall.vpnroute_$s"; done
uci commit firewall
uci -q delete dhcp.@dnsmasq[0].confdir
uci -q delete dhcp.@dnsmasq[0].filter_aaaa
uci commit dhcp
rm -f /etc/dnsmasq.d/10-vpnroute.conf /usr/bin/vpnroute-lists /usr/bin/vpnroute-nft /usr/bin/vpnroute-apply /usr/bin/vpnroute-test /etc/init.d/vpnroute /etc/hotplug.d/iface/99-vpnroute
sed -i '/vpnroute/d; /^\/etc\/dnsmasq.d\/$/d' /etc/sysupgrade.conf
/etc/init.d/firewall restart >/dev/null 2>&1
/etc/init.d/dnsmasq restart
echo "removed. Your lists and config backups are still in /etc/vpnroute"
