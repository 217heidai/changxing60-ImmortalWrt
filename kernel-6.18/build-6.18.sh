#!/bin/bash
# Build mainline 6.18 via mu300 upstream (docker, see workflow).
set -euo pipefail
REV=$(tr -d '[:space:]' < mu300-rev.txt)
git clone https://github.com/dikeckaan/mu300-linux.git mu300
git -C mu300 checkout "$REV"
docker build -t mu300-mainline-build mu300/upstream/
docker volume create mu300-mainline
docker run --rm -v mu300-mainline:/src -v "$PWD/mu300/upstream":/work mu300-mainline-build bash /work/build.sh
docker run --rm -v mu300-mainline:/src -v "$PWD/mu300/upstream":/work mu300-mainline-build bash /work/build-modules.sh
