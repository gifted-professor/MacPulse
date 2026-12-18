"""Run the real CLI on a temporary directory without calling external services."""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scanner"))
import smart_disk_scan as scan
import scan_safety


def overview(path):
    return dict(name="测试卷", path=path, total_bytes=1000000000, avail_bytes=800000000,
                used_bytes=200000000, total_human="1 GB", used_human="200 MB", used_pct=20,
                avail_human="800 MB", trash_human="0 B", other_volumes=[], local_snapshots=[])


if __name__ == "__main__":
    root = Path(sys.argv[sys.argv.index("--volume") + 1])
    assert root.name == "test-volume"
    assert sys.argv[sys.argv.index("--model") + 1] == "rules-only"
    # Exercise ordinary, unprotected review items even when the test runner
    # itself lives in the guarded production checkout.
    scan_safety.PROJECTS_DIR = str(root / "protected-projects")
    scan_safety.HARD_PROTECTED_PREFIXES = ()
    scan.CACHE_DIR = root.parent / "test-cache"
    scan.get_volume_overview = overview
    scan.collect_safety_context = lambda: dict(launchd_paths={}, symlink_targets={}, running_apps=set(), running_cmds=[])
    raise SystemExit(scan.main())
