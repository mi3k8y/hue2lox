#!/bin/bash
# Builds the LoxBerry plugin ZIP: ./build.sh [version]
set -e
cd "$(dirname "$0")"
V=${1:-$(sed -n 's/^VERSION=//p' plugin.cfg)}
OUT="hue2lox_v${V}.zip"
rm -f "$OUT"
zip -qr -X "$OUT" plugin.cfg postinstall.sh preupgrade.sh postupgrade.sh bin cron icons templates uninstall webfrontend
echo "$OUT"
