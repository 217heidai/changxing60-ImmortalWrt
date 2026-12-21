# inputs/firmware — vendor firmware the CI rootfs build requires

CI stages this directory to `work/inputs/firmware`, and
`openwrt/build-rootfs.sh` hard-gates every file below (`test -s`, missing
files are listed and the build fails) before copying them into
`/lib/firmware` in the image. Without them the image boots with only
`regulatory.db` in `/lib/firmware`: no WCN/GNSS modem firmware, no Wi-Fi
board config, no Bluetooth PSKey/RF.

These are proprietary blobs from the owner's own 7552N; they are not in
`inputs/android-subset.tar.gz`. Put the files here (exact names, flat, no
subdirectories) and commit them. `.gitkeep` and this README are stripped
again when CI stages the directory. `SHA256SUMS` pins all eight files:
`build-rootfs.sh` verifies it when present (the CI staging carries it)
and keeps it out of the image; regenerate it whenever a blob changes.
`wifi_board_config_aa.ini` and `wifi_board_config_aa.xpe.ini` are
byte-identical on the 7552N (same sha256 in `SHA256SUMS`, confirmed
against the committed set); `openwrt/build-rootfs.sh` gates that
equality, so a copy from another variant fails the build. No other
files belong in this directory: the build rejects extras beside the
eight plus `SHA256SUMS` (this README and `.gitkeep` excepted).
The committed `bt_configure_pskey.ini` has `device_addr` zeroed --
`bluetooth-start` supplies the per-device BDADDR at runtime, so no
real device address belongs in this repo.

## From the device (install.sh pulls the same set)

`install.sh` pulls these from `/odm/firmware`, `/vendor/firmware` or
`/vendor/etc` on the rooted phone into `work/firmware/`; copy them from
there, or pull them the same way:

- `wcnmodem.bin`
- `gnssmodem.bin`
- `wifi_board_config.ini`
- `wifi_board_config_aa.ini`
- `wifi_board_config.xpe.ini`
- `wifi_board_config_aa.xpe.ini`
- `bt_configure_pskey.ini`
- `bt_configure_rf.ini`

Local `install.sh` builds hit the same gate: pre-seed `work/firmware/`
with all eight files or the rootfs build stops listing what is missing.
