#!/bin/bash
# MacPulse v3.1 build script — pure C11 core + Objective-C AppKit UI.
# SAFETY: this script never deletes anything — no deletion commands of any kind.
#         Outputs are created with mkdir -p and overwritten in place.
#
# Usage:  v2/scripts/build_v2.sh [--install]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
cd "$ROOT"

INSTALL=0
for arg in "$@"; do
    case "$arg" in
        --install) INSTALL=1 ;;
        -h|--help) echo "Usage: $0 [--install]"; exit 0 ;;
        *) echo "未知参数: $arg" >&2; exit 2 ;;
    esac
done

APP="build/v2/MacPulse.app"
OBJ="build/v2/obj"
BIN="$APP/Contents/MacOS/MacPulse"
MIN_OS="13.0"
ARCH="$(uname -m)"

mkdir -p "$OBJ" "$APP/Contents/MacOS" "$APP/Contents/Resources"

COMMON=(-O3 -flto -arch "$ARCH" -mmacosx-version-min="$MIN_OS" -Wall -Wextra -Wno-unused-parameter)

echo "==> 编译 C11 核心 (mp_core.c)"
clang "${COMMON[@]}" -std=c11 -c v2/core/mp_core.c -o "$OBJ/mp_core.o"

echo "==> 编译 Objective-C UI (v2/ui/*.m)"
OBJS=("$OBJ/mp_core.o")
for src in v2/ui/*.m; do
    name="$(basename "${src%.m}")"
    clang "${COMMON[@]}" -fobjc-arc -Iv2/core -Iv2/ui -c "$src" -o "$OBJ/$name.o"
    OBJS+=("$OBJ/$name.o")
done

echo "==> 链接"
clang "${COMMON[@]}" -fobjc-arc "${OBJS[@]}" -o "$BIN" \
    -framework AppKit -framework Foundation -framework QuartzCore \
    -framework IOKit -framework CoreGraphics \
    -Wl,-dead_strip
strip -x "$BIN" 2>/dev/null || true

echo "==> 资源与 Info.plist"
ICON_SRC=""
for cand in archive/MacPulse-v1.app/Contents/Resources/AppIcon.icns \
            build/MacPulse.app/Contents/Resources/AppIcon.icns; do
    if [ -f "$cand" ]; then ICON_SRC="$cand"; break; fi
done
if [ -n "$ICON_SRC" ]; then
    cp -f "$ICON_SRC" "$APP/Contents/Resources/AppIcon.icns"
    echo "    图标: $ICON_SRC"
else
    echo "    从源码生成应用图标"
    bash scripts/build_icon.sh "$OBJ" "$APP/Contents/Resources/AppIcon.icns"
fi

if [ -d "scanner" ]; then
    for module in smart_disk_scan apfs_ledger agent_tools safe_executor scan_tree scan_io offload_checks; do
        if [ ! -s "scanner/$module.py" ]; then
            echo "缺少扫描模块 scanner/$module.py" >&2
            exit 1
        fi
    done
    mkdir -p "$APP/Contents/Resources/scanner"
    cp -f scanner/*.py "$APP/Contents/Resources/scanner/"
    chmod +x "$APP/Contents/Resources/scanner/"*.py
    echo "    扫盘引擎: scanner/*.py (v3.1)"
else
    echo "缺少 scanner 目录" >&2
    exit 1
fi

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>MacPulse</string>
    <key>CFBundleExecutable</key>
    <string>MacPulse</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.giftedprofessor.macpulse</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>MacPulse</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>3.1.0</string>
    <key>CFBundleVersion</key>
    <string>6</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST
printf 'APPL????' > "$APP/Contents/PkgInfo"

echo "==> Ad-hoc 签名"
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
echo "    签名校验通过"

echo "==> 链接依赖 (otool -L)"
otool -L "$BIN"
if otool -L "$BIN" | grep -Eiq 'swift|SwiftUI|Combine|Metal'; then
    echo "错误: 检测到 Swift/SwiftUI/Combine/Metal 依赖" >&2
    exit 1
fi

SIZE_BYTES=$(stat -f%z "$BIN")
echo "==> 二进制大小: $SIZE_BYTES 字节 ($(du -h "$BIN" | cut -f1))"
echo "==> 产物: $ROOT/$APP"

if [ "$INSTALL" -eq 1 ]; then
    echo "==> 安装到 /Applications/MacPulse.app"
    pkill -x MacPulse || true
    sleep 0.3
    ditto "$APP" /Applications/MacPulse.app
    codesign --force --sign - /Applications/MacPulse.app
    echo "    已安装（未自动启动）"
fi
