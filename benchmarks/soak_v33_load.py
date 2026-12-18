#!/usr/bin/env python3
"""MacPulse v3.3 — Active Longitudinal Load, Memory Footprint, FD & Leak Soak Auditor."""
from __future__ import annotations

import argparse
import http.client
import json
import os
import re
import statistics
import subprocess
import sys
import time
from pathlib import Path
from typing import Dict, List, Optional, Tuple


def get_macpulse_pid() -> Optional[int]:
    p = subprocess.run(["pgrep", "-x", "MacPulse"], capture_output=True, text=True)
    if p.returncode != 0 or not p.stdout.strip():
        return None
    return int(p.stdout.strip().splitlines()[0])


def parse_mem_mb(num_str: str, unit: str) -> float:
    val = float(num_str)
    u = unit.upper()
    if u in ("K", "KB"):
        return round(val / 1024.0, 2)
    if u in ("G", "GB"):
        return round(val * 1024.0, 2)
    return round(val, 2)


def sample_process(pid: int) -> Dict[str, Any]:
    ps = subprocess.run(
        ["ps", "-p", str(pid), "-o", "pcpu=,rss=,time="],
        capture_output=True, text=True,
    )
    if ps.returncode != 0 or not ps.stdout.strip():
        raise RuntimeError(f"MacPulse PID {pid} exited")
    parts = ps.stdout.strip().split()
    pcpu = float(parts[0])
    rss_kb = int(parts[1])
    cpu_time = parts[2]

    fp = subprocess.run(["footprint", "-p", str(pid)], capture_output=True, text=True)
    fp_mb = 0.0
    m_fp = re.search(r"Footprint:\s*([0-9.]+)\s*([KMGB]+)", fp.stdout)
    if m_fp:
        fp_mb = parse_mem_mb(m_fp.group(1), m_fp.group(2))

    lk = subprocess.run(["leaks", str(pid)], capture_output=True, text=True)
    peak_mb = fp_mb
    leaks_cnt = 0
    m_pk = re.search(r"Physical footprint \(peak\):\s*([0-9.]+)\s*([KMG])", lk.stdout)
    if m_pk:
        peak_mb = parse_mem_mb(m_pk.group(1), m_pk.group(2))
    m_lk = re.search(r":\s*([0-9]+)\s*leaks for", lk.stdout)
    if m_lk:
        leaks_cnt = int(m_lk.group(1))

    ls = subprocess.run(["lsof", "-n", "-P", "-p", str(pid)], capture_output=True, text=True)
    open_fds = sum(1 for ln in ls.stdout.splitlines()[1:] if ln.strip())

    return {
        "pcpu": pcpu,
        "rss_kb": rss_kb,
        "cpu_time": cpu_time,
        "footprint_mb": fp_mb,
        "peak_footprint_mb": peak_mb,
        "leaks_count": leaks_cnt,
        "open_fds": open_fds,
    }


class KeepAliveProbe:
    def __init__(self, host: str, port: int) -> None:
        self.host = host
        self.port = port
        self.conn: Optional[http.client.HTTPConnection] = None
        self.etags: Dict[str, str] = {}

    def close(self) -> None:
        if self.conn:
            try:
                self.conn.close()
            except Exception:
                pass
            self.conn = None

    def hit(self, path: str, *, use_etag: bool) -> Tuple[int, float]:
        headers = {"Connection": "keep-alive", "Accept": "application/json"}
        if use_etag and path in self.etags:
            headers["If-None-Match"] = self.etags[path]
        t0 = time.perf_counter()
        for attempt in range(2):
            if self.conn is None:
                self.conn = http.client.HTTPConnection(self.host, self.port, timeout=2.5)
            try:
                self.conn.request("GET", path, headers=headers)
                r = self.conn.getresponse()
                r.read()
                et = r.getheader("ETag")
                if et:
                    self.etags[path] = et
                return r.status, (time.perf_counter() - t0) * 1000.0
            except Exception:
                self.close()
                if attempt == 1:
                    return 0, (time.perf_counter() - t0) * 1000.0
        return 0, 0.0


def main() -> int:
    ap = argparse.ArgumentParser(description="MacPulse v3.3 longitudinal load & leak soak auditor")
    ap.add_argument("--duration", type=int, default=3600, help="Total duration in seconds (default: 3600)")
    ap.add_argument("--interval", type=int, default=60, help="Sampling interval in seconds (default: 60)")
    ap.add_argument("--port", type=int, default=18791, help="MacPulse API port (default: 18791)")
    ap.add_argument("--tag", default="v33", help="CSV filename tag")
    args = ap.parse_args()

    pid = get_macpulse_pid()
    if not pid:
        print("ERROR: MacPulse is not running", file=sys.stderr)
        return 1

    local_probe = KeepAliveProbe("127.0.0.1", args.port)
    # Discover Tailscale IP from /health
    ts_ip = ""
    try:
        c = http.client.HTTPConnection("127.0.0.1", args.port, timeout=2.0)
        c.request("GET", "/health")
        r = c.getresponse()
        hd = json.loads(r.read().decode("utf-8"))
        ts_ip = (hd.get("tailscale_ip") or "").strip()
        c.close()
    except Exception:
        pass
    ts_probe = KeepAliveProbe(ts_ip, args.port) if ts_ip else None

    out_dir = Path(__file__).resolve().parent
    stamp = time.strftime("%Y%m%d_%H%M%S")
    csv_path = out_dir / f"soak_{args.tag}_{stamp}.csv"

    header = (
        "elapsed_s,pid,pcpu,rss_kb,cpu_time,footprint_mb,peak_footprint_mb,"
        "leaks_count,open_fds,reqs_ok,reqs_304,reqs_err,"
        "local_p50_ms,local_p99_ms,ts_p50_ms,ts_p99_ms\n"
    )
    csv_path.write_text(header, encoding="utf-8")
    print(f"==> Starting {args.duration}s soak on MacPulse PID={pid} (ts_ip={ts_ip or 'none'}), CSV={csv_path}", flush=True)

    routes = ["/api/v1/all", "/api/v1/telemetry", "/api/v1/vps", "/api/v1/ai-quota", "/api/v1/tailscale", "/metrics"]
    t_start = time.monotonic()
    step = 0
    try:
        while True:
            win_end = min(t_start + args.duration, time.monotonic() + args.interval)
            reqs_ok = reqs_304 = reqs_err = 0
            local_lats: List[float] = []
            ts_lats: List[float] = []

            while time.monotonic() < win_end:
                route = routes[step % len(routes)]
                use_et = (step % 3) != 0
                st, ms = local_probe.hit(route, use_etag=use_et)
                local_lats.append(ms)
                if st == 200:
                    reqs_ok += 1
                elif st == 304:
                    reqs_304 += 1
                else:
                    reqs_err += 1

                if ts_probe and (step % 2) == 0:
                    st2, ms2 = ts_probe.hit(route, use_etag=use_et)
                    ts_lats.append(ms2)
                    if st2 == 200:
                        reqs_ok += 1
                    elif st2 == 304:
                        reqs_304 += 1
                    else:
                        reqs_err += 1

                step += 1
                time.sleep(0.015)

            cur_pid = get_macpulse_pid()
            if cur_pid != pid:
                print(f"ERROR: MacPulse PID changed or exited (was {pid}, now {cur_pid})", file=sys.stderr)
                return 2
            proc_stats = sample_process(pid)
            elapsed_s = int(time.monotonic() - t_start)

            def pcts(vals: List[float]) -> Tuple[float, float]:
                if not vals:
                    return 0.0, 0.0
                s = sorted(vals)
                return round(statistics.median(s), 3), round(s[min(len(s) - 1, int(len(s) * 0.99))], 3)

            lp50, lp99 = pcts(local_lats)
            tp50, tp99 = pcts(ts_lats)
            row = (
                f"{elapsed_s},{pid},{proc_stats['pcpu']},{proc_stats['rss_kb']},"
                f"{proc_stats['cpu_time']},{proc_stats['footprint_mb']},{proc_stats['peak_footprint_mb']},"
                f"{proc_stats['leaks_count']},{proc_stats['open_fds']},"
                f"{reqs_ok},{reqs_304},{reqs_err},{lp50},{lp99},{tp50},{tp99}\n"
            )
            with csv_path.open("a", encoding="utf-8") as f:
                f.write(row)
                f.flush()
            print(row.strip(), flush=True)

            if elapsed_s >= args.duration:
                break
    finally:
        local_probe.close()
        if ts_probe:
            ts_probe.close()

    print(f"==> Soak complete: {csv_path}", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
