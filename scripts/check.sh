#!/bin/bash
# Local regression suite. Does not install an app, launch quota sync or run any
# change to user files. All transfer actions use temporary data and mock Trash.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
mkdir -p build
OUT="$(mktemp -d "$PWD/build/check.XXXXXXXX")"
echo "Test artifacts: $OUT"
export PYTHONDONTWRITEBYTECODE=1
python3 -m unittest discover -s tests
if [[ -x /opt/homebrew/bin/python3 && ! /opt/homebrew/bin/python3 -ef "$(command -v python3)" ]]; then
    /opt/homebrew/bin/python3 -m unittest discover -s tests
fi

CC=(clang -O3 -Wall -Wextra -Werror -Iv2/core -Iv2/ui)
"${CC[@]}" -std=c11 v2/core/mp_core.c tests/test_core.c -o "$OUT/core"
"$OUT/core"
"${CC[@]}" -std=c11 v2/core/mp_core.c benchmarks/bench_v2.c -o "$OUT/bench"
if ! "$OUT/bench" > "$OUT/telemetry.log"; then
    grep -E 'FAIL|RESULT' "$OUT/telemetry.log" || true
    exit 1
fi
grep -E 'RESULT|Full Tick|zero heap delta' "$OUT/telemetry.log"

UI=(v2/ui/MPJSONTask.m v2/ui/MPScanSnapshot.m)
"${CC[@]}" -fobjc-arc "${UI[@]}" tests/test_tasks.m -framework Foundation -o "$OUT/tasks"
"$OUT/tasks" "$OUT/identity"
"${CC[@]}" -fobjc-arc -Wno-unused-parameter "${UI[@]}" v2/ui/MPDiskScanWindowController.m \
    tests/test_window.m -framework AppKit -framework QuartzCore -o "$OUT/window"
mkdir -p "$OUT/test-volume"
printf 'fixture' > "$OUT/test-volume/示例.bin"
"$OUT/window" "$OUT"
"${CC[@]}" -fobjc-arc -Wno-unused-parameter -fsyntax-only v2/ui/*.m
bash v2/scripts/build_v2.sh
APP=build/v2/MacPulse.app
test -s "$APP/Contents/Resources/AppIcon.icns"
for module in scanner/*.py; do
    cmp "$module" "$APP/Contents/Resources/$module"
done
mkdir -p "$OUT/home"
HOME="$OUT/home" python3 -B "$APP/Contents/Resources/scanner/smart_disk_scan.py" scan \
    --model rules-only --volume "$OUT/test-volume" --min-mb 0 --stream-progress \
    --md-out "$OUT/scan.md" > "$OUT/stream.jsonl"
python3 - "$OUT" <<'PY'
import json
from pathlib import Path
import sys
p = Path(sys.argv[1])
events = [json.loads(x) for x in (p / "stream.jsonl").read_bytes().splitlines()]
assert events[-1]["event"] == "result" and any(e["event"] == "preliminary" for e in events)
data = events[-1]["data"]
assert data["ai"]["mode"] == "rules_only" and not data["coverage"]["partial"]
assert len(data["items"]) == 1 and data["items"][0]["file_count"] == 1
assert "示例.bin" in (p / "scan.md").read_text()
print("PASS bundled CLI, JSON stream, local-only mode and Markdown report")
PY
codesign --verify --strict "$APP"
