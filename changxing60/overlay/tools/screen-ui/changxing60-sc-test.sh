#!/bin/sh
# One-tap latency test from the panel's "测速" button.
#
# Downloads the usual 204 probe *through the local mixed-port proxy*, so the number reflects the
# currently selected node rather than the bare carrier.  Timing comes from /proc/uptime (10 ms
# resolution) because this busybox date does not implement %N.
export PATH="${PATH:+$PATH:}/opt/changxing60/busybox-bin"

PORT=7890
# One panel test at a time, shared with sc-test/sc-pick: both write
# /tmp/sc-delay and /tmp/sc-testing, so concurrent runs clobbered
# each other's result and cleared the testing flag early. Take the
# lock before touching any of those files; a busy lock means the
# other run owns the panel state, so leave it alone and fail.
exec 9>/tmp/sc-pick-test.lock
flock -n 9 || { echo "changxing60-sc-test: another panel test is running" >&2; exit 1; }
command -v timeout >/dev/null 2>&1 && TO="timeout 30" || TO=

touch /tmp/sc-testing
trap 'rm -f /tmp/sc-testing' EXIT
trap 'exit 143' INT TERM
rm -f /tmp/sc-delay
start=$(cut -d' ' -f1 /proc/uptime)
if http_proxy="http://127.0.0.1:$PORT" https_proxy="http://127.0.0.1:$PORT" \
	$TO wget -q -O /dev/null -T 8 "http://www.gstatic.com/generate_204" 2>/dev/null; then
	end=$(cut -d' ' -f1 /proc/uptime)
	ms=$(awk -v a="$start" -v b="$end" 'BEGIN { printf "%d", (b - a) * 1000 }')
	echo "$ms" > /tmp/sc-delay
else
	echo fail > /tmp/sc-delay
fi