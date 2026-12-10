#!/bin/bash
# SidecarFix-NV installer.
# Copyright 2026 KSLengYu
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo "Please run with sudo: sudo ./install.sh"
    exit 1
fi

ARCH="$(uname -m)"
if [ "$ARCH" != "x86_64" ]; then
    echo "Error: SidecarFix-NV requires x86_64 macOS (detected: $ARCH)"
    exit 1
fi

AVX2="$(sysctl -n hw.optional.avx2_0 2>/dev/null || echo 0)"
if [ "$AVX2" != "1" ]; then
    echo "Error: AVX2 CPU support is required for real-time BGRA -> 444f conversion."
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUNDLE_MACOS="/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS"
DEST="$BUNDLE_MACOS/libnvencvt.dylib"
BACKUP="$BUNDLE_MACOS/libnvencvt_user.dylib"
PLIST_SRC="$SCRIPT_DIR/launchd/com.sidecarfix-nv.sysctl.plist"
PLIST_DST="/Library/LaunchDaemons/com.sidecarfix-nv.sysctl.plist"

if [ ! -d "$BUNDLE_MACOS" ]; then
    echo "Error: $BUNDLE_MACOS not found. Install NullMoth NVIDIA driver first."
    exit 1
fi

if [ ! -f "$BACKUP" ]; then
    if [ ! -f "$DEST" ]; then
        echo "Error: $DEST not found. Install mickys/nvenc first."
        exit 1
    fi
    if strings "$DEST" | grep -q "SidecarFix-NV"; then
        echo "Error: $DEST is already SidecarFix-NV and $BACKUP backup is missing!"
        echo "Restore original libnvencvt.dylib from mickys/nvenc before installing."
        exit 1
    fi
    cp -p "$DEST" "$BACKUP"
    chown root:wheel "$BACKUP"
    chmod 755 "$BACKUP"
    echo "Backed up original libnvencvt.dylib -> $BACKUP"
else
    echo "Existing original backup preserved at $BACKUP"
fi

BUILD_TMP="$(mktemp /tmp/sidecarfix_nv_XXXXXX.dylib)"
trap 'rm -f "$BUILD_TMP"' EXIT

clang -O3 -mavx2 -arch x86_64 -fobjc-arc -Wall -Wextra -dynamiclib \
    -framework Foundation -framework VideoToolbox -framework CoreMedia \
    -framework CoreVideo -framework CoreGraphics -framework IOSurface \
    -install_name "$DEST" \
    "$SCRIPT_DIR/src/sidecar_nvenc_shim.m" \
    -o "$BUILD_TMP"

codesign -f -s - "$BUILD_TMP" >/dev/null 2>&1

# Quick load check (constructor exits immediately for non-Sidecar processes)
python3 - "$BUILD_TMP" <<'PY'
import ctypes, sys
ctypes.CDLL(sys.argv[1])
PY

rm -f "$DEST"
install -o root -g wheel -m 755 "$BUILD_TMP" "$DEST"
codesign -f -s - "$DEST" >/dev/null 2>&1

install -o root -g wheel -m 644 "$PLIST_SRC" "$PLIST_DST"
launchctl bootout system/com.sidecarfix-nv.sysctl 2>/dev/null || true
launchctl bootstrap system "$PLIST_DST"
/usr/sbin/sysctl -w debug.nvaccel_pageoff_unlocked_wait=1

killall -9 avconferenced SidecarDisplayAgent 2>/dev/null || true

echo "SidecarFix-NV installed successfully."
echo "Original libnvencvt_user.dylib md5: $(md5 -q "$BACKUP")"
echo "Installed libnvencvt.dylib     md5: $(md5 -q "$DEST")"
