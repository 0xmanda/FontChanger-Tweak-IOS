#!/usr/bin/env bash
# Builds FontChanger for every package scheme (release, no debug):
#   rootful  -> *_iphoneos-arm.deb
#   rootless -> *_iphoneos-arm64.deb
#   roothide -> *_iphoneos-arm64e.deb
set -e
cd "$(dirname "$0")"
for scheme in "" rootless roothide; do
    echo "==> scheme: ${scheme:-rootful}"
    make clean package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME="$scheme"
done
echo
ls -1 packages/*.deb
