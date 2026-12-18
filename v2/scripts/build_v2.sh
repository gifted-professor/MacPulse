#!/bin/bash
# MacPulse: pure C11 core + Objective-C AppKit UI. The version comes from VERSION.
# SAFETY: Deletions are strictly scoped to Helpers, Frameworks and
#         Resources/scanner inside <build dir>/MacPulse.app/Contents, and to the
#         swap directories /Applications/.MacPulse.app.{new,old}.$$ of --install.
#
# Usage:  v2/scripts/build_v2.sh [--install] [--allow-adhoc] [--allow-dr-change]
#   --allow-adhoc      replace a certificate-signed install with an ad-hoc build
#   --allow-dr-change  accept any change of the designated requirement
# Environment:
#   MACPULSE_BUILD_DIR  output directory, absolute or relative to the repository
#                       (default build/v2, e.g. build/release or a temporary one)
#   MACPULSE_SIGN_ID    signing identity, "-" for ad-hoc
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
cd "$ROOT"

INSTALL=0
ALLOW_ADHOC=0
ALLOW_DR_CHANGE=0
for arg in "$@"; do
    case "$arg" in
        --install) INSTALL=1 ;;
        --allow-adhoc) ALLOW_ADHOC=1 ;;
        --allow-dr-change) ALLOW_DR_CHANGE=1 ;;
        -h|--help) echo "Usage: $0 [--install] [--allow-adhoc] [--allow-dr-change]"; exit 0 ;;
        *) echo "未知参数: $arg" >&2; exit 2 ;;
    esac
done

DEST="/Applications/MacPulse.app"
APP_VERSION="$(tr -d '[:space:]' < VERSION)"
BUILD_NUMBER=13
if [[ ! "$APP_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "VERSION 须为 x.y.z 格式，当前为: $APP_VERSION" >&2
    exit 2
fi

BUILD_DIR="${MACPULSE_BUILD_DIR:-build/v2}"
BUILD_DIR="${BUILD_DIR%/}"
# The build empties directories inside $BUILD_DIR/MacPulse.app, so that path must
# never lead to the installed application.
check_build_dir() {
    local real=""
    case "/$BUILD_DIR/" in
        //|*/../*) echo "MACPULSE_BUILD_DIR 无效: ${MACPULSE_BUILD_DIR:-}" >&2; return 2 ;;
    esac
    if [[ -d "$BUILD_DIR" ]]; then real="$(cd "$BUILD_DIR" && pwd -P)"; fi
    if [[ "$BUILD_DIR/" == "${DEST%/*}"/* || "$real/" == "${DEST%/*}"/* || "$BUILD_DIR" -ef "${DEST%/*}" ||
          -L "$BUILD_DIR/MacPulse.app" ]]; then
        echo "拒绝在已安装应用所在位置构建: $BUILD_DIR" >&2
        return 2
    fi
}
check_build_dir

SIGN_ID=""
SIGN_SOURCE=""
resolve_sign_id() {
    if [[ -n "${MACPULSE_SIGN_ID:-}" ]]; then
        SIGN_ID="$MACPULSE_SIGN_ID"
        SIGN_SOURCE="env MACPULSE_SIGN_ID"
        return 0
    fi
    local identities="" picked=""
    identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    picked="$(awk '
        /^[[:space:]]*[0-9]+\)[[:space:]]+/ && !/CSSMERR_/ {
            sha = $2
            if (length(sha) != 40 || sha !~ /^[0-9A-Fa-f]+$/) next
            line = $0
            if (index(line, "\"") == 0) next
            sub(/^[^"]*"/, "", line)
            sub(/"[^"]*$/, "", line)
            if (index(line, "MacPulse Local Dev") > 0 && local_dev == "") {
                local_dev = sha
                local_name = line
            } else if (index(line, "Apple Development:") > 0 && apple_dev == "") {
                apple_dev = sha
                apple_name = line
            }
        }
        END {
            if (local_dev != "") print local_dev "\t" local_name
            else if (apple_dev != "") print apple_dev "\t" apple_name
        }
    ' <<< "$identities")"
    if [[ -n "$picked" ]]; then
        SIGN_ID="${picked%%	*}"
        SIGN_SOURCE="${picked#*	}"
    else
        SIGN_ID="-"
        SIGN_SOURCE="ad-hoc"
        echo "警告: 未在钥匙串找到有效的 'MacPulse Local Dev' 或 'Apple Development:' 代码签名证书，将回退为 ad-hoc (-) 签名；覆盖安装后可能导致 macOS 完全磁盘访问权限 (TCC) 失效。"
    fi
}

# codesign marks a requirement it derived itself, as for ad-hoc code, with "#".
designated_requirement() {
    local out
    out="$(codesign -d -r - "$1" 2>/dev/null)" || return 1
    out="$(sed -n 's/^#\{0,1\}[[:space:]]*designated => //p' <<< "$out")"
    [[ -n "$out" ]] || return 1
    printf '%s\n' "$out"
}

# macOS ties Full Disk Access to the designated requirement (DR) of the installed
# app. Without an argument this stops a doomed ad-hoc install before compiling.
# With the staged app it compares both requirements, which also catches a switch
# to another certificate.
check_dr_downgrade() {
    local stage="${1:-}" old="" new=""
    [[ "$INSTALL" -eq 1 ]] || return 0
    [[ -e "$DEST" || -L "$DEST" ]] || return 0
    if [[ -n "$stage" ]]; then
        if ! new="$(designated_requirement "$stage")"; then
            echo "错误: 无法读取待安装应用的 Designated Requirement，已中止安装。" >&2
            return 1
        fi
    elif [[ "$SIGN_ID" == "-" ]]; then
        new="cdhash (ad-hoc)"
    else
        return 0
    fi
    old="$(designated_requirement "$DEST")" || old=""
    if [[ "$old" == "$new" ]]; then
        echo "PASS Designated Requirement 与已安装版本一致"
        return 0
    fi
    # An ad-hoc requirement names one exact build. There is no continuity to lose.
    if [[ "$old" == cdhash* ]]; then
        echo "提示: 已安装版本为 ad-hoc 签名，更新后需在系统设置中重新授予完全磁盘访问权限。"
        return 0
    fi
    if [[ "$ALLOW_DR_CHANGE" -eq 1 || ( "$ALLOW_ADHOC" -eq 1 && "$new" == cdhash* ) ]]; then
        echo "警告: 已按参数允许 Designated Requirement 变化，完全磁盘访问权限需要重新授予。" >&2
        return 0
    fi
    cat >&2 <<EOF
错误: 本次构建的签名身份与已安装的 $DEST 不一致，已中止安装。
  已安装: ${old:-无法读取（未签名或签名损坏）}
  本次:   $new
Designated Requirement 改变会使 macOS 完全磁盘访问权限 (TCC / Full Disk Access) 失效。
请先解锁登录钥匙串（例如: security unlock-keychain ~/Library/Keychains/login.keychain-db）并确认使用原来的代码签名证书。
确需变更时，降级为 ad-hoc 请传入 --allow-adhoc，更换证书或覆盖无法识别的签名请传入 --allow-dr-change。
EOF
    return 1
}

sign_item() {
    local target="$1"
    if [[ "$SIGN_ID" == "-" ]]; then
        codesign --force --sign - "$target"
    else
        codesign --force --timestamp=none --sign "$SIGN_ID" "$target"
    fi
}

resolve_sign_id
check_dr_downgrade

APP="$BUILD_DIR/MacPulse.app"
OBJ="$BUILD_DIR/obj"
BIN="$APP/Contents/MacOS/MacPulse"
MIN_OS="13.0"
ARCH="$(uname -m)"

mkdir -p "$OBJ" "$APP/Contents/MacOS" "$APP/Contents/Resources"

COMMON=(-O3 -flto -arch "$ARCH" -mmacosx-version-min="$MIN_OS" -Wall -Wextra -Wno-unused-parameter)
CFLAGS=(-std=c11)
OBJCFLAGS=(-fobjc-arc -Iv2/core -Iv2/ui "-DMP_APP_VERSION=\"$APP_VERSION\"")
SOURCES=(v2/core/mp_core.c v2/core/mp_hardware.c v2/core/mp_shm.c v2/ui/*.m v2/native/mp_{bulk,events,indexer,apfs_ledger,locks,locks_cli,transfer}.c v2/native/mp_{app_graph,preview}.m)
HELPERS="$APP/Contents/Helpers"
FLAGS_HASH="$( { clang --version; xcrun --show-sdk-version; printf '%s\0' "${COMMON[@]}" "${CFLAGS[@]}" "${OBJCFLAGS[@]}"; } | shasum -a 256 | awk '{print $1}')"

# Bash 3.2's -nt misses edits within the same second on APFS. Read all Clang
# dependency files in one pass, comparing nanoseconds and treating gaps as dirty.
dirty="$(python3 -I -B - "$OBJ" "$FLAGS_HASH" "${SOURCES[@]}" <<'PY'
from pathlib import Path
import shlex, sys
root, flags, *sources = sys.argv[1:]
stamp = Path(root, ".flags")
rebuild = not stamp.is_file() or stamp.read_text().strip() != flags

def stale(source):
    obj = Path(root, Path(source).stem + ".o")
    try:
        mtime = obj.stat().st_mtime_ns
        rule = obj.with_suffix(".d").read_text().replace("\\\n", " ")
        target, deps = rule.split(":", 1)
        paths = shlex.split(deps)
        return (target != str(obj) or source not in paths or
                any(Path(p).stat().st_mtime_ns >= mtime for p in paths))
    except (ValueError, OSError):
        return True

print("".join("1" if rebuild or stale(s) else "0" for s in sources))
PY
)"

echo "==> 并行增量编译 C11 / Objective-C"
OBJS=()
pids=()
# Background jobs of a script ignore Ctrl-C. Let them finish before leaving, so
# that nothing is written after the caller has removed the build directory.
trap 'wait; exit 130' INT
trap 'wait; exit 143' TERM
for i in "${!SOURCES[@]}"; do
    src="${SOURCES[i]}"
    name="${src##*/}"
    obj="$OBJ/${name%.*}.o"
    dep="$OBJ/${name%.*}.d"
    if [[ "$src" != v2/native/* && "$src" != v2/core/mp_shm.c ]]; then OBJS+=("$obj"); fi
    [[ "${dirty:i:1}" == 1 ]] || continue
    # A failed/interrupted flags change must never validate a mixed cache.
    if (( ${#pids[@]} == 0 )); then printf 'pending\n' > "$OBJ/.flags"; fi
    if [[ "$src" == *.c ]]; then flags=("${CFLAGS[@]}"); else flags=("${OBJCFLAGS[@]}"); fi
    echo "    CC $src"
    (
        clang "${COMMON[@]}" "${flags[@]}" -MMD -MF "$dep.next" -MT "$obj" -c "$src" -o "$obj.next"
        mv -f "$dep.next" "$dep"
        mv -f "$obj.next" "$obj"
    ) &
    pids+=("$!")
done
if (( ${#pids[@]} )); then
    failed=0
    for pid in "${pids[@]}"; do
        if ! wait "$pid"; then failed=1; fi
    done
    if (( failed )); then echo "编译失败，已跳过链接及安装" >&2; exit 1; fi
    printf '%s\n' "$FLAGS_HASH" > "$OBJ/.flags"
fi
echo "    已编译 ${#pids[@]} / ${#SOURCES[@]} 个源文件"

echo "==> 链接 libmp_shm.dylib 和主程序"
# Programs dropped from a later version must not be signed and shipped again.
rm -rf "$HELPERS" "$APP/Contents/Frameworks"
mkdir -p "$HELPERS" "$APP/Contents/Frameworks"
RPATH=(-Wl,-rpath,@executable_path/../Frameworks)
clang "${COMMON[@]}" -dynamiclib "$OBJ/mp_shm.o" -install_name @rpath/libmp_shm.dylib \
    -o "$APP/Contents/Frameworks/libmp_shm.dylib"
clang "${COMMON[@]}" -fobjc-arc "${OBJS[@]}" -o "$BIN" \
    -framework AppKit -framework Foundation -framework QuartzCore \
    -framework IOKit -framework CoreGraphics -framework Security -framework CFNetwork -framework UserNotifications \
    "${RPATH[@]}" -L"$APP/Contents/Frameworks" -lmp_shm -Wl,-dead_strip
strip -x "$BIN" 2>/dev/null || true

echo "==> C11 / Objective-C Helpers (D1 / D3 / D4 / D5 / D9)"
clang "${COMMON[@]}" "${RPATH[@]}" "$OBJ"/mp_{indexer,bulk,events}.o -lsqlite3 -framework CoreServices -framework CoreFoundation -o "$HELPERS/mp_indexer"
clang "${COMMON[@]}" "${RPATH[@]}" "$OBJ/mp_apfs_ledger.o" -framework CoreFoundation -o "$HELPERS/mp_apfs_ledger"
clang "${COMMON[@]}" "${RPATH[@]}" "$OBJ"/mp_locks{,_cli}.o -o "$HELPERS/mp_locks"
clang "${COMMON[@]}" "${RPATH[@]}" -fobjc-arc "$OBJ"/mp_{app_graph,locks}.o -lsqlite3 \
    -framework Foundation -framework CoreServices -framework Security -o "$HELPERS/mp_app_graph"
clang "${COMMON[@]}" "${RPATH[@]}" "$OBJ"/mp_{transfer,locks}.o -lsqlite3 -framework CoreFoundation -o "$HELPERS/mp_transfer"
clang "${COMMON[@]}" -fobjc-arc "$OBJ/mp_preview.o" -framework Foundation -framework ImageIO \
    -framework CoreGraphics -framework CoreImage -framework Metal -lz -o "$HELPERS/mp_preview"

echo "==> 资源与 Info.plist"
cp v2/resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp VERSION "$APP/Contents/Resources/VERSION"

# One manifest drives both the required-file check and the installed modes.
SCANNER_LIBS=(
    apfs_ledger.py agent_tools.py scan_tree.py scan_io.py scan_safety.py offload_checks.py
    index_query.py native_helpers.py path_privacy.py targeted_cleanup.py
    user_memory.py space_metrics.py local_context.py session_context.py advice_reviewer.py llm_adapters.py
)
SCANNER_COMMANDS=(smart_disk_scan.py safe_executor.py app_uninstaller.py cockpit.py macpulse_mcp.py)
for module in "${SCANNER_LIBS[@]}" "${SCANNER_COMMANDS[@]}"; do
    if [[ ! -s "scanner/$module" ]]; then
        echo "缺少扫描模块 scanner/$module" >&2
        exit 1
    fi
done
SCANNER_DIR="$APP/Contents/Resources/scanner"
rm -rf "$SCANNER_DIR"
mkdir -p "$SCANNER_DIR"
install -m 0644 "${SCANNER_LIBS[@]/#/scanner/}" "$SCANNER_DIR/"
install -m 0755 "${SCANNER_COMMANDS[@]/#/scanner/}" "$SCANNER_DIR/"
echo "    扫盘引擎: scanner/*.py (v$APP_VERSION)"

cat > "$APP/Contents/Info.plist" <<PLIST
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
    <string>$APP_VERSION</string>
    <key>CFBundleVersion</key>
    <string>$BUILD_NUMBER</string>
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

chmod 755 "$APP" "$APP/Contents" "$APP/Contents/MacOS" "$APP/Contents/Resources" \
    "$APP/Contents/Resources/scanner" "$APP/Contents/Frameworks" "$APP/Contents/Helpers"
chmod 755 "$BIN" "$APP"/Contents/Frameworks/*.dylib "$APP"/Contents/Helpers/*
chmod 644 "$APP/Contents/Info.plist" "$APP/Contents/PkgInfo" "$APP/Contents/Resources/AppIcon.icns" \
    "$APP/Contents/Resources/VERSION"

if [[ "$SIGN_ID" == "-" ]]; then
    echo "==> 代码签名 (Inside-Out, ad-hoc)"
else
    echo "==> 代码签名 (Inside-Out, $SIGN_SOURCE [$SIGN_ID])"
fi
for f in "$APP"/Contents/Frameworks/*.dylib "$APP"/Contents/Helpers/*; do
    [ -e "$f" ] || continue
    sign_item "$f"
done
sign_item "$APP"
codesign --verify --deep --strict "$APP"
echo "PASS codesign --verify --deep --strict $APP"

echo "==> 链接依赖 (otool -L)"
for f in "$BIN" "$APP"/Contents/Frameworks/*.dylib "$APP"/Contents/Helpers/*; do
    [ -e "$f" ] || continue
    deps="$(otool -L "$f")"
    printf '%s\n' "$deps"
    # GPU preview is a one-shot child. The widget and all other tools stay Metal-free.
    if ! grep -q '^[[:space:]]' <<< "$deps" || grep -Eiq 'swift|SwiftUI|Combine' <<< "$deps" ||
       { [[ "$f" != "$HELPERS/mp_preview" ]] && grep -iq 'Metal' <<< "$deps"; }; then
        echo "错误: 无效 Mach-O 或检测到不允许的 Swift/SwiftUI/Combine/Metal 依赖: $f" >&2
        exit 1
    fi
done
echo "PASS otool -L"

SIZE_BYTES=$(stat -f%z "$BIN")
echo "==> 二进制大小: $SIZE_BYTES 字节 ($(du -h "$BIN" | cut -f1))"
echo "==> 产物: $(cd "$APP" && pwd) (v$APP_VERSION, build $BUILD_NUMBER)"

if [ "$INSTALL" -eq 1 ]; then
    echo "==> 原子安装到 $DEST"
    STAGE="/Applications/.MacPulse.app.new.$$"
    BACKUP="/Applications/.MacPulse.app.old.$$"
    SWAPPED=0
    HAS_BACKUP=0

    cleanup_install() {
        local rc=$?
        set +e
        if [[ "$SWAPPED" -eq 0 && "$HAS_BACKUP" -eq 1 && ! -e "$DEST" && ! -L "$DEST" ]] && [[ -e "$BACKUP" || -L "$BACKUP" ]]; then
            echo "警告: 安装失败，正在回滚 $DEST ..." >&2
            mv "$BACKUP" "$DEST" 2>/dev/null || true
        fi
        rm -rf "$STAGE" 2>/dev/null || true
        exit "$rc"
    }
    trap cleanup_install EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    rm -rf "$STAGE" "$BACKUP"
    ditto "$APP" "$STAGE"
    codesign --verify --deep --strict "$STAGE"
    check_dr_downgrade "$STAGE"

    bash "$ROOT/service/macpulse-service.sh" stop

    if [ -e "$DEST" ] || [ -L "$DEST" ]; then
        mv "$DEST" "$BACKUP"
        HAS_BACKUP=1
    fi
    if ! mv "$STAGE" "$DEST"; then
        echo "错误: 原子替换 $DEST 失败" >&2
        exit 1
    fi
    if ! codesign --verify --deep --strict "$DEST"; then
        echo "错误: 安装后签名校验失败，正在回滚 $DEST" >&2
        rm -rf "$DEST"
        if [ "$HAS_BACKUP" -eq 1 ] && { [ -e "$BACKUP" ] || [ -L "$BACKUP" ]; }; then
            mv "$BACKUP" "$DEST"
            HAS_BACKUP=0
        fi
        exit 1
    fi
    SWAPPED=1
    if [ "$HAS_BACKUP" -eq 1 ]; then
        rm -rf "$BACKUP"
        HAS_BACKUP=0
    fi
    trap - EXIT INT TERM
    echo "    已安装（未自动启动）"
fi
