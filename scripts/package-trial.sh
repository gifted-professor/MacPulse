#!/bin/bash
# Local test distribution only. No installation, notarization or upload.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
    echo "请在 Apple 芯片 Mac 的原生终端中打包。" >&2
    exit 1
fi
mkdir -p build
stage="$(mktemp -d "$PWD/build/package.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
MACPULSE_SIGN_ID=- MACPULSE_BUILD_DIR="$stage/out" bash v2/scripts/build_v2.sh
version="$(tr -d '[:space:]' < VERSION)"
name="MacPulse-$version-arm64.zip"
ditto -c -k --keepParent --norsrc --noextattr --noacl "$stage/out/MacPulse.app" "$stage/$name"
ditto -x -k "$stage/$name" "$stage/unpacked"
app="$stage/unpacked/MacPulse.app"
contents="$app/Contents"
codesign --verify --deep --strict "$app"
for f in "$contents/MacOS/MacPulse" "$contents"/Helpers/* "$contents"/Frameworks/*.dylib; do
    test -x "$f"
    test "$(lipo -archs "$f")" = arm64
    codesign --verify --strict "$f"
done
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$contents/Info.plist")" = "$version"
cmp VERSION "$contents/Resources/VERSION"
# Reject unrelated files and sidecars even if a local build signed them.
python3 -I -B - "$stage/$name" <<'PY'
from pathlib import Path
import stat, sys, zipfile
prefix = "MacPulse.app/Contents/"
expected = {
    "Info.plist", "PkgInfo", "MacOS/MacPulse", "Frameworks/libmp_shm.dylib",
    "_CodeSignature/CodeResources", "Resources/AppIcon.icns", "Resources/VERSION",
}
expected.update("Helpers/mp_"+s for s in ("indexer", "apfs_ledger", "app_graph", "locks", "transfer", "preview"))
expected.update("Resources/"+str(p) for p in Path("scanner").glob("*.py"))
with zipfile.ZipFile(sys.argv[1]) as z:
    entries = z.infolist()
    files = [f.filename for f in entries if not f.is_dir()]
    if any(stat.S_ISLNK(f.external_attr >> 16) for f in entries):
        sys.exit("ZIP 中出现软链接")
    if len(files) != len(expected) or set(files) != {prefix+s for s in expected}:
        sys.exit("ZIP 文件清单不匹配")
    for p in Path("scanner").glob("*.py"):
        if z.read(prefix+"Resources/"+str(p)) != p.read_bytes():
            sys.exit(f"包内脚本与源文件不符 {p}")
    print(f"PASS ZIP manifest ({len(files)} files)")
PY
# Preflight exits before loading AppKit or contacting an existing instance.
"$contents/MacOS/MacPulse" --preflight --min-free-gb 0 --max-swap-ratio 1000000 >/dev/null
out="$(mktemp -d "$PWD/build/trial-$version.XXXXXXXX")"
mv "$stage/$name" "$out/"
(cd "$out" && shasum -a 256 "$name" > "$name.sha256" && shasum -a 256 -c "$name.sha256")
echo "试用包（临时签名，未经 Apple 公证） $out/$name"
