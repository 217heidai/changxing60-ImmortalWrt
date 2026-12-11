#!/bin/sh
# Rebuild the fw4 flowtable with every interface in it (humanxp).
#
# Why this exists: fw4 builds the flowtable when it first runs, which is
# before wlan0 exists, so the table holds only br-lan/br-wifi and the real
# interfaces (sipa_eth0, usb0, wlan0) never get offloaded. And once a table
# exists, a plain `fw4 reload` fails with "Resource busy" on this 5.4 kernel.
# This script waits for wlan0 + sipa_eth0, then rebuilds the table with all
# five devices in it. Run it by hand after any `fw4 reload`, and once at boot
# from /etc/hotplug.d/iface/99-flowtable.
#
# The device collection itself is fixed at build time by
# openwrt/patches/fw4-sipa-offload.patch (mu300-linux), which makes fw4.uc
# resolve the real interfaces from netifd. This script only fixes the timing:
# it rebuilds the table after the interfaces exist. The two are complementary.
#
# RPS and the CPU governor are set here too (humanxp measured 200 -> 300+ Mbps
# with the three together). They are also managed by the normal mechanisms
# (99-mu300-net-rps for RPS, power-policy for the governor); setting them here
# is idempotent, so a second run changes nothing.
set -u

# Wait for the interfaces (up to 30 s). fw4 runs before wlan0 exists at boot.
i=0
while [ "$i" -lt 30 ]; do
    [ -e /sys/class/net/wlan0 ] && [ -e /sys/class/net/sipa_eth0 ] && break
    sleep 1; i=$((i + 1))
done
[ -e /sys/class/net/wlan0 ] && [ -e /sys/class/net/sipa_eth0 ] || {
    echo "flowtable-on: wlan0 or sipa_eth0 still missing after 30 s" >&2
    exit 1
}

# Drop the stale table first: on 5.4 a reload while a flowtable exists fails
# with "Resource busy" (the same reason 19-mu300-fw4 deletes it before an
# ifup reload). Deleting it in its own transaction is what makes the reload
# succeed; the flows take the ordinary path until the table is back.
nft delete flowtable inet fw4 ft 2>/dev/null || true

# Build the table with all devices, then put flow_offloading back to 0 so the
# next boot starts clean (no stale table) and this script runs again.
uci -q set firewall.@defaults[0].flow_offloading='1'
uci -q commit firewall
fw4 reload
uci -q set firewall.@defaults[0].flow_offloading='0'
uci -q commit firewall

# RPS: steer sipa_eth0 receive processing to CPU7 (the A76 big core).
[ -e /sys/class/net/sipa_eth0/queues/rx-0/rps_cpus ] &&
    echo 80 > /sys/class/net/sipa_eth0/queues/rx-0/rps_cpus 2>/dev/null || true

# CPU governor: performance on every policy (CPU0 768 MHz -> 2002 MHz).
# power-policy (opt/changxing60/bin/power-policy) owns the governor normally;
# this is the same setting, applied here so a manual rebuild does not leave
# the CPU on schedutil. To change it, set governor= in /etc/changxing60/power.conf
# and run `power-policy apply` instead of editing this script.
for p in /sys/devices/system/cpu/cpufreq/policy*; do
    [ -e "$p/scaling_governor" ] && echo performance > "$p/scaling_governor" 2>/dev/null || true
done

echo "flowtable-on: $(nft list ruleset 2>/dev/null | grep -c offload) offload rules, table rebuilt"
