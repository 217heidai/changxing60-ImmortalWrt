#!/bin/sh
# Refresh ShellCrash's subscription/nodes from the panel's bottom "刷新节点" button.
#
# ShellCrash's own menu path is used instead of re-implementing the download: main menu 6
# (管理配置文件) -> 7 (更新配置文件) -> 1 (确认).  It downloads the subscription, regenerates the
# config and restarts the core, which is exactly "刷新节点".  The menu reads stdin, so the keys can
# be piped in; a timeout keeps a wedged download from leaving the button stuck forever.
export PATH="${PATH:+$PATH:}/opt/changxing60/busybox-bin"

exec 9>/tmp/sc-menu.lock  # shared: refresh and update both drive the ShellCrash menu
flock -n 9 || { echo "changxing60-sc-refresh: already running" >&2; exit 1; }
touch /tmp/sc-refreshing
trap 'rm -f /tmp/sc-refreshing' EXIT
trap 'exit 143' INT TERM

{
	printf '6\n7\n1\n0\n0\n' | timeout 300 sh /etc/ShellCrash/menu.sh 9>&-
} >/tmp/sc-refresh.log 2>&1
rc=$?
if [ "$rc" -ne 0 ]; then
	echo "changxing60-sc-refresh: menu refresh failed (rc=$rc)" >>/tmp/sc-refresh.log
	exit "$rc"
fi
# No shellcrash restart here: the menu update above already
# regenerated the config and restarted the core; restarting again
# dropped every connection a second time for nothing.
