#!/bin/sh
# Software flow offload, rebuilt by hand (humanxp: 200 -> 300+ Mbps).
#
# Measured 2026-12-18 on #95: `fw4 reload` recreates flowtable ft with only
# br-lan/br-wifi and no `flow offload @ft` rule at all, even with wlan0 and
# sipa_eth0 up and flow_offloading=1, so relying on fw4 generation (the
# fw4-sipa-offload.patch device collection) does not offload anything here.
# This script therefore builds the table itself with the real ingress
# devices that exist, and inserts the offload rule into the forward chain.
# It is idempotent and cheap when already correct, so the iface hotplug
# (99-flowtable) runs it on every wan/lan ifup: a WAN redial makes
# 20-firewall reload fw4 (back to br-only, no rule), then this repairs it.
# A bare `fw4 reload` (LuCI apply, manual) fires no hotplug, so the fw4
# script include /etc/firewall.flowtable runs it after every reload too.
#
# Governor stays schedutil on purpose (8-core load hit 90.8C and the kernel
# thermal trips are not bound to cpufreq); RPS steers sipa receive to CPU7.
set -u

# Serialise the hotplug and include copies: both fire on a wan ifup, and two
# concurrent rebuilds can pile up duplicate offload rules. Blocking flock;
# the loser then sees "already offloading" and exits. No flock applet, no
# lock -- the rebuild is still correct, just racy as before.
exec 9>/tmp/flowtable-on.lock
flock 9 2>/dev/null || true

# Wait for the interfaces (up to 60 s): fw4 first runs before wlan0 exists.
i=0
while [ "$i" -lt 60 ]; do
    [ -e /sys/class/net/wlan0 ] && [ -e /sys/class/net/sipa_eth0 ] && break
    sleep 1; i=$((i + 1))
done
[ -e /sys/class/net/wlan0 ] && [ -e /sys/class/net/sipa_eth0 ] || {
    echo "flowtable-on: wlan0/sipa_eth0 missing after 60s" >&2; exit 1; }

# RPS: sipa_eth0 receive processing to CPU7 (the A76 big core).
[ -e /sys/class/net/sipa_eth0/queues/rx-0/rps_cpus ] &&
    echo 80 > /sys/class/net/sipa_eth0/queues/rx-0/rps_cpus 2>/dev/null || true

# Already correct? Real devices in the table and exactly one offload rule.
# nft prints the inserted `flow offload @ft` back as `flow add @ft`
# (measured 2026-12-18), so match both spellings; matching only "offload"
# counted 0 forever, every run rebuilt and rules piled up duplicates.
# rules != 1 (none, or duplicates) falls through to the rebuild below,
# which deletes every ft rule first, so it also dedups.
cur=$(nft list flowtable inet fw4 ft 2>/dev/null)
# Count offload rules builtin (minuteloop runs this every minute;
# each spelling counted separately so a mixed chain cannot undercount).
chain=$(nft list chain inet fw4 forward 2>/dev/null)
rules=0
for pat in 'flow add @ft' 'flow offload @ft'; do
    rest=$chain
    while case $rest in *"$pat"*) true ;; *) false ;; esac; do
        rest=${rest#*"$pat"}
        # @ft2 / @ftx is a different flowtable, not this rule: only
        # count when the next character cannot extend the name.
        case $rest in [A-Za-z0-9_]*) ;; *) rules=$((rules + 1)) ;; esac
    done
done
case $cur in *'"sipa_eth0"'*'"wlan0"'*|*'"wlan0"'*'"sipa_eth0"'*)
    [ "$rules" -eq 1 ] && { echo "flowtable-on: already offloading"; exit 0; } ;;
esac

# Devices that exist now (usb0 comes and goes with the cable; the next
# ifup rebuild picks it up).
devs=""
for d in br-lan br-wifi sipa_eth0 usb0 wlan0; do
    [ -e "/sys/class/net/$d" ] && devs="$devs \"$d\","
done
devs=${devs%,}
[ -n "$devs" ] || { echo "flowtable-on: no devices" >&2; exit 1; }

# A flowtable in use cannot be deleted, and on 5.4 a new table naming a
# device the old one still has is refused: delete the rules that use ft,
# then ft itself, each in its own transaction (same as fw4's
# drop_old_flowtable), then add the new table and rule.
nft -a list table inet fw4 2>/dev/null |
    awk '/^\tchain / { c = $2 } /flow (add|offload) @ft/ && match($0, /# handle [0-9]+/) {
        print c, substr($0, RSTART + 9, RLENGTH - 9) }' |
    while read -r c h; do nft delete rule inet fw4 "$c" handle "$h" 2>/dev/null; done
nft delete flowtable inet fw4 ft 2>/dev/null || true
nft add flowtable inet fw4 ft "{ hook ingress priority filter; devices = { $devs }; }" || {
    echo "flowtable-on: add flowtable failed (devices:$devs)" >&2; exit 1; }
nft insert rule inet fw4 forward ct state established,related flow offload @ft || {
    echo "flowtable-on: insert offload rule failed" >&2; exit 1; }

touch /tmp/flowtable-on.done
echo "flowtable-on: $(nft list ruleset 2>/dev/null | grep -cE 'flow (add|offload) @ft') offload rules, devices:$devs"
nft list flowtable inet fw4 ft 2>/dev/null
