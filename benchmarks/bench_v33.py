#!/usr/bin/env python3
"""MacPulse v3.3 — Empirical 12-Dimension A/B Benchmark Suite.

Compares a pre-v3.3 baseline (MACPULSE_V33_BASELINE) vs the working tree (`v2/`, `scanner/`)
on this live machine across all 12 optimization dimensions and outputs
`benchmarks/optimization_v33.json`.
"""
from __future__ import annotations

import concurrent.futures
import http.client
import importlib.util
import json
import os
import shutil
import statistics
import subprocess
import sys
sys.dont_write_bytecode = True
import tempfile
import time
from pathlib import Path
from typing import Any, Dict, List

ROOT = Path(__file__).resolve().parent.parent
BASELINE_DIR = Path(os.environ.get("MACPULSE_V33_BASELINE") or ROOT / "build/v33-baseline").expanduser()
OUT_JSON = ROOT / "benchmarks" / "optimization_v33.json"
VPS_SCRIPT = os.environ.get("MACPULSE_VPS_SCRIPT") or "vps-quota.sh"
TS_CLI = os.environ.get("MACPULSE_TAILSCALE_CLI") or "/Applications/Tailscale.app/Contents/MacOS/Tailscale"


def _p50_p99(vals: List[float]) -> Dict[str, float]:
    s = sorted(vals)
    return {
        "iters": len(s),
        "p50": round(statistics.median(s), 6),
        "p99": round(s[min(len(s) - 1, int(len(s) * 0.99))], 6),
        "min": round(s[0], 6),
        "avg": round(sum(s) / len(s), 6),
    }


def bench_http_and_etag() -> Dict[str, Any]:
    sys.path.insert(0, str(ROOT / "scripts"))
    import importlib
    fleet_mod = importlib.import_module("macpulse-fleet")
    client = fleet_mod.FleetClient(port=18791, timeout=2.0, use_circuit=True)
    try:
        all_data, _ = client.get_json("127.0.0.1", "/api/v1/all", use_etag=False)
        ts_ip = (all_data.get("tailscale_ip") or "").strip()

        def measure_route(host: str, route: str, use_etag: bool, n: int = 200) -> Dict[str, Any]:
            if use_etag:
                client.get_raw(host, route, use_etag=True)
            lat_ms: List[float] = []
            bytes_total = 0
            hits_304 = 0
            for _ in range(n):
                t0 = time.perf_counter()
                _, _, body, is_304 = client.get_raw(host, route, use_etag=use_etag)
                lat_ms.append((time.perf_counter() - t0) * 1000.0)
                bytes_total += len(body)
                if is_304:
                    hits_304 += 1
            st = _p50_p99(lat_ms)
            st["bytes_avg"] = round(bytes_total / n, 1)
            st["hits_304"] = hits_304
            return st

        local_vps_200 = measure_route("127.0.0.1", "/api/v1/vps", False, 200)
        local_all_200 = measure_route("127.0.0.1", "/api/v1/all", False, 200)
        local_all_304 = measure_route("127.0.0.1", "/api/v1/all", True, 200)
        res: Dict[str, Any] = {
            "local_vps_200": local_vps_200,
            "local_all_200": local_all_200,
            "local_all_304": local_all_304,
            "ts_ip": "100.64.x.x" if ts_ip else "",
        }
        if ts_ip:
            res["ts_vps_200"] = measure_route(ts_ip, "/api/v1/vps", False, 200)
            res["ts_all_200"] = measure_route(ts_ip, "/api/v1/all", False, 200)
            res["ts_all_304"] = measure_route(ts_ip, "/api/v1/all", True, 200)

        # Concurrent 10,000-req Keep-Alive + ETag throughput across 8 threads
        def worker(host: str, count: int) -> Dict[str, Any]:
            c = http.client.HTTPConnection(host, 18791, timeout=2.0)
            c.request("GET", "/api/v1/all", headers={"Connection": "keep-alive"})
            r = c.getresponse()
            r.read()
            etag = r.getheader("ETag") or ""
            lats: List[float] = []
            errs = 0
            c304 = 0
            for _ in range(count):
                t0 = time.perf_counter()
                try:
                    c.request("GET", "/api/v1/all", headers={"Connection": "keep-alive", "If-None-Match": etag})
                    resp = c.getresponse()
                    resp.read()
                    if resp.status == 304:
                        c304 += 1
                    elif resp.status != 200:
                        errs += 1
                except Exception:
                    errs += 1
                lats.append((time.perf_counter() - t0) * 1000.0)
            c.close()
            return {"lats": lats, "errs": errs, "c304": c304}

        t_start = time.perf_counter()
        all_lats: List[float] = []
        tot_errs = 0
        tot_304 = 0
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
            futs = [ex.submit(worker, "127.0.0.1", 1250) for _ in range(8)]
            for fut in futs:
                wr = fut.result()
                all_lats.extend(wr["lats"])
                tot_errs += wr["errs"]
                tot_304 += wr["c304"]
        wall_s = time.perf_counter() - t_start
        tp = _p50_p99(all_lats)
        tp["wall_s"] = round(wall_s, 3)
        tp["rps"] = round(len(all_lats) / wall_s, 1)
        tp["errs"] = tot_errs
        tp["hits_304"] = tot_304
        res["throughput_10k_8threads"] = tp
        return res
    finally:
        client.close()


def bench_vps_cold_vs_mux() -> Dict[str, Any]:
    cold_ms: List[float] = []
    for _ in range(2):
        t0 = time.perf_counter()
        subprocess.run([VPS_SCRIPT, "--json", "--timeout", "8"], capture_output=True)
        cold_ms.append((time.perf_counter() - t0) * 1000.0)

    cm_dir = f"/tmp/mp-ssh-{os.getuid()}"
    os.makedirs(cm_dir, mode=0o700, exist_ok=True)
    cm_pat = f"{cm_dir}/cm-%C"

    def run_mux_pair() -> float:
        t0 = time.perf_counter()
        def one(host: str, iface: str) -> None:
            subprocess.run([
                "/usr/bin/ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=6",
                "-o", "ControlMaster=auto", "-o", "ControlPersist=300",
                "-o", f"ControlPath={cm_pat}", host, f"vnstat -i {iface} --json",
            ], capture_output=True)
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as ex:
            list(ex.map(lambda hi: one(*hi), [("vps-us-la", "eth0"), ("vps-us-bulk", "ens17")]))
        return (time.perf_counter() - t0) * 1000.0

    # Prime ControlMaster once, then measure warm parallel mux calls
    run_mux_pair()
    warm_mux_ms = [run_mux_pair() for _ in range(3)]
    return {
        "cold_cli_ms": _p50_p99(cold_ms),
        "warm_ssh_mux_ms": _p50_p99(warm_mux_ms),
    }


def bench_tailscale_detect_and_fleet() -> Dict[str, Any]:
    cli_ms: List[float] = []
    for _ in range(5):
        t0 = time.perf_counter()
        subprocess.run([TS_CLI, "status", "--json"], capture_output=True)
        cli_ms.append((time.perf_counter() - t0) * 1000.0)

    with tempfile.TemporaryDirectory() as td:
        src = Path(td) / "ts_bench.m"
        bin_p = Path(td) / "ts_bench"
        src.write_text(r'''
#import <Foundation/Foundation.h>
#import "MPTailscaleMonitor.h"
#include <mach/mach_time.h>
#include <stdio.h>
int main(void) {
    @autoreleasepool {
        mach_timebase_info_data_t tb;
        mach_timebase_info(&tb);
        char ip[48];
        for (int i = 0; i < 20; i++) MPDetectTailscaleIPv4(ip, sizeof ip);
        uint64_t t0 = mach_absolute_time();
        for (int i = 0; i < 1000; i++) MPDetectTailscaleIPv4(ip, sizeof ip);
        uint64_t t1 = mach_absolute_time();
        double avg_us = (double)(t1 - t0) * (double)tb.numer / (double)tb.denom / 1000.0 / 1000.0;
        printf("{\"ip\":\"%s\",\"avg_us\":%.4f}\n", ip, avg_us);
    }
    return 0;
}
''')
        subprocess.run([
            "clang", "-O3", "-fobjc-arc", f"-I{ROOT / 'v2/ui'}",
            str(ROOT / "v2/ui/MPTailscaleMonitor.m"), str(src),
            "-framework", "Foundation", "-o", str(bin_p),
        ], check=True)
        c_out = json.loads(subprocess.check_output([str(bin_p)], text=True))

    # Fleet cold vs warm circuit
    sys.path.insert(0, str(ROOT / "scripts"))
    import importlib
    fleet_mod = importlib.import_module("macpulse-fleet")
    client_no_cb = fleet_mod.FleetClient(port=18791, timeout=0.5, use_circuit=False)
    ts_data, _ = client_no_cb.get_json("127.0.0.1", "/api/v1/tailscale", use_etag=False)
    peers = ts_data.get("peers") or []

    t0 = time.perf_counter()
    with concurrent.futures.ThreadPoolExecutor(max_workers=12) as ex:
        list(ex.map(lambda p: fleet_mod._probe_peer(client_no_cb, p), peers))
    cold_fleet_ms = (time.perf_counter() - t0) * 1000.0
    client_no_cb.close()

    client_cb = fleet_mod.FleetClient(port=18791, timeout=0.5, use_circuit=True)
    # Prime circuit once
    with concurrent.futures.ThreadPoolExecutor(max_workers=12) as ex:
        list(ex.map(lambda p: fleet_mod._probe_peer(client_cb, p), peers))
    warm_ms: List[float] = []
    for _ in range(5):
        t1 = time.perf_counter()
        with concurrent.futures.ThreadPoolExecutor(max_workers=12) as ex:
            list(ex.map(lambda p: fleet_mod._probe_peer(client_cb, p), peers))
        warm_ms.append((time.perf_counter() - t1) * 1000.0)
    client_cb.close()

    return {
        "tailscale_cli_ms": _p50_p99(cli_ms),
        "c_getifaddrs_us": c_out["avg_us"],
        "c_detected_ip": "100.64.x.x" if c_out["ip"] else "",
        "fleet_cold_ms": round(cold_fleet_ms, 2),
        "fleet_warm_circuit_ms": _p50_p99(warm_ms),
    }


def bench_core_ab() -> Dict[str, Any]:
    with tempfile.TemporaryDirectory() as td:
        src = Path(td) / "core_ab.c"
        src.write_text(r'''
#include "mp_core.h"
#include <mach/mach_time.h>
#include <stdio.h>
#include <string.h>
int main(void) {
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    mp_engine_t e;
    mp_engine_init(&e);
    for (int i = 0; i < 50; i++) mp_tick(&e, MP_SAMPLE_CPU_MEM);
    uint64_t t0 = mach_absolute_time();
    for (int i = 0; i < 1000; i++) mp_tick(&e, MP_SAMPLE_CPU_MEM);
    uint64_t t1 = mach_absolute_time();
    double burst_cpu_mem_us = (double)(t1 - t0) * (double)tb.numer / (double)tb.denom / 1000.0 / 1000.0;
    mp_engine_destroy(&e);

    mp_engine_t p;
    memset(&p, 0, sizeof p);
    mp_tick(&p, MP_SAMPLE_PROCS);
    t0 = mach_absolute_time();
    for (int i = 0; i < 20; i++) mp_tick(&p, MP_SAMPLE_PROCS);
    t1 = mach_absolute_time();
    double proc_us = (double)(t1 - t0) * (double)tb.numer / (double)tb.denom / 1000.0 / 20.0;
    mp_engine_destroy(&p);
    printf("{\"burst_cpu_mem_us\":%.5f,\"proc_steady_us\":%.3f}\n", burst_cpu_mem_us, proc_us);
    return 0;
}
''')
        base_bin = Path(td) / "base_core"
        new_bin = Path(td) / "new_core"
        subprocess.run([
            "clang", "-O3", "-std=c11", f"-I{BASELINE_DIR / 'core'}",
            str(BASELINE_DIR / "core/mp_core.c"), str(src), "-o", str(base_bin),
        ], check=True)
        subprocess.run([
            "clang", "-O3", "-std=c11", f"-I{ROOT / 'v2/core'}",
            str(ROOT / "v2/core/mp_core.c"), str(src), "-o", str(new_bin),
        ], check=True)

        base_burst, base_proc, new_burst, new_proc = [], [], [], []
        for order in [("base", "new"), ("new", "base"), ("base", "new")]:
            for tag in order:
                out = json.loads(subprocess.check_output([str(base_bin if tag == "base" else new_bin)], text=True))
                if tag == "base":
                    base_burst.append(out["burst_cpu_mem_us"])
                    base_proc.append(out["proc_steady_us"])
                else:
                    new_burst.append(out["burst_cpu_mem_us"])
                    new_proc.append(out["proc_steady_us"])
        return {
            "baseline_burst_cpu_mem_us": round(statistics.median(base_burst), 5),
            "v33_burst_cpu_mem_us": round(statistics.median(new_burst), 5),
            "baseline_proc_steady_us": round(statistics.median(base_proc), 2),
            "v33_proc_steady_us": round(statistics.median(new_proc), 2),
        }


def bench_ui_and_ai_quota() -> Dict[str, Any]:
    with tempfile.TemporaryDirectory() as td:
        src = Path(td) / "ui_ai_ab.m"
        bin_p = Path(td) / "ui_ai_ab"
        src.write_text(r'''
#import <AppKit/AppKit.h>
#include <mach/mach_time.h>
#include <sys/stat.h>
#include <stdio.h>

static double to_us(uint64_t ticks, mach_timebase_info_data_t tb) {
    return (double)ticks * (double)tb.numer / (double)tb.denom / 1000.0;
}

int main(void) {
    @autoreleasepool {
        mach_timebase_info_data_t tb;
        mach_timebase_info(&tb);

        /* Dim 8: UI textWidth + rounded font descriptor vs cached */
        NSString *sample = @"剩 1.19 TB";
        NSFont *base = [NSFont monospacedDigitSystemFontOfSize:12.5 weight:NSFontWeightBold];
        NSFontDescriptor *d0 = [base.fontDescriptor fontDescriptorWithDesign:NSFontDescriptorSystemDesignRounded];
        NSFont *cachedFont = [NSFont fontWithDescriptor:d0 size:12.5] ?: base;

        volatile CGFloat sink = 0;
        uint64_t t0 = mach_absolute_time();
        for (int i = 0; i < 5000; i++) {
            NSFont *b = [NSFont monospacedDigitSystemFontOfSize:12.5 weight:NSFontWeightBold];
            NSFontDescriptor *d = [b.fontDescriptor fontDescriptorWithDesign:NSFontDescriptorSystemDesignRounded];
            NSFont *f = d ? [NSFont fontWithDescriptor:d size:12.5] : b;
            sink += ceil([sample sizeWithAttributes:@{ NSFontAttributeName: f }].width);
        }
        uint64_t t1 = mach_absolute_time();

        CGFloat cachedW = ceil([sample sizeWithAttributes:@{ NSFontAttributeName: cachedFont }].width);
        uint64_t t2 = mach_absolute_time();
        for (int i = 0; i < 5000; i++) {
            sink += cachedW;
        }
        uint64_t t3 = mach_absolute_time();

        /* Dim 9: ~/.claude.json uncached JSON parse vs stat() fingerprint hit */
        NSString *claudeJson = [NSHomeDirectory() stringByAppendingPathComponent:@".claude.json"];
        struct stat st;
        double jsonUncachedUs = 0, jsonStatHitUs = 0;
        if (stat(claudeJson.fileSystemRepresentation, &st) == 0) {
            uint64_t u0 = mach_absolute_time();
            for (int i = 0; i < 50; i++) {
                @autoreleasepool {
                    NSData *d = [NSData dataWithContentsOfFile:claudeJson];
                    NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
                    sink += obj.count;
                }
            }
            uint64_t u1 = mach_absolute_time();
            jsonUncachedUs = to_us(u1 - u0, tb) / 50.0;

            dev_t dev = st.st_dev; ino_t ino = st.st_ino; off_t sz = st.st_size;
            int64_t mt = st.st_mtimespec.tv_sec; long mn = st.st_mtimespec.tv_nsec;
            uint64_t s0 = mach_absolute_time();
            for (int i = 0; i < 1000; i++) {
                struct stat cur;
                if (stat(claudeJson.fileSystemRepresentation, &cur) == 0 &&
                    cur.st_dev == dev && cur.st_ino == ino && cur.st_size == sz &&
                    cur.st_mtimespec.tv_sec == mt && cur.st_mtimespec.tv_nsec == mn) {
                    sink += 1;
                }
            }
            uint64_t s1 = mach_absolute_time();
            jsonStatHitUs = to_us(s1 - s0, tb) / 1000.0;
        }
        printf("{\"ui_uncached_us\":%.4f,\"ui_cached_us\":%.5f,\"ai_json_uncached_us\":%.3f,\"ai_stat_hit_us\":%.4f,\"sink\":%.0f}\n",
               to_us(t1 - t0, tb) / 5000.0, to_us(t3 - t2, tb) / 5000.0, jsonUncachedUs, jsonStatHitUs, sink);
    }
    return 0;
}
''')
        subprocess.run([
            "clang", "-O3", "-fobjc-arc", str(src), "-framework", "AppKit", "-o", str(bin_p),
        ], check=True)
        return json.loads(subprocess.check_output([str(bin_p)], text=True))


def bench_python_scanner_ab() -> Dict[str, Any]:
    snippet = r'''
import json, os, subprocess, sys, time
sys.dont_write_bytecode = True
mode = sys.argv[1]
scanner_dir = sys.argv[2]
fixture_dir = sys.argv[3]
db_path, indexer = sys.argv[4:6]
sys.path.insert(0, scanner_dir)
import scan_safety, scan_tree

# Dim 10: collect_safety_context (warm) + evaluate_safety x 500 paths
ctx1 = scan_safety.collect_safety_context()
t0 = time.perf_counter()
for _ in range(3):
    ctx = scan_safety.collect_safety_context()
t1 = time.perf_counter()
collect_ms = ((t1 - t0) / 3.0) * 1000.0

test_paths = [os.path.join(fixture_dir, f"f_{i:04d}.bin") for i in range(500)]
t2 = time.perf_counter()
for p in test_paths:
    scan_safety.evaluate_safety(p, ctx1)
t3 = time.perf_counter()
eval_ms = (t3 - t2) * 1000.0

# Dim 11: scan_tree.measure() and an optional v4 indexed lookup on 5,200 files
deadline = time.monotonic() + 30.0
t4 = time.perf_counter()
r_uncached = scan_tree.measure(fixture_dir, set(), deadline, probe_min=10**9)
t5 = time.perf_counter()
measure_ms = (t5 - t4) * 1000.0

warm_ms = None
if mode == "new" and os.access(indexer, os.X_OK):
    from index_query import query_tree
    if not os.path.isfile(db_path):
        subprocess.run([indexer, "--root", fixture_dir, "--db", db_path], check=True, capture_output=True)
    t6 = time.perf_counter()
    row = query_tree(fixture_dir, db_path)
    t7 = time.perf_counter()
    assert row["subtree_files"] == r_uncached["file_count"]
    assert row["subtree_bytes"] == r_uncached["physical_bytes"]
    warm_ms = (t7 - t6) * 1000.0

print(json.dumps({
    "mode": mode,
    "collect_safety_ms": round(collect_ms, 3),
    "eval_500_ms": round(eval_ms, 3),
    "measure_5200_ms": round(measure_ms, 3),
    "index_lookup_ms": round(warm_ms, 4) if warm_ms is not None else None,
}))
'''
    with tempfile.TemporaryDirectory() as td:
        fix = Path(td).resolve() / "fixture_5200"
        fix.mkdir()
        payload = b"X" * 4096
        for i in range(5200):
            (fix / f"f_{i:04d}.bin").write_bytes(payload)
        db = fix.parent / "disk_index.sqlite"
        indexer = ROOT / "build/v2/MacPulse.app/Contents/Helpers/mp_indexer"

        base_rows, new_rows = [], []
        for round_order in [("base", "new"), ("new", "base"), ("base", "new")]:
            for tag in round_order:
                sdir = str(BASELINE_DIR / "scanner") if tag == "base" else str(ROOT / "scanner")
                out = json.loads(subprocess.check_output(
                    [sys.executable, "-B", "-c", snippet, tag, sdir, str(fix), str(db), str(indexer)],
                    text=True,
                ))
                (base_rows if tag == "base" else new_rows).append(out)

        lookups = [r["index_lookup_ms"] for r in new_rows if r["index_lookup_ms"] is not None]
        return {
            "baseline_collect_safety_ms": round(statistics.median(r["collect_safety_ms"] for r in base_rows), 3),
            "v33_collect_safety_ms": round(statistics.median(r["collect_safety_ms"] for r in new_rows), 3),
            "baseline_eval_500_ms": round(statistics.median(r["eval_500_ms"] for r in base_rows), 3),
            "v33_eval_500_ms": round(statistics.median(r["eval_500_ms"] for r in new_rows), 3),
            "baseline_measure_5200_ms": round(statistics.median(r["measure_5200_ms"] for r in base_rows), 3),
            "v33_measure_5200_ms": round(statistics.median(r["measure_5200_ms"] for r in new_rows), 3),
            "v4_index_lookup_ms": round(statistics.median(lookups), 4) if lookups else None,
        }


def main() -> int:
    for source in ("core/mp_core.c", "core/mp_core.h", "scanner/scan_safety.py", "scanner/scan_tree.py"):
        if not (BASELINE_DIR / source).is_file():
            sys.exit(f"Missing {source}. Set MACPULSE_V33_BASELINE to the pre-v3.3 snapshot directory.")
    if not shutil.which(VPS_SCRIPT):
        sys.exit("Set MACPULSE_VPS_SCRIPT to an executable vps-quota.sh or add it to PATH.")
    if not shutil.which(TS_CLI):
        sys.exit("Set MACPULSE_TAILSCALE_CLI to the Tailscale executable.")
    print("Running MacPulse v3.3 12-dimension A/B benchmark suite...")
    http_res = bench_http_and_etag()
    vps_res = bench_vps_cold_vs_mux()
    ts_res = bench_tailscale_detect_and_fleet()
    core_res = bench_core_ab()
    ui_ai_res = bench_ui_and_ai_quota()
    py_res = bench_python_scanner_ab()

    report = {
        "generated_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "http_and_etag": http_res,
        "vps_ssh": vps_res,
        "tailscale_and_fleet": ts_res,
        "c_core": core_res,
        "ui_and_ai_quota": ui_ai_res,
        "python_scanner": py_res,
    }
    OUT_JSON.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(report, ensure_ascii=False, indent=2))
    print(f"Saved to {OUT_JSON}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
