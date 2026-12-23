# changxing60-ImmortalWrt

ImmortalWrt for the ZTE 7552N 畅行60 (Unisoc T760 / UMS9620), built on
[dikeckaan/mu300-linux](https://github.com/dikeckaan/mu300-linux).

This repository contains **only the 7552N difference** (an overlay). It does
not fork or vendor mu300-linux: mu300-linux is fetched at build time at a
pinned revision, the overlay is applied on top, and then the normal mu300
build runs. Following mu300 upstream is a version bump, not a merge.

## What it builds

- **System:** ImmortalWrt 25.12.2 (default; OpenWrt 25.12.6 still builds with
  `MU300_FLAVOUR=openwrt`), armsr/armv8 rootfs plus the 7552N overlay.
- **Kernel:** vendor 5.4.254 (the production kernel for this device; the
  screen, audio, SMS and amplifier depend on it). Mainline 6.18 is an
  experimental line only (`mainline-7552n/`).
- **Device:** ZTE 7552N / P720S20, UMS9620. Boots beside stock Android in the
  spare A/B slot, no repartitioning, no `boot_a` write, no GPT change.
- **Install / update:** with [kanoqwq/openwrt-tools](https://github.com/kanoqwq/openwrt-tools),
  using the existing `changxing60` profile (`adapter=e5`, `profile=changxing60`,
  `kernel=e5-boot-v2`, `layout=e5root-ext4`). Management at `192.168.9.1`,
  default `root` / `root` (change the password after first login).
  Menu-6 offline update keeps settings but has **no rollback**: power loss
  while the rootfs is being replaced destroys the old root; recovery is a
  menu-3 reinstall. Keep the device plugged in during an update.

## Build locally

```
git clone https://github.com/217heidai/changxing60-ImmortalWrt.git
cd changxing60-ImmortalWrt
sh scripts/fetch-mu300.sh        # fetch mu300-linux at the pinned revision (mu300-rev.txt)
sh changxing60/apply-overlay.sh  # apply the 7552N overlay onto mu300/
cd mu300
MU300_FLAVOUR=immortalwrt openwrt/build-rootfs.sh ../out/changxing60-immortalwrt-25.12.2-rootfs.tar.gz
```

The kernel is built with `kernel/build-linux.sh` (5.4.254 + the changxing60
fragment and patches). The installer package for openwrt-tools is assembled
by the CI workflow (see below); the packager is still being decided (see
`changxing60/README.md`).

CI: `.github/workflows/build-changxing60-immortalwrt.yml` (manual trigger,
`publish` default true). It fetches mu300 at the pinned revision, applies the
overlay, builds kernel -> rootfs -> package, and publishes the installer
package as an artifact. It needs the stock dumps in the repo first
(`dumps/changxing60-stock/boot_a.img` + `misc-head.bin`, gitignored; see the
workflow header).

## Layout

```
mu300-rev.txt                  pinned mu300-linux commit (bump to follow upstream)
changxing60/                   the overlay (everything 7552N-specific)
  overlay/                     files copied into the mu300 tree at build time
  patches/                     small unified diffs (applied with git apply)
  delete-list.txt              mu300-only files removed at build time
  apply-overlay.sh             the overlay applier
  README.md                    overlay layout, replacement list, sync procedure
scripts/fetch-mu300.sh         fetch mu300-linux at the pinned revision
.github/workflows/             CI (kernel -> rootfs -> package)
docs/                          7552N docs (container architecture, screenshots)
```

## Following mu300 upstream

Edit `mu300-rev.txt` to a newer mu300-linux commit, re-run
`fetch-mu300.sh` + `apply-overlay.sh`, and build. If a patch no longer
applies, the build stops and tells you which file changed upstream; see
`changxing60/README.md` for the full procedure and the list of files that
are full replacements (those need a manual diff against the new upstream).

## Attribution

- [dikeckaan/mu300-linux](https://github.com/dikeckaan/mu300-linux) — the base:
  installer, vendor 5.4 and mainline kernels, 5G modem, Wi-Fi, battery, LEDs.
- [6Leokk/changxing60-linux](https://github.com/6Leokk/changxing60-linux) — the
  7552N port: MIPI screen, touch, audio/amplifier, UFS, SMS, six LuCI panels.
- [humanxp/changxing60-openwrt-tools](https://github.com/humanxp/changxing60-openwrt-tools) —
  the tooling overlay: build-boot-for-target, screen UI, fw4 flowtable/RPS/
  governor tuning (200 -> 300+ Mbps).
- [217heidai/e5-linux](https://github.com/217heidai/e5-linux) — the CI build
  optimisations (job split, ccache, artifact handling) the workflow is based on.
- [kanoqwq/openwrt-tools](https://github.com/kanoqwq/openwrt-tools) — the installer.

## License

Same as the upstream projects: the kernel is GPL-2.0, the scripts are MIT.
See the upstream repositories for their license files.

## Screenshots

![changxing60 UX: home, no internet, network closed, power menu, updating, update failed](docs/screenshots/changxing60-ux.png)

![UFI-TOOLS console: charge control and device monitoring](docs/screenshots/changxing60-ufi.png)

![LuCI status](docs/screenshots/luci-status.png)

