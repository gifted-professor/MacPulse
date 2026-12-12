#!/usr/bin/env python3
"""Local fixture benchmark. Run with --source pointing at each checkout."""
from __future__ import annotations
import argparse
import json
import os
from pathlib import Path
from statistics import median
import sys
import tempfile
import time
import tracemalloc


def measure(fn, rounds, repeat=1):
    fn()
    samples = []
    for _ in range(rounds):
        start = time.perf_counter_ns()
        for _ in range(repeat):
            fn()
        samples.append((time.perf_counter_ns() - start) / (1000 * repeat))
    return round(median(samples), 3)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--source", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--fixture", type=Path, help="Reuse the benchmark fixture from the other checkout")
    parser.add_argument("--rounds", type=int, default=5)
    args = parser.parse_args()
    sys.path.insert(0, str(args.source.resolve() / "scanner"))
    import smart_disk_scan as scan
    import agent_tools as tools
    with tempfile.TemporaryDirectory() as temp:
        root = (args.fixture or Path(temp)).resolve()
        tree = root / "scan-fixture"
        many = tree / "Cache"
        if not many.exists():
            many.mkdir(parents=True)
            for i in range(5200):
                (many / f"file-{i:05}.bin").write_bytes(b"x" * 4096)
        assert len(os.listdir(many)) == 5200, "Use a new --fixture directory"
        ctx = dict(launchd_paths={}, symlink_targets={}, running_apps=set(), running_cmds=[])
        scan.CACHE_DIR = Path(temp) / "cache"
        # Keep both versions offline and isolate the file traversal/presentation
        # workload from OS commands, process lists and the user's scan cache.
        scan.get_volume_overview = lambda path: {
            "name": "fixture", "path": path, "total_bytes": 1_000_000_000, "avail_bytes": 900_000_000,
            "used_bytes": 100_000_000, "other_volumes": [], "local_snapshots": []}
        scan.collect_safety_context = lambda: ctx

        def run(path):
            return scan.run_scan(str(tree), "rules-only", str(path), min_mb=0)

        diag = run(tree)
        assert diag["items"][0]["file_count"] == 5200
        size = diag["items"][0]["physical_bytes"]
        assert size >= 20_000_000
        cached = "subtrees" in ctx

        def inspect():
            return scan._execute_readonly_tool("inspect_subtree", {"path": str(tree)}, ctx)[0]

        # The agent asks about an already measured directory. Do the same initial
        # scan for both versions, then time just that lookup and an end-to-end pair.
        def pair():
            scan.run_scan(str(root), "rules-only", str(root), min_mb=0)
            return inspect()

        assert pair()["children"][0]["physical_bytes"] == size
        result = {"files": 5200, "bytes": size, "rounds": args.rounds,
                  "discover_us": measure(lambda: scan.collect_root_candidates(str(tree), str(many)), args.rounds),
                  "inspect_us": measure(inspect, args.rounds, 100 if cached else 1),
                  "scan_and_inspect_us": measure(pair, args.rounds),
                  "wide_scan_us": measure(lambda: run(many), args.rounds),
                  "nested_scan_us": measure(lambda: run(tree), args.rounds)}
        tracemalloc.start()
        probe = tools.tool_inspect_subtree(str(many), min_mb=0)
        result["wide_probe_peak_bytes"] = tracemalloc.get_traced_memory()[1]
        tracemalloc.stop()
        assert len(probe["children"]) == 8
        print(json.dumps(result))


if __name__ == "__main__":
    main()
