#!/bin/sh
# Build the Magisk switch module zip: changxing60/android/magisk/build.sh [OUT.zip]
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=$HERE/changxing60-switch
OUT=${1:-$HERE/changxing60-switch.zip}
rm -f "$OUT"
(cd "$SRC" && zip -qr "$OUT" . -x '.*')
echo "built $OUT"
unzip -l "$OUT"
