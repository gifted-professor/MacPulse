#!/bin/bash
# Local regression suite. Does not install an app, launch quota sync or run any
# change to user files. Real transfers use isolated volumes, HOME and Trash fixtures.
# The tested build goes to a directory of its own, never to build/v2.
#
# MP_KEEP_TEST_OUT=1  keep the artifacts (a failed run always keeps them)
# MP_STRICT_PERF=1    enforce the release latency limits. A busy Mac exceeds them
#                     without any code change, so by default ten times each is allowed
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
mkdir -p build
OUT="$(mktemp -d "$PWD/build/check.XXXXXXXX")"
interrupted=0
cleanup_check_out() {
    local rc=$?
    if [[ ( "$rc" -eq 0 || "$interrupted" -eq 1 ) && -z "${MP_KEEP_TEST_OUT:-}" ]]; then
        rm -rf "$OUT"
    fi
}
trap cleanup_check_out EXIT
trap 'interrupted=1; exit 130' INT
trap 'interrupted=1; exit 143' TERM
echo "Test artifacts: $OUT"
export PYTHONDONTWRITEBYTECODE=1
MACPULSE_SIGN_ID=- MACPULSE_BUILD_DIR="$OUT/app" bash v2/scripts/build_v2.sh
APP="$OUT/app/MacPulse.app"
APP_VERSION="$(<VERSION)"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")" = "$APP_VERSION"
cmp VERSION "$APP/Contents/Resources/VERSION"
test "$(stat -f%Lp "$APP/Contents/Resources/VERSION")" = 644
export MP_TEST_HELPERS="$APP/Contents/Helpers"
export MP_TEST_OUT="${MP_TEST_OUT:-$OUT}"
for helper in mp_indexer mp_locks mp_apfs_ledger mp_app_graph mp_transfer mp_preview; do
    test -x "$MP_TEST_HELPERS/$helper"
    codesign --verify --strict "$MP_TEST_HELPERS/$helper"
done
LIB="$APP/Contents/Frameworks/libmp_shm.dylib"
codesign --verify --strict "$LIB"
otool -D "$LIB" | grep -Fx '@rpath/libmp_shm.dylib'
otool -L "$APP/Contents/MacOS/MacPulse" | grep -F '@rpath/libmp_shm.dylib'
count=0
while IFS= read -r -d '' binary; do
    if file -b "$binary" | grep -q 'Mach-O'; then
        codesign --verify --strict "$binary"
        deps="$(otool -L "$binary")"
        if grep -Eiq 'Swift|SwiftUI|Combine' <<<"$deps"; then exit 1; fi
        if [[ "$binary" == "$APP/Contents/Helpers/mp_preview" ]]; then
            grep -q '/System/Library/Frameworks/Metal.framework/' <<<"$deps"
        elif grep -iq Metal <<<"$deps"; then exit 1; fi
        count=$((count+1))
    fi
done < <(find "$APP/Contents" -type f -print0)
test "$count" = 8
if /usr/libexec/PlistBuddy -c 'Print :CFBundleURLTypes' "$APP/Contents/Info.plist" >/dev/null 2>&1; then exit 1; fi
echo "PASS otool -L 8/8 Mach-O, Metal only in mp_preview, strict signatures, no URL handlers"
echo "==> mp_indexer --root-smoke"
"$MP_TEST_HELPERS/mp_indexer" --root-smoke | tee "$OUT/root-smoke.json"
python3 -B - "$OUT/root-smoke.json" <<'PYTHON'
import json
import sys
from pathlib import Path
doc = json.loads(Path(sys.argv[1]).read_text())
assert doc["root_smoke_max_depth"] == 3
assert all(doc[field] == 0 for field in
           ("double_slash_paths", "data_firmlink_alias_leaks", "mount_audit_errors", "errors"))
assert all(doc[fs+"_opened"] is False for fs in ("smbfs", "autofs", "fskit", "simulator"))
assert all(doc["canonical_"+name+"_found"] is True for name in ("users", "apps", "library"))
PYTHON
# Both runtimes are required. A pair of aliases for one interpreter is not a pass.
PYTHON="$(command -v python3.14 || command -v python3)"
TEST_PYTHONS=("$PYTHON" /usr/bin/python3)
require_python() {
    local python="$1" expected="$2"
    if [[ ! -x "$python" || "$("$python" -B -c 'import sys; print("%d.%d" % sys.version_info[:2])')" != "$expected" ]]; then
        echo "Required Python $expected unavailable at $python" >&2
        exit 1
    fi
}
require_python "$PYTHON" 3.14
require_python /usr/bin/python3 3.9
for suite in test_user_memory test_local_context test_session_context test_advice_reviewer test_llm_adapters eval_v5_abc; do
    if [[ ! -s "tests/$suite.py" ]]; then echo "Missing tests/$suite.py" >&2; exit 1; fi
done

# Exercise all direct entry points and every module without -B or inherited bytecode
# guards. Any file written into the bundle would break its signature. A new process
# per module shows whether it sets the guard itself before importing another one.
# runpy runs the module from source, as the interpreter does for a script. A plain
# import would cache that first module before any of its code could object.
mkdir -p "$OUT/bytecode-home"
scanner_dir="$APP/Contents/Resources/scanner"
for python in "${TEST_PYTHONS[@]}"; do
    unguarded=(env -u PYTHONDONTWRITEBYTECODE -u PYTHONPYCACHEPREFIX HOME="$OUT/bytecode-home" "$python")
    for entry in smart_disk_scan safe_executor app_uninstaller cockpit; do
        "${unguarded[@]}" "$scanner_dir/$entry.py" --help >/dev/null
    done
    "${unguarded[@]}" "$scanner_dir/index_query.py"
    "${unguarded[@]}" "$scanner_dir/macpulse_mcp.py" </dev/null
    test ! -e "$scanner_dir/__pycache__"
    for bundled in "$scanner_dir"/*.py; do
        "${unguarded[@]}" -c '
import runpy, sys
path, folder = sys.argv[1:]
sys.path.insert(0, folder)
runpy.run_path(path, run_name="bytecode_check")
if not sys.dont_write_bytecode:
    sys.exit(f"{path}: sys.dont_write_bytecode is not set")
' "$bundled" "$scanner_dir"
        if [[ -e "$scanner_dir/__pycache__" ]]; then
            echo "FAIL L-02 $python $(basename "$bundled") wrote bytecode into the bundle" >&2
            exit 1
        fi
    done
    echo "PASS L-02 $python direct entry points and all scanner modules"
done
codesign --verify --deep --strict "$APP"

# Finish both runtimes and the independent evaluation even if a unit test fails.
python_failed=0
for python in "${TEST_PYTHONS[@]}"; do
    echo "==> $python -m unittest discover -v -s tests"
    "$python" -V
    "$python" -B -m unittest discover -v -s tests || python_failed=1
    # The nine-scenario evaluation is outside unittest's default test*.py pattern.
    echo "==> $python tests/eval_v5_abc.py"
    "$python" -B tests/eval_v5_abc.py || python_failed=1
done
if (( python_failed )); then echo "FAIL Python regression" >&2; exit 1; fi
bash -n service/macpulse-service.sh
bash -n v2/scripts/build_v2.sh
bash -n scripts/check.sh
bash -n scripts/build.sh
bash -n scripts/build_icon.sh
PYTHONPYCACHEPREFIX="$OUT/pycache" "$PYTHON" -B -m py_compile scripts/macpulse-fleet.py
plutil -lint service/com.giftedprofessor.macpulse.plist

CC=(clang -O3 -Wall -Wextra -Werror -Iv2/core -Iv2/ui "-DMP_APP_VERSION=\"$APP_VERSION\"")
UI=(v2/ui/MPJSONTask.m v2/ui/MPScanSnapshot.m)
SYSTEM=(-framework IOKit -framework CoreFoundation)
HUB=(v2/core/mp_core.c "${SYSTEM[@]}" v2/ui/MPTelemetryServer.m v2/ui/MPTailscaleMonitor.m tests/test_telemetry_server.m)
MONITORS=(-framework CFNetwork v2/ui/MPQuotaMonitor.m v2/ui/MPVpsMonitor.m tests/test_monitor_paths.m)
for version in v20.9.0 v20.10.0 v21.0.0; do
    mkdir -p "$OUT/nvm/versions/node/$version/bin"
    if [[ "$version" != v21.0.0 ]]; then
        ln -s /usr/bin/true "$OUT/nvm/versions/node/$version/bin/node"
    fi
done

# Programs with wall-clock gates are compiled from these copies. Timings are always
# printed. Each limit must be found exactly once, so a changed gate cannot pass
# unnoticed as a strict one.
PERF="$OUT/perf"
mkdir -p "$PERF"
cp tests/test_preflight.c benchmarks/bench_v2.c "$PERF/"
if [[ "${MP_STRICT_PERF:-0}" == 1 ]]; then
    echo "==> Latency limits: release (MP_STRICT_PERF=1)"
else
    echo "==> Latency limits: 10x release (MP_STRICT_PERF=1 enforces the release limits)"
    "$PYTHON" -B - "$PERF" <<'PYTHON'
import sys
from pathlib import Path
RELAXED = {
    "test_preflight.c": [("REQUIRE(each < 2.0);", "REQUIRE(each < 20.0);"),
                         ("REQUIRE(best < 5.0);", "REQUIRE(best < 50.0);"),
                         ("0 / 2 / 1, under 5 ms", "0 / 2 / 1, under 50 ms (relaxed)")],
    "bench_v2.c": [("#define FULL_GATE_US 20.0", "#define FULL_GATE_US 200.0"),
                   ("avg < 20 us", "avg < 200 us (relaxed)"),
                   ("s_full.avg >= 800.0", "s_full.avg >= 80.0"),
                   ("speedup >= 800x vs v1", "speedup >= 80x vs v1 (relaxed)")],
}
for name, gates in RELAXED.items():
    path = Path(sys.argv[1], name)
    text = path.read_text()
    for strict, relaxed in gates:
        if text.count(strict) != 1:
            sys.exit(f"{name}: latency gate not found exactly once: {strict}")
        text = text.replace(strict, relaxed)
    path.write_text(text)
PYTHON
fi

# Quitting an application goes through the same protection rules as the process drawer.
SCANNER=("${UI[@]}" v2/ui/{MPScanOutline,MPReviewPane,MPDiskScanWindowController,MPGracefulQuit,MPProcInspector}.m
         v2/core/mp_core.c "${SYSTEM[@]}")
KIT=(-framework CFNetwork -framework AppKit -framework QuartzCore -framework IOKit -framework CoreGraphics -framework Security -framework UserNotifications)
run_shm() {
    local dir="$OUT/$1"
    shift
    mkdir -p "$dir/shm-home" "$dir/handoff-home"
    "${CC[@]}" "$@" -std=c11 v2/core/mp_shm.c tests/test_shm.c -o "$dir/shm"
    HOME="$dir/shm-home" "$dir/shm"
    "${CC[@]}" "$@" -Wno-unused-parameter -fobjc-arc v2/core/mp_core.c v2/core/mp_hardware.c v2/core/mp_shm.c v2/ui/MP*.m \
        tests/test_handoff.m "${KIT[@]}" -o "$dir/handoff"
    HOME="$dir/handoff-home" CFFIXED_USER_HOME="$dir/handoff-home" "$dir/handoff"
    "${CC[@]}" "$@" -Wno-unused-parameter -fobjc-arc v2/core/mp_core.c v2/core/mp_hardware.c v2/core/mp_shm.c v2/ui/MP*.m \
        tests/test_observability.m "${KIT[@]}" -o "$dir/observability"
    HOME="$dir/handoff-home" CFFIXED_USER_HOME="$dir/handoff-home" "$dir/observability"
}

run_cockpit() {
    local dir="$OUT/$1"
    shift
    mkdir -p "$dir/widget-home" "$dir/scan-home/.cache/macpulse" "$dir/input/a/b/c/deep" "$dir/input/Test.app/Contents"
    chmod 700 "$dir/scan-home/.cache/macpulse"
    printf 'clip' > "$dir/input/a/b/c/deep/film.mov"
    HOME="$dir/scan-home" "$MP_TEST_HELPERS/mp_indexer" --root "$dir/input" --db "$dir/scan-home/.cache/macpulse/disk_index.sqlite" >/dev/null
    HOME="$dir/scan-home" "$MP_TEST_HELPERS/mp_app_graph" scan --local-only --db "$dir/scan-home/.cache/macpulse/app_graph.sqlite" >/dev/null
    "${CC[@]}" "$@" -Wno-unused-parameter -fobjc-arc v2/core/mp_core.c v2/ui/{MPSettings,MPWidgetController,MPDashboardView,MPGauges}.m \
        tests/test_widget.m "${KIT[@]}" -o "$dir/widget"
    HOME="$dir/widget-home" CFFIXED_USER_HOME="$dir/widget-home" "$dir/widget"
    "${CC[@]}" "$@" -Wno-unused-parameter -fobjc-arc "${SCANNER[@]}" tests/test_cockpit.m \
        -framework AppKit -framework QuartzCore -o "$dir/cockpit"
    HOME="$dir/scan-home" CFFIXED_USER_HOME="$dir/scan-home" "$dir/cockpit" "$dir"
    # Asks only its own child processes to exit.
    "${CC[@]}" "$@" -Wno-unused-parameter -fobjc-arc "${SCANNER[@]}" tests/test_disk_scan_window.m \
        -framework AppKit -framework QuartzCore -o "$dir/disk_scan_window"
    HOME="$dir/scan-home" CFFIXED_USER_HOME="$dir/scan-home" "$dir/disk_scan_window" "$dir"
}

run_quota() {
    local dir="$OUT/$1"
    shift
    mkdir -p "$dir/quota-home"
    "${CC[@]}" "$@" -fobjc-arc tests/test_quota_m4.m -framework Foundation -framework Security -framework CFNetwork -o "$dir/quota"
    HOME="$dir/quota-home" CFFIXED_USER_HOME="$dir/quota-home" "$dir/quota" "$dir/quota-home"
}

run_tasks() {
    local dir="$OUT/$1"
    shift
    mkdir -p "$dir/tasks-home"
    "${CC[@]}" "$@" -fobjc-arc "${UI[@]}" tests/test_tasks.m -framework Foundation -o "$dir/tasks"
    HOME="$dir/tasks-home" CFFIXED_USER_HOME="$dir/tasks-home" NVM_DIR="$OUT/nvm" "$dir/tasks" "$dir/identity"
}

run_window() {
    local dir="$OUT/$1"
    shift
    mkdir -p "$dir/window-home" "$dir/test-volume"
    printf 'fixture' > "$dir/test-volume/示例.bin"
    "${CC[@]}" "$@" -fobjc-arc -Wno-unused-parameter "${SCANNER[@]}" \
        tests/test_window.m -framework AppKit -framework QuartzCore -o "$dir/window"
    HOME="$dir/window-home" CFFIXED_USER_HOME="$dir/window-home" "$dir/window" "$dir"
}

run_native_tests() {
    local dir="$OUT/$1"
    shift
    mkdir -p "$dir"
    local cc=("${CC[@]}" "$@")
    run_shm "${dir##*/}" "$@"
    run_cockpit "${dir##*/}" "$@"
    "${cc[@]}" -std=c11 v2/core/mp_core.c tests/test_core.c "${SYSTEM[@]}" -o "$dir/core"
    "$dir/core"
    "${cc[@]}" -std=c11 v2/core/mp_core.c "$PERF/test_preflight.c" "${SYSTEM[@]}" -o "$dir/preflight"
    "$dir/preflight" "$APP/Contents/MacOS/MacPulse"
    "${cc[@]}" -std=c11 tests/test_core_m4.c "${SYSTEM[@]}" -o "$dir/core_m4"
    "$dir/core_m4"
    "${cc[@]}" -std=c11 tests/test_hardware.c "${SYSTEM[@]}" -o "$dir/hardware"
    "$dir/hardware"
    run_quota "${dir##*/}" "$@"
    run_tasks "${dir##*/}" "$@"
    run_window "${dir##*/}" "$@"
    "${cc[@]}" -fobjc-arc tests/test_app_graph_btm.m v2/native/mp_locks.c -framework Foundation \
        -framework Security -framework CoreServices -lsqlite3 -o "$dir/test_app_graph_btm"
    "$dir/test_app_graph_btm" "$dir"
    "${cc[@]}" -std=c11 tests/test_transfer_guards.c -lsqlite3 -framework CoreFoundation -o "$dir/transfer_guards"
    "$dir/transfer_guards"
    "${cc[@]}" -fobjc-arc v2/ui/MPVpsMonitor.m tests/test_vps_monitor.m -framework Foundation -o "$dir/vps_monitor"
    "$dir/vps_monitor" "$dir/vps_cache.json"
    "${cc[@]}" -fobjc-arc "${HUB[@]}" -framework Foundation -o "$dir/telemetry_server"
    "$dir/telemetry_server"
    "${cc[@]}" -fobjc-arc tests/test_child_reaper.m -framework Foundation -o "$dir/child_reaper"
    "$dir/child_reaper"
    "${cc[@]}" -fobjc-arc -DMP_MONITOR_PATH_TEST=1 "${MONITORS[@]}" -framework Foundation -framework Security -o "$dir/monitor_paths"
    "$dir/monitor_paths" "$dir"
    "${cc[@]}" -fobjc-arc v2/ui/MPSettings.m tests/test_settings.m -framework Foundation -o "$dir/settings"
    "$dir/settings"
    "${cc[@]}" -fobjc-arc tests/test_compute_sharing.m -framework AppKit -o "$dir/compute_sharing"
    mkdir -p "$dir/compute-home"
    HOME="$dir/compute-home" CFFIXED_USER_HOME="$dir/compute-home" "$dir/compute_sharing"
    mkdir -p "$dir/proc-inspector"
    "${cc[@]}" -fobjc-arc v2/core/mp_core.c v2/ui/MPProcInspector.m v2/ui/MPNetVolumes.m tests/test_proc_inspector.m \
        -framework Foundation -framework IOKit -o "$dir/proc_inspector"
    # NSHomeDirectory() ignores HOME.
    CFFIXED_USER_HOME="$dir/proc-inspector" "$dir/proc_inspector" "$dir/proc-inspector"
    "${cc[@]}" -fobjc-arc v2/core/mp_core.c v2/ui/MPAlertManager.m tests/test_alert_manager.m \
        -framework Foundation -framework UserNotifications -framework IOKit -o "$dir/alert_manager"
    HOME="$dir" CFFIXED_USER_HOME="$dir" "$dir/alert_manager"
    mkdir -p "$dir/codex-accounts"
    "${cc[@]}" -fobjc-arc -Wno-unused-parameter v2/core/mp_core.c \
        v2/ui/{MPSettings,MPDashboardView,MPGauges,MPCodexAccountManager}.m \
        tests/test_codex_accounts.m "${KIT[@]}" -o "$dir/codex_accounts"
    HOME="$dir/codex-accounts" CFFIXED_USER_HOME="$dir/codex-accounts" "$dir/codex_accounts" "$dir/codex-accounts"
}

INDEX=(v2/native/mp_{bulk,indexer,events}.c)
INDEX_LIBS=(-lsqlite3 -framework CoreServices -framework CoreFoundation)
run_index_tests() {
    local dir="$OUT/$1"
    shift
    local cc=("${CC[@]}" -std=c11 -Iv2/native "$@")
    mkdir -p "$dir/bulk" "$dir/wal"
    "${cc[@]}" tests/test_bulk.c -o "$dir/test_bulk"
    "$dir/test_bulk" "$dir/bulk"
    "${cc[@]}" tests/test_m1_native.c -framework CoreFoundation -o "$dir/test_m1_native"
    "$dir/test_m1_native"
    "${cc[@]}" -DMP_INDEXER_NO_MAIN tests/test_index_wal.c "${INDEX[@]}" "${INDEX_LIBS[@]}" -o "$dir/test_index_wal"
    "$dir/test_index_wal" "$dir/wal"
}

echo "==> C / Objective-C"
run_native_tests native
run_index_tests native
echo "==> E3 thread-local malloc_logger (uninstrumented release build)"
"${CC[@]}" -std=c11 tests/test_zero_alloc.c v2/core/mp_core.c "${SYSTEM[@]}" -o "$OUT/zero_alloc"
"$OUT/zero_alloc"
echo "==> ASan / UBSan (-fsanitize=address,undefined -fno-sanitize-recover=all)"
export ASAN_OPTIONS=halt_on_error=1 UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1
SAN=(-O1 -g -fno-omit-frame-pointer)
run_native_tests sanitized "${SAN[@]}" -fsanitize=address,undefined -fno-sanitize-recover=all
run_index_tests sanitized "${SAN[@]}" -fsanitize=address,undefined -fno-sanitize-recover=all
M1_SAN=("${CC[@]}" -std=c11 "${SAN[@]}" -fsanitize=address,undefined -fno-sanitize-recover=all)
"${M1_SAN[@]}" "${INDEX[@]}" "${INDEX_LIBS[@]}" -o "$OUT/sanitized/mp_indexer"
"${M1_SAN[@]}" v2/native/mp_apfs_ledger.c -framework CoreFoundation -o "$OUT/sanitized/mp_apfs_ledger"
"${M1_SAN[@]}" v2/native/mp_locks{,_cli}.c -o "$OUT/sanitized/mp_locks"
"${M1_SAN[@]}" v2/native/mp_transfer.c v2/native/mp_locks.c -lsqlite3 -framework CoreFoundation -o "$OUT/sanitized/mp_transfer"
"${CC[@]}" "${SAN[@]}" -fsanitize=address,undefined -fno-sanitize-recover=all -fobjc-arc \
    v2/native/mp_app_graph.m v2/native/mp_locks.c -framework Foundation -framework Security \
    -framework CoreServices -lsqlite3 -o "$OUT/sanitized/mp_app_graph"
"${CC[@]}" "${SAN[@]}" -fsanitize=address,undefined -fno-sanitize-recover=all -fobjc-arc \
    v2/native/mp_preview.m -framework Foundation -framework ImageIO -framework CoreGraphics \
    -framework CoreImage -framework Metal -lz -o "$OUT/sanitized/mp_preview"
for suite in test_indexer test_index_query test_m1_native test_transfer_native test_app_graph test_preview; do
    echo "==> ASan / UBSan $suite"
    MP_TEST_HELPERS="$OUT/sanitized" "$PYTHON" -B "tests/$suite.py"
done
# Keep instrumented code outside the release bundle. Exercise the same
# helper resolution and Python subprocess boundaries as a signed install.
SAN_CONTENTS="$OUT/sanitized/Contents"
mkdir -p "$SAN_CONTENTS/Helpers" "$SAN_CONTENTS/Resources/scanner"
cp "$OUT/sanitized"/mp_{app_graph,transfer,indexer,locks,apfs_ledger} "$SAN_CONTENTS/Helpers/"
cp "$APP/Contents/Resources/VERSION" "$SAN_CONTENTS/Resources/"
cp "$APP"/Contents/Resources/scanner/*.py "$SAN_CONTENTS/Resources/scanner/"
for suite in test_app_uninstaller test_offload_m2; do
    echo "==> ASan / UBSan $suite"
    MP_TEST_HELPERS="$SAN_CONTENTS/Helpers" "$PYTHON" -B "tests/$suite.py"
done
echo "PASS ASan / UBSan"
echo "==> TSan (-fsanitize=thread, halt_on_error=1)"
"${CC[@]}" "${SAN[@]}" -fsanitize=thread -fobjc-arc "${HUB[@]}" -framework Foundation -o "$OUT/hub_tsan"
TSAN_OPTIONS=halt_on_error=1:exitcode=66 "$OUT/hub_tsan"
echo "PASS TSan MPTelemetryServer"
TSAN_OPTIONS=halt_on_error=1:exitcode=66 run_quota tsan-quota "${SAN[@]}" -fsanitize=thread
echo "PASS TSan MPQuotaMonitor"
mkdir -p "$OUT/tsan-codex"
"${CC[@]}" "${SAN[@]}" -fsanitize=thread -fobjc-arc -Wno-unused-parameter v2/core/mp_core.c \
    v2/ui/{MPSettings,MPDashboardView,MPGauges,MPCodexAccountManager}.m \
    tests/test_codex_accounts.m "${KIT[@]}" -o "$OUT/codex_tsan"
HOME="$OUT/tsan-codex" CFFIXED_USER_HOME="$OUT/tsan-codex" TSAN_OPTIONS=halt_on_error=1:exitcode=66 "$OUT/codex_tsan" "$OUT/tsan-codex"
echo "PASS TSan MPCodexAccountManager"
TSAN_OPTIONS=halt_on_error=1:exitcode=66 run_tasks tsan-tasks "${SAN[@]}" -fsanitize=thread
echo "PASS TSan MPJSONTask and MPScanSnapshot"
TSAN_OPTIONS=halt_on_error=1:exitcode=66 run_shm tsan-shm "${SAN[@]}" -fsanitize=thread
echo "PASS TSan SHM, application writer handoff and process sampler"
mkdir -p "$OUT/tsan-wal"
"${CC[@]}" "${SAN[@]}" -fsanitize=thread -std=c11 -Iv2/native -DMP_INDEXER_NO_MAIN \
    tests/test_index_wal.c "${INDEX[@]}" "${INDEX_LIBS[@]}" -o "$OUT/wal_tsan"
TSAN_OPTIONS=halt_on_error=1:exitcode=66 "$OUT/wal_tsan" "$OUT/tsan-wal"
echo "PASS TSan SQLite WAL 1 writer / 4 readers"
mkdir -p "$OUT/tsan-graph"
"${CC[@]}" "${SAN[@]}" -fsanitize=thread -fobjc-arc v2/native/mp_app_graph.m v2/native/mp_locks.c \
    -framework Foundation -framework Security -framework CoreServices -lsqlite3 -o "$OUT/tsan-graph/mp_app_graph"
TSAN_OPTIONS=halt_on_error=1:exitcode=66 MP_TEST_HELPERS="$OUT/tsan-graph" "$PYTHON" -B tests/test_app_graph.py
echo "PASS TSan mp_app_graph parallel login item discovery"
echo "==> SIGTERM"
"${CC[@]}" -fobjc-arc -Wno-unused-parameter v2/core/mp_core.c v2/core/mp_hardware.c v2/core/mp_shm.c -Dmain=MPApplicationMain v2/ui/*.m tests/test_sigterm.m \
    -framework AppKit -framework QuartzCore -framework IOKit -framework Security -framework CoreGraphics -framework CFNetwork -framework UserNotifications -o "$OUT/signal_check"
python3 tests/check_sigterm.py "$OUT/signal_check"

echo "==> Release benchmark with assertions disabled"
"${CC[@]}" -std=c11 -DNDEBUG v2/core/mp_core.c benchmarks/bench_core_delta.c "${SYSTEM[@]}" -o "$OUT/bench_delta"
"$OUT/bench_delta"

echo "==> Core benchmark"
# -Ibenchmarks resolves the relative include of the copied source.
"${CC[@]}" -std=c11 -Ibenchmarks v2/core/mp_core.c "$PERF/bench_v2.c" "${SYSTEM[@]}" -o "$OUT/bench"
if ! "$OUT/bench" > "$OUT/telemetry.log"; then
    grep -E 'FAIL|RESULT|Full Tick' "$OUT/telemetry.log" || true
    exit 1
fi
grep -E 'RESULT|Full Tick|zero heap delta' "$OUT/telemetry.log"

"${CC[@]}" -fobjc-arc -Wno-unused-parameter -fsyntax-only v2/ui/*.m
test -s "$APP/Contents/Resources/AppIcon.icns"
for module in scanner/*.py; do
    cmp "$module" "$APP/Contents/Resources/$module"
done
for bundled in "$APP"/Contents/Resources/scanner/*.py; do
    test -f "scanner/$(basename "$bundled")"
    # Commands are executable, library modules are not.
    if grep -q '^if __name__ == "__main__"' "$bundled"; then mode=755; else mode=644; fi
    test "$(stat -f%Lp "$bundled")" = "$mode"
done
mkdir -p "$OUT/home" "$OUT/test-volume"
printf 'fixture' > "$OUT/test-volume/示例.bin"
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
coverage = data["coverage"]
assert data["ai"]["mode"] == "rules_only"
assert coverage["completed"] == coverage["attempted"] == 1
assert not any(coverage[k] for k in ("errors", "discovery_errors", "truncated", "not_started"))
# Without Full Disk Access for this terminal every scan is reported as partial.
assert coverage["partial"] is (data["volume"]["fda_granted"] is False)
assert coverage["source"] == "disk_index" and coverage["scan_gen"] == 1
assert len(data["items"]) == 1 and data["items"][0]["file_count"] == 1
assert "示例.bin" in (p / "scan.md").read_text()
print("PASS bundled CLI, disk_index, JSON stream, local-only mode and Markdown report")
PY
codesign --verify --deep --strict "$APP"
echo "PASS final codesign --verify --deep --strict $APP"
