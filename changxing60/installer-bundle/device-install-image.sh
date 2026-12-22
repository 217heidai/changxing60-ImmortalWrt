#!/bin/sh
# changxing60 installs only in its own e5root partition; the image-layout
# updater has no target here. e5-update.py uploads this file for every
# layout but only runs it when no part/sd root marker exists.
echo 'image-layout update not supported on changxing60 (part layout only)' >&2
exit 1
