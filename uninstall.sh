#!/bin/bash
# SidecarFix-NV uninstaller.
# Copyright 2026 KSLengYu
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo "Please run with sudo: sudo ./uninstall.sh"
    exit 1
fi

BUNDLE_MACOS="/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS"
DEST="$BUNDLE_MACOS/libnvencvt.dylib"
BACKUP="$BUNDLE_MACOS/libnvencvt_user.dylib"
PLIST_DST="/Library/LaunchDaemons/com.sidecarfix-nv.sysctl.plist"

if [ ! -f "$BACKUP" ]; then
    echo "Error: $BACKUP not found. Refusing to remove $DEST without backup."
    exit 1
fi

launchctl bootout system/com.sidecarfix-nv.sysctl 2>/dev/null || true
rm -f "$PLIST_DST"
/usr/sbin/sysctl -w debug.nvaccel_pageoff_unlocked_wait=0 >/dev/null 2>&1 || true

rm -f "$DEST"
cp -p "$BACKUP" "$DEST"
chown root:wheel "$DEST"
chmod 755 "$DEST"
codesign -f -s - "$DEST" >/dev/null 2>&1

killall -9 avconferenced SidecarDisplayAgent 2>/dev/null || true
echo "SidecarFix-NV uninstalled and original libnvencvt.dylib restored."
