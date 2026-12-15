#!/bin/sh
# Update ShellCrash's database files from the panel's "更新库" button.
#
# ShellCrash has no non-interactive "update database" entry point, but its menu reads stdin, so the
# exact key sequence used by hand (9 更新与支持 -> 3 更新数据库文件 -> 8 更新全部 -> 1 MetaCubeX ->
# 1 BundleMRS -> back out) can be fed to it.  The core is restarted afterwards so the new rules load.
# Progress is shown by the panel through /tmp/sc-updating.
export PATH="${PATH:+$PATH:}/opt/changxing60/busybox-bin"

# One at a time, marker always cleaned, core restarted only on success:
# two taps used to run two menus at once, a killed run left the panel
# "updating" for ever, and a failed update still restarted the core.
exec 9>/tmp/sc-menu.lock  # shared: refresh and update both drive the ShellCrash menu
flock -n 9 || { echo "changxing60-sc-update: already running" >&2; exit 1; }
touch /tmp/sc-updating
trap 'rm -f /tmp/sc-updating' EXIT
trap 'exit 143' INT TERM

{
	printf '9\n3\n8\n1\n1\n0\n0\n0\n0\n' | timeout 300 sh /etc/ShellCrash/menu.sh 9>&-
} >/tmp/sc-update.log 2>&1
rc=$?
if [ "$rc" -ne 0 ]; then
	echo "changxing60-sc-update: menu update failed (rc=$rc), core not restarted" >>/tmp/sc-update.log
	exit "$rc"
fi
if ! /etc/init.d/shellcrash restart 9>&- >>/tmp/sc-update.log 2>&1; then
	echo "changxing60-sc-update: shellcrash restart failed" >>/tmp/sc-update.log
	exit 1
fi
