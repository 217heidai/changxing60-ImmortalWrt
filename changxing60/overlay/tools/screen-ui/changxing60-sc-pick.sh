#!/bin/sh
# Pick the fastest node of the selector group (cxpick does the API work) and hand the resulting
# latency to the panel.  No throughput test here: the button is "switch to a faster node", and what
# the user wants to see afterwards is the new node's delay.
export PATH="${PATH:+$PATH:}/opt/changxing60/busybox-bin"

# One panel test at a time, shared with sc-test/sc-pick: both write
# /tmp/sc-delay and /tmp/sc-testing, so concurrent runs clobbered
# each other's result and cleared the testing flag early. Take the
# lock before touching any of those files; a busy lock means the
# other run owns the panel state, so leave it alone and fail.
exec 9>/tmp/sc-pick-test.lock
flock -n 9 || { echo "changxing60-sc-pick: another panel test is running" >&2; exit 1; }
command -v timeout >/dev/null 2>&1 && TO="timeout 30" || TO=

touch /tmp/sc-testing
trap 'rm -f /tmp/sc-testing' EXIT
trap 'exit 143' INT TERM
# /tmp/sc-pick too: a stale result from an earlier run must not dress a
# failed cxpick up as success.
rm -f /tmp/sc-delay /tmp/sc-speed /tmp/sc-picked /tmp/sc-pick

if ! $TO /usr/bin/cxpick >/tmp/cxpick.log 2>&1; then
	echo fail > /tmp/sc-delay
	exit 1
fi
if [ -s /tmp/sc-pick ]; then
	cp /tmp/sc-pick /tmp/sc-delay
else
	echo fail > /tmp/sc-delay
	exit 1
fi

# Refresh the panel's "current node" line now instead of waiting for its 10 s poll.
${TO:+timeout 5} /usr/bin/cxnow >/dev/null 2>&1 || echo "changxing60-sc-pick: cxnow refresh failed" >&2
