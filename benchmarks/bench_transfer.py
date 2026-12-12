#!/usr/bin/env python3
"""Measure old vs new verification on the same disposable ditto copy. No Trash calls."""
from __future__ import annotations
import argparse
import importlib.util
import json
from pathlib import Path
from statistics import median
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scanner"))
import offload_checks
from safe_executor import _copy


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--previous", type=Path, required=True, help="Previous checkout")
    args = parser.parse_args()
    spec = importlib.util.spec_from_file_location("previous", args.previous / "scanner/safe_executor.py")
    prev = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(prev)
    with tempfile.TemporaryDirectory() as d:
        src, dst = Path(d) / "source", Path(d) / "copy"
        src.mkdir()
        for i in range(5200):
            (src / f"file-{i:05}").write_bytes(i.to_bytes(4, "big") * 1024)
        _copy(src, dst, 5200 * 4096, lambda *a: None)
        old_stats = prev._dir_logical_stats(str(src))
        before = offload_checks.manifest(src)

        def old():
            stats = prev._dir_logical_stats(str(dst))
            assert stats[:2] == old_stats[:2]
            sample = old_stats[2][:3]
            for path in sample:
                assert prev._sha256_file(path) == prev._sha256_file(dst / Path(path).name)
            return len(sample)

        def new():
            return offload_checks.verify(src, dst, before, lambda *a: None)["verified_sha256_count"]

        checks = (old(), new())
        assert checks == (3, 5200)
        times = {"old_ms": [], "new_ms": []}
        for i in range(6):
            for fn in ((old, new) if i % 2 == 0 else (new, old)):
                start = time.monotonic_ns()
                fn()
                times[fn.__name__ + "_ms"].append(round((time.monotonic_ns() - start) / 1e6, 3))
        # Change the contents only, leaving the count and byte size unaltered.
        missed = next(p for p in src.iterdir() if str(p) not in old_stats[2][:3])
        (dst / missed.name).write_bytes(b"x" * 4096)
        assert old() == 3
        try:
            new()
        except ValueError as exc:
            assert "SHA-256" in str(exc)
        else:
            raise AssertionError("Missed same-size corruption")
        print(json.dumps(dict(files=old_stats[0], old_verified=checks[0], new_verified=checks[1],
                              median_ms=[median(t) for t in times.values()], **times,
                              altered_file_detected=[False, True])))


if __name__ == "__main__":
    main()
