#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [[ "${1:-}" != "--legacy-v1" ]]; then
    cat >&2 <<'EOF'
错误：scripts/build.sh 是已归档的 MacPulse v1 SwiftUI 构建脚本，默认禁止执行以免清空 build/ 或将 /Applications/MacPulse.app 降级回 v1.0.0。
请改用 v4 构建与安装入口：
  仅构建：        bash v2/scripts/build_v2.sh
  构建并安装启动：bash service/macpulse-service.sh build-install
如确需编译历史 v1 基线，请显式传入 --legacy-v1（仅输出到 build/legacy-v1/，不触碰 /Applications/MacPulse.app）。
EOF
    exit 2
fi

APP_NAME="MacPulse"
BUNDLE_ID="com.giftedprofessor.macpulse"
BUILD_DIR="$ROOT_DIR/build/legacy-v1"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RES_DIR="$CONTENTS_DIR/Resources"

echo "==> Cleaning legacy v1 build dir ($BUILD_DIR)..."
rm -rf "$BUILD_DIR"
mkdir -p "$MACOS_DIR" "$RES_DIR"

echo "==> Generating app icon..."
bash "$ROOT_DIR/scripts/build_icon.sh" "$BUILD_DIR" "$RES_DIR/AppIcon.icns"

echo "==> Compiling legacy v1 Swift sources (arm64 release)..."
swiftc \
    -O \
    -parse-as-library \
    -target arm64-apple-macos13.0 \
    -framework AppKit \
    -framework SwiftUI \
    -framework Combine \
    -framework IOKit \
    -framework QuartzCore \
    "$ROOT_DIR"/Sources/*.swift \
    -o "$MACOS_DIR/$APP_NAME"

echo "==> Writing Info.plist..."
cat > "$CONTENTS_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

echo "==> Ad-hoc code signing..."
codesign --force --sign - "$APP_BUNDLE"
echo "==> Built legacy v1: $APP_BUNDLE (not installed)"
