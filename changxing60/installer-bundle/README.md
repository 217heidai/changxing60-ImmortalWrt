# Vendored installer bundle

These files are the openwrt-tools installer (`flash.py` and helpers) plus
the static `e5-ufs-id` helper, copied verbatim by `changxing60/package.sh`
into the package. Do not edit them here; the installer contract
(adapter=e5, profile=changxing60) depends on their exact behaviour.

Provenance: recovered byte-identical from the hardware-verified #95
package (`changxing60-20261217-immortalwrt-25.12.2-c488e1b-r50016607361.zip`,
inner `files/SHA256SUMS` verified; `ext4-geometry.sh` from its
`files/ext4-tools.tar`). They originally came from the e5-linux repo at
the revision in `changxing60/e5-rev.txt`; that repo is gone, so the
bundle is vendored here and CI no longer fetches it.

`e5-ufs-id` sha256:
`fb01e8174843f7adfd9caf47bbd6a587fec41a82114a4d69ae9348b35e8d9726`
