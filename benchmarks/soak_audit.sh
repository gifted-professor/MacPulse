#!/usr/bin/env bash
set -euo pipefail

# MacPulse Longitudinal Memory, Footprint, CPU & Leak Soak Auditor
# Strictly read-only inspection (zero deletions).

DURATION_SEC="${1:-300}"
INTERVAL_SEC="${2:-15}"
TAG="${3:-v2}"
OUT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STAMP="$(date +%Y%m%d_%H%M%S)"
CSV_FILE="$OUT_DIR/soak_${TAG}_${STAMP}.csv"

PID="$(pgrep -x MacPulse | head -n 1 || true)"
if [[ -z "$PID" ]]; then
    echo "ERROR: MacPulse is not running." >&2
    exit 1
fi

echo "elapsed_s,pid,pcpu,rss_kb,cpu_time,footprint_mb,peak_footprint_mb,malloc_nodes,leaks_count" > "$CSV_FILE"
echo "==> Starting ${DURATION_SEC}s soak audit for MacPulse PID=$PID (tag=$TAG, interval=${INTERVAL_SEC}s)"
echo "==> Logging CSV to: $CSV_FILE"

START_EPOCH="$(date +%s)"
ELAPSED=0

while true; do
    if ! kill -0 "$PID" 2>/dev/null; then
        echo "ERROR: MacPulse PID=$PID exited during soak test!" >&2
        exit 2
    fi

    PS_LINE="$(ps -p "$PID" -o pcpu=,rss=,time= | awk '{print $1","$2","$3}')"
    FP_OUT="$(footprint -p "$PID" 2>/dev/null | head -n 6 || true)"
    FP_MB="$(echo "$FP_OUT" | sed -n 's/.*Footprint: \([0-9.]*\) \([KMGB]*\).*/\1 \2/p' | awk '{if($2=="KB") printf "%.2f", $1/1024; else if($2=="GB") printf "%.2f", $1*1024; else printf "%.2f", $1}')"
    [[ -z "$FP_MB" ]] && FP_MB="0"

    LEAK_OUT="$(leaks "$PID" 2>/dev/null || true)"
    PEAK_MB="$(echo "$LEAK_OUT" | sed -n 's/Physical footprint (peak):[[:space:]]*\([0-9.]*\)\([KMG]\).*/\1 \2/p' | awk '{if($2=="K") printf "%.2f", $1/1024; else if($2=="G") printf "%.2f", $1*1024; else printf "%.2f", $1}')"
    [[ -z "$PEAK_MB" ]] && PEAK_MB="$FP_MB"
    NODES="$(echo "$LEAK_OUT" | sed -n 's/.*: \([0-9]*\) nodes malloced.*/\1/p' | head -n 1)"
    [[ -z "$NODES" ]] && NODES="0"
    LEAKS="$(echo "$LEAK_OUT" | sed -n 's/.*: \([0-9]*\) leaks for.*/\1/p' | head -n 1)"
    [[ -z "$LEAKS" ]] && LEAKS="0"

    ROW="${ELAPSED},${PID},${PS_LINE},${FP_MB},${PEAK_MB},${NODES},${LEAKS}"
    echo "$ROW" | tee -a "$CSV_FILE"

    NOW_EPOCH="$(date +%s)"
    ELAPSED=$((NOW_EPOCH - START_EPOCH))
    if [[ "$ELAPSED" -ge "$DURATION_SEC" ]]; then
        break
    fi
    REMAIN=$((DURATION_SEC - ELAPSED))
    SLEEP_FOR="$INTERVAL_SEC"
    if [[ "$REMAIN" -lt "$SLEEP_FOR" ]]; then
        SLEEP_FOR="$REMAIN"
    fi
    sleep "$SLEEP_FOR"
    NOW_EPOCH="$(date +%s)"
    ELAPSED=$((NOW_EPOCH - START_EPOCH))
done

echo "==> Soak audit complete: $CSV_FILE"
