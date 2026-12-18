"""Phase 3 targeted views and their executor. Every path is a disposable fixture."""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

from contextlib import ExitStack, closing
import gzip
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import sqlite3
import stat
import subprocess
import tempfile
import time
from types import MappingProxyType, SimpleNamespace
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scanner"))
import agent_tools
import cockpit
import index_query
import safe_executor as executor
import scan_safety
import smart_disk_scan as scan
import targeted_cleanup as targeted

HELPERS = os.environ.get("MP_TEST_HELPERS")
HOUR, DAY = 3600, 86400
EMPTY = dict(launchd_paths={}, launchd_index=(), symlink_targets={}, symlink_index=(), running_cmds=[],
             running_names=[], running_cmd_blob="", running_apps=set(), active_installer_roots=frozenset(), issues=[])
SAFE = dict(hard_protected=False, hard_reason="", active_procs=[], symlink_refs=[], launchd_refs=[])


def identity(path):
    return scan_safety.file_identity(os.lstat(path))


def dead_pid():
    proc = subprocess.Popen(["/usr/bin/true"])
    proc.wait()
    return proc.pid


class Fixture(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="targeted-", dir=ROOT / "build")
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name).resolve()
        self.tmp = self.home / "private"
        self.apps = self.home / "Applications"
        self.cache = self.home / ".cache/macpulse"
        for folder in (self.tmp, self.apps, self.cache, self.home / "Movies", self.home / "Downloads",
                       self.home / "Desktop", self.home / ".Trash"):
            folder.mkdir(parents=True, mode=0o700)
        self.policy = dict(scan_safety.get_safety_policy(), render_temp_dirs=(), invalid=False,
                           render_artifact_globs=scan_safety._RENDER_ARTIFACT_GLOBS)
        self.ctx = {k: v.copy() if hasattr(v, "copy") else v for k, v in EMPTY.items()}
        self.rows = [(1, "/sbin/launchd", "/sbin/launchd")]
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        for module, name, value in (
                (targeted, "HOME", self.home), (targeted, "TMP_ROOT", self.tmp), (targeted, "APPS_DIR", self.apps),
                (targeted, "APP_GRAPH", self.cache / "app_graph.sqlite"), (cockpit, "CACHE", self.cache),
                (executor, "HOME", self.home), (executor, "CACHE_DIR", self.cache),
                (executor, "OFFLOAD_LEDGER", self.cache / "offload_ledger.json"),
                (scan_safety, "PINS_PATH", self.home / ".config/macpulse/pinned_decisions.json"),
                (targeted, "code_roots", lambda: []),
                (cockpit, "chrome_local_state", lambda: {"background": None, "profiles": {}})):
            self.patch(module, name, value)
        self.patch(targeted, "get_safety_policy", lambda: MappingProxyType(self.policy))
        self.patch(targeted, "collect_safety_context", lambda: self.ctx)
        self.patch(targeted, "processes", lambda: self.rows)
        self.idle = self.patch(targeted, "require_native_idle", return_value=None)

    def patch(self, owner, name, *args, **kwargs):
        return self.stack.enter_context(patch.object(owner, name, *args, **kwargs))

    def put(self, path, age=30 * DAY, size=4096, data=None):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(b"x" * size if data is None else data)
        self.age(path, age)
        return path

    @staticmethod
    def age(path, age):
        when = time.time() - age
        os.utime(path, (when, when), follow_symlinks=False)

    def index(self, root=None, name="disk_index.sqlite"):
        """A minimal index with the columns the queries use."""
        root = Path(root or self.home)
        db = self.cache / name
        db.unlink(missing_ok=True)
        ids = {}
        with closing(sqlite3.connect(db)) as con, con:
            con.executescript("""
                CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT);
                CREATE TABLE dirs(dir_id INTEGER PRIMARY KEY, path TEXT UNIQUE, parent_id INTEGER,
                                  is_package INTEGER DEFAULT 0, subtree_bytes INTEGER DEFAULT 0);
                CREATE TABLE top_files(path TEXT UNIQUE, dir_id INTEGER, dev INTEGER, ino INTEGER, ext TEXT,
                                       physical_bytes INTEGER, logical_bytes INTEGER, mtime INTEGER);
                CREATE INDEX by_size ON top_files(logical_bytes);
                CREATE TABLE dir_history(dir_id INTEGER, day_bucket INTEGER, subtree_bytes INTEGER,
                                         PRIMARY KEY(day_bucket, dir_id));
            """)
            con.execute("INSERT INTO meta VALUES('root_path',?)", (str(root),))
            for folder, dirs, files in os.walk(root):
                dirs.sort()
                ids[folder] = len(ids) + 1
                size = sum(os.lstat(p).st_blocks * 512 for p in Path(folder).rglob("*") if p.is_file())
                con.execute("INSERT INTO dirs(dir_id,path,parent_id,subtree_bytes) VALUES(?,?,?,?)",
                            (ids[folder], folder, ids.get(os.path.dirname(folder), 0), size))
                for name in files:
                    path = os.path.join(folder, name)
                    st = os.lstat(path)
                    if stat.S_ISREG(st.st_mode):
                        con.execute("INSERT INTO top_files VALUES(?,?,?,?,?,?,?,?)", (
                            path, ids[folder], st.st_dev, st.st_ino, os.path.splitext(name)[1].lower(),
                            st.st_blocks * 512, st.st_size, int(st.st_mtime)))
        return db

    def view(self, mode, root=None):
        return cockpit.view(SimpleNamespace(mode=mode, root=str(root or self.home), path="/", offset=0, generation=None))

    def listed(self, mode):
        return {r["path"]: r for r in self.view(mode)["rows"] if "path" in r}

    def refused(self, kind, path, message):
        with self.assertRaises(targeted.Refused) as caught:
            targeted.inspect(kind, str(path))
        self.assertIn(message, str(caught.exception))


class Queries(Fixture):
    def test_walk_is_a_byte_range_with_exact_pruning(self):
        paths = ["a", "a-1", "a-1/x", "a.b", "a/in", "a/in/deep", "a0", "a0/y", "b%c", "b_c", "B"]
        db = self.cache / "walk.sqlite"
        with closing(sqlite3.connect(db)) as con, con:
            con.execute("CREATE TABLE dirs(path TEXT UNIQUE)")
            con.executemany("INSERT INTO dirs VALUES(?)", [("/r/" + p,) for p in paths])
            con.executemany("INSERT INTO dirs VALUES(?)", [("/r",), ("/r0",), ("/r-x/a",), ("/R/a",)])
            con.executemany("INSERT INTO dirs VALUES(?)", [(f"/r/many/{i:05}",) for i in range(9000)])
        with index_query.IndexQuery(db) as q:
            seen = []
            q.walk("dirs", "/r", lambda p: seen.append(p) or p == "/r/a")
            kept = [p for p in paths if not p.startswith("a/")]
            self.assertEqual([p for p in seen if "/many/" not in p], sorted("/r/" + p for p in kept))
            self.assertEqual(sum("/many/" in p for p in seen), 9000)
            plan = " ".join(r[3] for r in q.rows("EXPLAIN QUERY PLAN SELECT path FROM dirs WHERE path>=? AND path<? "
                                                  "ORDER BY path LIMIT ?", ("/r/", "/r0", 9)))
            self.assertIn("SEARCH", plan)
            self.assertNotIn("TEMP B-TREE", plan)
            self.assertEqual((q.rows("PRAGMA cache_size")[0][0], q.rows("PRAGMA mmap_size")[0][0]), (-2048, 0))
        source = (ROOT / "scanner/targeted_cleanup.py").read_text()
        self.assertNotIn(" LIKE ", source)
        self.assertNotIn(" GLOB ", source)


class Render(Fixture):
    def clip(self, where="Movies/job/render_tmp", name="overlay_01_rgba.mov", **kwargs):
        return self.put(self.home / where / name, **kwargs)

    def test_names_count_only_inside_temporary_folders(self):
        inside = [self.clip(f"Movies/{i}/{d}") for i, d in enumerate(("render_tmp", ".render_tmp", "tmp_work", "tmp/sub"))]
        chunks = self.home / "Movies/job/overlay_chunks"
        self.put(chunks / "chunk_1.mov")
        configured = self.home / "Movies/cfg/Scratch"
        self.policy["render_temp_dirs"] = (str(configured),)
        inside.append(self.clip("Movies/cfg/Scratch/day1"))
        outside = [self.clip("Movies/job"), self.clip("Movies/job/export"), self.clip("Movies/attmp"),
                   self.put(self.home / "Movies/job/render_tmp/final.mov"),
                   self.clip("Library/Caches/x/render_tmp"), self.clip(".hidden/render_tmp"),
                   self.clip("Movies/Lib.photoslibrary/render_tmp")]
        self.index()
        rows = self.listed("render_intermediates")
        self.assertEqual(set(rows), {str(p) for p in (*inside, chunks)})
        self.assertTrue(all(r["eligible"] and not r["selected"] for r in rows.values()), rows)
        self.assertEqual(rows[str(chunks)]["identity"], identity(chunks))
        for path in outside:
            self.refused(targeted.RENDER, path, "白名单")
        # A volume or account called tmp… proves nothing.
        for path in ("/Volumes/tmpdisk/overlay_rgba.mov", "/Users/tmpuser/overlay_rgba.mov"):
            with self.assertRaises(targeted.Refused):
                targeted.classify(targeted.RENDER, path)
        self.assertTrue(targeted.classify(targeted.RENDER, "/Volumes/Work/tmp1/overlay_rgba.mov"))
        self.policy["invalid"] = True
        self.refused(targeted.RENDER, inside[0], "保护配置")

    def test_72_hours_uses_newest_file_at_any_depth(self):
        fresh = self.clip(age=71 * HOUR)
        self.refused(targeted.RENDER, fresh, "72 小时")
        self.age(fresh, 73 * HOUR)
        self.assertTrue(targeted.inspect(targeted.RENDER, str(fresh)))
        self.age(fresh, -HOUR)
        self.refused(targeted.RENDER, fresh, "72 小时")
        chunks = self.home / "Movies/job/overlay_chunks"
        deep = self.put(chunks / "a/b/c.mov", age=HOUR)
        self.put(chunks / "old.mov")
        for folder in (chunks / "a/b", chunks / "a", chunks):
            self.age(folder, 90 * DAY)  # The outer mtime looks old, the content is not.
        self.refused(targeted.RENDER, chunks, "72 小时")
        self.age(deep, 5 * DAY)
        for folder in (chunks / "a/b", chunks / "a", chunks):
            self.age(folder, 0)  # And a fresh outer mtime alone does not block.
        self.assertEqual(targeted.inspect(targeted.RENDER, str(chunks))["files"], 2)

    def test_project_references_up_to_two_parents(self):
        clip = self.clip("Movies/job/render/tmp1", "overlay 镜头&1_rgba.mov")
        base = self.home / "Movies/job"
        name = clip.name
        samples = {
            "same": (clip.parent / "cut.fcpxml", name.replace("&", "&amp;").encode()),
            "encoded": (base / "render/cut.fcpxml", targeted.quote(name).encode()),
            "draft": (base / "draft_content.json", json.dumps({"path": "/x/" + name}).encode()),
            "gzip": (base / "edit.prproj", gzip.compress(b"<a>" * 900_000 + name.replace("&", "&amp;").encode())),
            "bundle": (base / "cut.fcpxmld/Info.fcpxml", targeted.quote(name).lower().encode()),
        }
        for label, (project, data) in samples.items():
            with self.subTest(label):
                self.put(project, data=data)
                self.refused(targeted.RENDER, clip, "引用")
                shutil.rmtree(project.parent) if project.parent.suffix else project.unlink()
        self.put(base / "other.prproj", data=gzip.compress(b"unrelated"))
        self.put(self.home / "Movies/far.fcpxml", data=name.encode())  # Three levels up.
        self.assertTrue(targeted.inspect(targeted.RENDER, str(clip)))
        (base / "broken.prproj").write_bytes(b"\x1f\x8b garbage")
        self.refused(targeted.RENDER, clip, "无法核对工程文件")

    def test_project_reference_hardening_and_utf16_cjk(self):
        # UTF-16-LE CJK matching: '中' (0x4E2D -> b'\x2dN') and '片' (0x7247 -> b'Gr') have ASCII uppercase bytes.
        clip = self.clip("Movies/job/render_tmp", "overlay_中_成片_rgba.mov")
        proj = self.home / "Movies/job/utf16.fcpxml"
        payload = f"<asset name='{clip.name.upper()}'/>".encode("utf-16-le")
        self.put(proj, data=payload)
        self.refused(targeted.RENDER, clip, "引用")
        proj.unlink()

        # Corrupted deflate body inside valid gzip header triggers zlib.error -> caught as Refused.
        corrupt_gz = self.home / "Movies/job/corrupt.prproj"
        valid_header = b"\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03"
        self.put(corrupt_gz, data=valid_header + b"\xff\xff\xff\x00\x01\x02")
        self.refused(targeted.RENDER, clip, "无法核对工程文件")
        corrupt_gz.unlink()

        # Symlink project file is rejected before open.
        real_proj = self.put(self.home / "Movies/elsewhere.txt", data=b"unrelated")
        link_proj = self.home / "Movies/job/link.prproj"
        link_proj.symlink_to(real_proj)
        self.refused(targeted.RENDER, clip, "无法核对工程文件")
        link_proj.unlink()

        # Dataless iCloud .prproj (SF_DATALESS) is refused via lstat without ever calling os.open.
        cloud_proj = self.put(self.home / "Movies/job/cloud.prproj", data=b"unrelated")
        os.chflags(cloud_proj, stat.UF_HIDDEN)
        opened, real_open = [], os.open
        with patch.object(targeted, "SF_DATALESS", stat.UF_HIDDEN), \
             patch.object(targeted, "_ICLOUD_FLAGS", stat.UF_HIDDEN), \
             patch.object(targeted.os, "open", side_effect=lambda p, *a, **k: opened.append(str(p)) or real_open(p, *a, **k)):
            self.refused(targeted.RENDER, clip, "无法核对工程文件")
        self.assertNotIn(str(cloud_proj), opened)
        os.chflags(cloud_proj, 0)
        cloud_proj.unlink()
        self.assertTrue(targeted.inspect(targeted.RENDER, str(clip)))

    def test_private_tmp_root_is_not_render_temp_dir(self):
        self.assertFalse(targeted.is_render_temp_dir("/private/tmp"))
        self.assertFalse(targeted.is_render_temp_dir("/tmp"))
        self.assertFalse(targeted.is_render_temp_dir("/PRIVATE/TMP"))
        self.assertFalse(targeted.is_render_temp_dir("/private/tmp/unrelated_dir"))
        self.assertTrue(targeted.is_render_temp_dir("/private/tmp/render_tmp"))
        self.assertTrue(targeted.is_render_temp_dir("/private/tmp/tmp_render"))
        self.assertTrue(targeted.is_render_temp_dir("/Volumes/Work/tmp1"))

    def test_protected_content_owner_links_and_references(self):
        chunks = self.home / "Movies/job/overlay_chunks"
        self.put(chunks / "a.mov")
        for name in ("edit.prproj", "draft_content.json", "成片 v1.mov", "cache.sqlite"):
            with self.subTest(name):
                extra = self.put(chunks / "sub" / name)
                self.refused(targeted.RENDER, chunks, "受保护内容")
                extra.unlink()
        self.refused(targeted.RENDER, self.clip("Movies/成片/render_tmp"), "受保护内容")
        (self.home / "alias").symlink_to(self.home / "Movies")
        self.refused(targeted.RENDER, self.home / "alias/job/overlay_chunks", "软链")
        os.link(self.clip(name="overlay_h_rgba.mov"), self.home / "second")
        self.refused(targeted.RENDER, self.home / "Movies/job/render_tmp/overlay_h_rgba.mov", "硬链接")
        key = scan_safety._key(chunks / "a.mov")
        self.ctx["symlink_targets"] = {key: {"~/link"}}
        self.refused(targeted.RENDER, chunks, "软链指向此处")
        self.ctx["symlink_targets"] = {scan_safety._key(chunks.parent): {"~/link"}}  # An ancestor stays valid.
        self.assertTrue(targeted.inspect(targeted.RENDER, str(chunks)))
        self.ctx["issues"] = ["进程检查失败"]
        self.refused(targeted.RENDER, chunks, "进程检查失败")

    def test_host_processes_block(self):
        clip = self.clip()
        for exe, argv in (("/opt/bin/ffmpeg", "ffmpeg -i a"), ("/usr/bin/python3", "python3 /x/render_overlay.py --job 1"),
                          ("/Applications/Adobe After Effects 2026/aerender", "aerender"),
                          ("/Applications/JianyingPro.app/Contents/MacOS/JianyingPro", ""), ("/x/CapCut", "")):
            with self.subTest(exe):
                self.rows = [(9, exe, argv)]
                self.refused(targeted.RENDER, clip, "请先退出")
        self.rows = [(9, "/usr/bin/vim", "vim notes-about-ffmpeg.txt")]
        self.assertTrue(targeted.inspect(targeted.RENDER, str(clip)))
        self.patch(targeted, "processes", side_effect=subprocess.TimeoutExpired("ps", 5))
        with self.assertRaises(subprocess.TimeoutExpired):
            targeted.inspect(targeted.RENDER, str(clip))


class DeepCaches(Fixture):
    def bundle(self, age):
        bundle = self.home / "Library/Application Support/Claude/vm_bundles/claudevm.bundle"
        self.put(bundle / "rootfs.img", age=60 * DAY)
        self.inner = self.put(bundle / "state/session/data.img", age=age)
        for folder in (bundle / "state/session", bundle / "state", bundle):
            self.age(folder, 60 * DAY)
        return bundle

    def test_claude_vm_uses_internal_max_mtime(self):
        bundle = self.bundle(13 * DAY)
        self.refused(targeted.DEEP, bundle, "14 天")
        self.age(self.inner, 15 * DAY)
        self.index()
        row = self.listed("app_deep_caches")[str(bundle)]
        self.assertTrue(row["eligible"])
        self.assertFalse(row["selected"])
        self.assertIn("删除后下次使用 Claude Cowork/VM 需重下镜像并丢失 VM 内未同步临时文件", row["warning"])
        self.assertIn(row["warning"], row["detail"])
        self.rows = [(7, "/Applications/Claude.app/Contents/MacOS/Claude", "")]
        self.refused(targeted.DEEP, bundle, "请先退出")
        self.rows = [(7, "/Users/x/.local/bin/claude", "claude")]  # The CLI does not own the VM.
        self.assertTrue(targeted.inspect(targeted.DEEP, str(bundle)))
        self.put(bundle.parent / "warm/x.img")
        for other in (bundle.parent, bundle.parent / "warm", bundle / "state", bundle / "rootfs.img"):
            self.refused(targeted.DEEP, other, "白名单")

    def test_jianying_only_regenerable_caches(self):
        data = self.home / "Movies/JianyingPro/User Data"
        good = [data / "Cache" / n for n in ("effect", "sticker", "music_cache", "temp")]
        bad = [data / "Cache", data / "Projects", data / "Cache/smart_matting", data / "Cache/vocal_separation",
               data / "Cache/proxy", data / "Cache/effect/sub"]
        for folder in good + bad:
            self.put(folder / "x.bin")
        self.index()
        rows = self.listed("app_deep_caches")
        self.assertEqual(set(rows), set(map(str, good)))
        for folder in bad:
            self.refused(targeted.DEEP, folder, "白名单")
        draft = self.put(good[0] / "n/draft_content.json")
        self.refused(targeted.DEEP, good[0], "剪映工程")
        draft.unlink()
        for exe in ("/A/JianyingPro", "/A/CapCut.app/Contents/MacOS/CapCut", "/A/VEDetector", "/A/VideoFusion-macOS"):
            self.rows = [(7, exe, "")]
            self.refused(targeted.DEEP, good[0], "请先退出")

    def profile(self, name="puppeteer_dev_chrome_profile-abc", lock="host-1", age=49 * HOUR):
        folder = self.tmp / name
        self.put(folder / "Default/Cookies", age=age)
        if lock:
            (folder / "SingletonLock").symlink_to(lock)
            self.age(folder / "SingletonLock", age)
        return folder

    def test_headless_chrome_requires_a_dead_owner(self):
        good = self.profile(lock=f"my-host.local-{dead_pid()}")
        other = self.profile("org.chromium.Chromium.Xy12", f"h-{dead_pid()}")
        alive = self.profile("puppeteer_dev_chrome_profile-live", f"h-{os.getpid()}")
        foreign = self.profile("puppeteer_dev_chrome_profile-root", "h-1")
        self.index()
        rows = self.listed("app_deep_caches")
        self.assertEqual({p for p, r in rows.items() if r["eligible"]}, {str(good), str(other)})
        self.assertIn("仍在运行", rows[str(alive)]["detail"])
        self.assertFalse(rows[str(foreign)]["can_trash"])
        for lock in ("nodash", "h-", "h-0", "h-99999999999", "h-12x"):
            with self.subTest(lock=lock):
                folder = self.profile(f"puppeteer_dev_chrome_profile-{lock}", lock)
                self.refused(targeted.DEEP, folder, "SingletonLock")
        with patch.object(targeted.os, "kill", side_effect=PermissionError):
            self.refused(targeted.DEEP, good, "无法确认")
        with patch.object(targeted.os, "kill", side_effect=ProcessLookupError) as kill:
            self.assertTrue(targeted.inspect(targeted.DEEP, str(good)))
            self.assertEqual(kill.call_args[0][1], 0)  # Only ever a probe.
        self.age(good / "Default/Cookies", 47 * HOUR)
        self.age(good, 90 * DAY)
        self.refused(targeted.DEEP, good, "48 小时")

    def test_headless_chrome_after_a_normal_exit(self):
        """Chrome removes SingletonLock when it quits. Then age, command lines and mp_locks have to agree."""
        folder = self.profile(lock=None)
        self.index()
        row = self.listed("app_deep_caches")[str(folder)]
        self.assertTrue(row["eligible"], row["detail"])
        fresh = self.profile("org.chromium.Chromium.new", None, age=47 * HOUR)
        self.refused(targeted.DEEP, fresh, "48 小时")
        # Chrome is usually started with /tmp, which is a link to /private/tmp.
        self.rows.append((77, "/x/chrome-headless-shell", f"chrome --user-data-dir=/tmp/{folder.name} --headless"))
        self.refused(targeted.DEEP, folder, "进程 77")
        self.rows.pop()
        self.patch(targeted, "processes", side_effect=subprocess.TimeoutExpired("ps", 5))
        with self.assertRaises(subprocess.TimeoutExpired):
            targeted.inspect(targeted.DEEP, str(folder))
        self.patch(targeted, "processes", lambda: self.rows)
        self.idle.side_effect = ValueError("检测到进程占用")
        with self.assertRaisesRegex(ValueError, "占用"):
            targeted.authorize(targeted.DEEP, str(folder), identity(folder))
        self.idle.side_effect = None
        self.assertEqual(targeted.authorize(targeted.DEEP, str(folder), identity(folder))["group"], "chrome_tmp")
        (folder / "SingletonLock").write_bytes(b"not a link")
        self.age(folder / "SingletonLock", 3 * DAY)
        self.refused(targeted.DEEP, folder, "SingletonLock")

    def test_capcut_follows_the_same_rules_as_jianying(self):
        data = self.home / "Movies/CapCut/User Data"
        cache = self.put(data / "Cache/effect/x.bin").parent
        draft = data / "Projects/com.lveditor.draft/Trip"
        render = self.put(draft / "Resources/combination/a.mp4").parent
        self.put(draft / "draft_info.json")
        kept = [self.put(draft / "Resources/audioAlg/vocals.wav").parent, self.put(data / "Cache/smart_matting/m.bin").parent]
        for folder, _, _ in os.walk(data, topdown=False):
            self.age(folder, 30 * DAY)
        self.index()
        rows = self.listed("app_deep_caches")
        self.assertEqual({p: r["eligible"] for p, r in rows.items()}, {str(cache): True, str(render): True})
        for row in rows.values():
            self.assertIn("CapCut", row["detail"])
            self.assertNotIn("剪映", row["detail"])
        for folder in kept:
            self.refused(targeted.DEEP, folder, "白名单")
        self.rows = [(7, "/Applications/CapCut.app/Contents/MacOS/CapCut", "")]
        self.refused(targeted.DEEP, cache, "请先退出")
        self.rows = [(1, "/sbin/launchd", "")]
        self.age(draft / "draft_info.json", 2 * DAY)
        self.refused(targeted.DEEP, render, "21 天")

    def test_hard_links_are_counted_once(self):
        folder = self.home / "Movies/job/overlay_chunks"
        first = self.put(folder / "a.mov", size=40_000)
        os.link(first, folder / "b.mov")
        self.put(folder / "c.mov", size=8192)
        found = targeted.newest_write(str(folder))
        self.assertEqual((found["files"], found["bytes"]), (3, first.stat().st_blocks * 512 + 8192))

    def test_headless_chrome_ownership_and_place(self):
        good = self.profile(lock=f"h-{dead_pid()}")
        link = self.tmp / "puppeteer_dev_chrome_profile-link"
        link.symlink_to(good)
        self.refused(targeted.DEEP, link, "软链")
        with patch.object(targeted.os, "getuid", return_value=os.getuid() + 1):
            self.refused(targeted.DEEP, good, "不属于当前用户")
        self.refused(targeted.DEEP, good / "Default", "白名单")
        self.refused(targeted.DEEP, self.tmp / "puppeteer_other", "白名单")

    def test_chrome_site_storage_is_report_only(self):
        profile = self.home / "Library/Application Support/Google/Chrome/Profile 2"
        storage = profile / "Service Worker/CacheStorage"
        self.put(storage / "origin/data", size=70_000)
        caches = [self.home / "Library/Caches/Google/Chrome/Default" / n for n in ("Cache", "Code Cache")]
        for folder in (*caches, caches[0].parent / "Other"):
            self.put(folder / "data_0")
        self.index()
        rows = self.listed("app_deep_caches")
        row = rows.pop(str(storage))
        self.assertIs(row["eligible"], False)
        self.assertIs(row["can_trash"], False)
        self.assertIsNone(row["identity"])
        self.assertIn("chrome://settings/content/all", row["detail"])
        self.assertEqual({p: r["eligible"] for p, r in rows.items()}, {str(c): True for c in caches})
        for kind in targeted.KINDS:
            for path in (storage, storage.parent, storage / "origin"):
                self.refused(kind, path, "白名单")
        result = executor.cmd_trash_targeted(targeted.DEEP, str(storage), identity(storage))
        self.assertFalse(result["ok"])
        self.assertTrue(storage.is_dir())
        self.rows = [(3, "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", "")]
        self.refused(targeted.DEEP, caches[0], "请先退出")

    def test_empty_chrome_cache_storage_and_temp_chrome_direct_children(self):
        # Empty 0-byte CacheStorage is excluded; non-empty is kept.
        empty_sw = self.home / "Library/Application Support/Google/Chrome/Profile Empty/Service Worker/CacheStorage"
        empty_sw.mkdir(parents=True)
        non_empty_sw = self.home / "Library/Application Support/Google/Chrome/Profile Full/Service Worker/CacheStorage"
        self.put(non_empty_sw / "origin/blob", size=8192)
        # Direct child of TMP_ROOT matched; nested descendants must not be returned by temp_chrome_candidates.
        direct = self.profile("puppeteer_dev_chrome_profile-top", f"h-{dead_pid()}")
        self.put(direct / "puppeteer_dev_chrome_profile-nested/data")
        self.patch(targeted, "PARTITION_MIN_BYTES", 1)
        self.patch(targeted, "INSTALLER_MIN_BYTES", 1)
        db = self.index()
        with index_query.IndexQuery(db) as q:
            _, storage = targeted.deep_candidates(q)
            self.assertEqual([p for p, _ in storage], [str(non_empty_sw)])
            temps = targeted.temp_chrome_candidates(q)
            self.assertEqual([p for p, _ in temps], [str(direct)])

    def test_review_caches_project_newest_for_multi_event_fcpbundle(self):
        lib = self.home / "Movies/Multi.fcpbundle"
        self.put(lib / "CurrentVersion.flexolibrary", age=30 * DAY)
        candidates = []
        for idx in range(5):
            ev = lib / f"Event{idx}"
            self.put(ev / "CurrentVersion.fcpevent", age=30 * DAY)
            rf = ev / "Render Files"
            self.put(rf / "clip.mov", age=30 * DAY)
            candidates.append((str(rf), 4096))
        for folder, _, _ in os.walk(lib, topdown=False):
            self.age(folder, 30 * DAY)
        calls = []
        real_newest = targeted.newest_write

        def counted_newest(path, reject=None):
            calls.append(path)
            return real_newest(path, reject)

        with patch.object(targeted, "newest_write", side_effect=counted_newest):
            rows = targeted.review(targeted.DEEP, candidates)
        self.assertEqual(len(rows), 5)
        self.assertTrue(all(r["eligible"] for r in rows), rows)
        # Whole .fcpbundle walked exactly ONCE across all 5 events.
        self.assertEqual(calls.count(str(lib)), 1)


class Installers(Fixture):
    def setUp(self):
        super().setUp()
        self.patch(targeted, "evaluate_safety", return_value=dict(SAFE))
        self.images = self.patch(targeted, "mounted_images", return_value=set())
        with closing(sqlite3.connect(self.cache / "app_graph.sqlite")) as con, con:
            con.execute("CREATE TABLE apps(path TEXT, name TEXT)")
        for name in ("Widget", "Chat Cut", "剪映专业版"):
            self.install(name)

    def install(self, name):
        info = self.apps / f"{name}.app/Contents/Info.plist"
        info.parent.mkdir(parents=True)
        info.write_bytes(plistlib.dumps({"CFBundleName": name}))
        with closing(sqlite3.connect(self.cache / "app_graph.sqlite")) as con, con:
            con.execute("INSERT INTO apps VALUES(?,?)", (str(self.apps / f"{name}.app"), name))

    def package(self, name, age=10 * DAY, size=21_000_000, folder="Downloads"):
        path = self.home / folder / name
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("wb") as f:
            f.truncate(size)
        self.age(path, age)
        return path

    def test_listing_rejects_zip_small_and_other_places(self):
        good = [self.package("Widget-1.2.3-arm64.dmg"), self.package("ChatCut_v5 (1).PKG", folder="Desktop"),
                self.package("剪映专业版_9.0.dmg")]
        self.package("Widget-1.2.3.zip")
        self.package("Widget.dmg", size=19_999_999)
        elsewhere = self.package("Widget.dmg", folder="Movies")
        self.index()
        rows = self.listed("stale_installers")
        self.assertEqual({p for p, r in rows.items() if r["eligible"]}, set(map(str, good)), rows)
        self.assertFalse(any(p.endswith(".zip") for p in rows))
        self.assertNotIn(str(elsewhere), rows)
        self.refused(targeted.INSTALLERS, self.home / "Downloads/Widget-1.2.3.zip", "白名单")
        self.refused(targeted.INSTALLERS, elsewhere, "白名单")
        self.refused(targeted.INSTALLERS, self.home / "Downloads/Widget.dmg", "20 MB")

    def test_interrupted_seek_lists_the_same_installers(self):
        """A slow index used to end in KeyError: 0, because the fallback returned dicts."""
        self.package("Widget-1.2.3-arm64.dmg", size=30_000_000)
        self.package("ChatCut_v5.pkg", folder="Desktop")
        self.package("剪映专业版_9.0.dmg", size=25_000_000)
        self.package("movie.mov", size=90_000_000)
        real, interrupted = index_query.IndexQuery.rows, []

        def slow(reader, sql, params=()):
            if "FROM top_files" in sql and "_hit" not in sql:
                interrupted.append(sql)
                raise sqlite3.OperationalError("interrupted")
            return real(reader, sql, params)

        with index_query.IndexQuery(self.index()) as index:
            seek = targeted.installer_candidates(index)
            with patch.object(index_query.IndexQuery, "rows", slow):
                fallback = targeted.installer_candidates(index)
        self.assertEqual(len(interrupted), 2)
        self.assertEqual(seek, fallback)
        self.assertEqual([os.path.basename(p) for p, _ in seek],
                         ["Widget-1.2.3-arm64.dmg", "剪映专业版_9.0.dmg", "ChatCut_v5.pkg"])
        self.assertTrue(all(type(size) is int for _, size in seek))

    def test_mounted_image_is_excluded(self):
        image = self.package("Widget.dmg")
        st = image.stat()
        for evidence in ({str(image)}, {(st.st_dev, st.st_ino)}):
            self.images.return_value = evidence
            self.refused(targeted.INSTALLERS, image, "已挂载")
        self.images.side_effect = targeted.Refused("无法读取已挂载的磁盘映像")
        self.refused(targeted.INSTALLERS, image, "无法读取")
        self.images.side_effect = None

    def test_hdiutil_output(self):
        self.stack.close()
        image = self.package("a.dmg")
        doc = plistlib.dumps({"images": [{"image-path": str(image)}, {"system-entities": []}]})
        for rc, out, ok in ((0, doc, True), (1, doc, False), (0, b"junk", False), (0, plistlib.dumps({}), False)):
            with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], rc, out, b"")) as run:
                if ok:
                    self.assertIn(str(image), targeted.mounted_images())
                    self.assertEqual(run.call_args[0][0], ["/usr/bin/hdiutil", "info", "-plist"])
                else:
                    with self.assertRaises(targeted.Refused):
                        targeted.mounted_images()

    def test_age_and_install_time(self):
        self.refused(targeted.INSTALLERS, self.package("Widget.dmg", age=6 * DAY), "7 天")
        self.refused(targeted.INSTALLERS, self.package("Unknown Tool.dmg"), "未找到对应")
        image = self.package("Widget.pkg")
        app = str(self.apps / "Widget.app")
        self.assertEqual(targeted.inspect(targeted.INSTALLERS, str(image))["app"], app)
        with patch.object(targeted, "_landed", return_value=image.stat().st_mtime - 1):
            self.refused(targeted.INSTALLERS, image, "可能尚未安装")
        with patch.object(targeted, "_landed", return_value=image.stat().st_mtime):
            self.assertTrue(targeted.inspect(targeted.INSTALLERS, str(image)))
        shutil.rmtree(app)
        self.refused(targeted.INSTALLERS, image, "已不在")
        (self.cache / "app_graph.sqlite").unlink()
        self.refused(targeted.INSTALLERS, image, "图谱")

    def test_product_names(self):
        for installer, app, same in (
                ("Claude.dmg", "Claude", True), ("googlechrome.dmg", "Google Chrome", True),
                ("Docker Desktop Installer.dmg", "Docker", False), ("Foo-1.0-macOS-universal.dmg", "Foo", True),
                ("Foo-arm64-en.dmg", "Foo", True), ("Foo-macOS-x64.dmg", "Foo", True),
                ("FooBar.dmg", "Foo", False), ("Foo Plugin.dmg", "Foo", False), ("1.dmg", "1", False),
                ("QQ_9.1.dmg", "QQ", False), ("微信_mac_v4.dmg", "微信", True)):
            with self.subTest(installer):
                self.assertIs(targeted.names_match(installer, app), same)

    def test_product_names_no_redos(self):
        for name in (
                "Chrome_" + "1" * 40 + "_canary.dmg",
                "Chrome_" + "macosx" * 30 + "_canary.dmg",
                "Chrome_" + "x8664" * 30 + "_canary.dmg",
                "Chrome_" + "universal2" * 30 + "_canary.dmg"):
            with self.subTest(name=name[:28]):
                start = time.perf_counter()
                self.assertIs(targeted.names_match(name, "Chrome"), False)
                self.assertLess((time.perf_counter() - start) * 1000, 10.0)

    def test_installed_apps_includes_depth_two_vendor_bundles(self):
        vendor_app = self.apps / "Adobe Premiere Pro 2026/Adobe Premiere Pro 2026.app"
        info = vendor_app / "Contents/Info.plist"
        info.parent.mkdir(parents=True)
        info.write_bytes(plistlib.dumps({"CFBundleName": "Adobe Premiere Pro 2026"}))
        nested_helper = self.apps / "Widget.app/Contents/Helpers/Helper.app"
        deep_app = self.apps / "Vendor/Sub/TooDeep.app"
        with closing(sqlite3.connect(self.cache / "app_graph.sqlite")) as con, con:
            con.executemany("INSERT INTO apps VALUES(?,?)", [
                (str(vendor_app), "Adobe Premiere Pro 2026"),
                (str(nested_helper), "Helper"),
                (str(deep_app), "TooDeep"),
            ])
        paths = {p for p, _ in targeted.installed_apps()}
        self.assertIn(str(vendor_app), paths)
        self.assertNotIn(str(nested_helper), paths)
        self.assertNotIn(str(deep_app), paths)


    def test_home_applications_and_linked_bundles_count_as_installed(self):
        def bundle(path):
            info = path / "Contents/Info.plist"
            info.parent.mkdir(parents=True)
            info.write_bytes(b"x")
            return path
        system = self.home / "System Applications"
        disk = self.home / "External/应用程序"
        own = bundle(self.apps / "Own.app")
        moved = bundle(disk / "Moved.app")
        unlinked = bundle(disk / "Unlinked.app")
        system.mkdir()
        (system / "Moved.app").symlink_to(moved)
        (system / "Dead.app").symlink_to(disk / "Dead.app")
        twice = [bundle(root / "Twice.app") for root in (system, self.apps)]
        with closing(sqlite3.connect(self.cache / "app_graph.sqlite")) as con, con:
            con.executemany("INSERT INTO apps VALUES(?,?)", [(str(p), p.stem) for p in (own, moved, unlinked, *twice)])
        self.patch(targeted, "APPS_DIR", system)
        found = {p for p, _ in targeted.installed_apps()}
        self.assertLessEqual({str(p) for p in (own, moved, *twice)}, found)
        self.assertFalse({str(unlinked), str(disk / "Dead.app")} & found)
        landed = {str(twice[0]): 100.0, str(twice[1]): 200.0}
        image = self.put(self.home / "Downloads/Twice-2.0.dmg")
        os.utime(image, (150, 150))
        with patch.object(targeted, "_landed", side_effect=lambda p: landed[p]):
            self.assertEqual(targeted.installed_match(str(image)), str(twice[1]))  # The copy installed last counts.
            os.utime(image, (250, 250))
            with self.assertRaisesRegex(targeted.Refused, "更新"):
                targeted.installed_match(str(image))
        with patch.object(targeted, "_landed", side_effect=FileNotFoundError), self.assertRaisesRegex(targeted.Refused, "应用程序目录"):
            targeted.installed_match(str(image))
        # ~/Applications itself may be a link to another disk. The app graph records the real location.
        shutil.rmtree(self.apps)
        other = self.home / "External/Applications"
        far = bundle(other / "Far.app")
        self.apps.symlink_to(other)
        with closing(sqlite3.connect(self.cache / "app_graph.sqlite")) as con, con:
            con.execute("INSERT INTO apps VALUES(?,?)", (str(far), "Far"))
        self.assertIn(str(far), dict(targeted.installed_apps()))

    def test_installer_listing_reports_its_coverage(self):
        self.put(self.home / "Downloads/App.dmg", size=targeted.INSTALLER_MIN_BYTES)
        with index_query.IndexQuery(self.index()) as q:
            found = targeted.installer_candidates(q)
            self.assertEqual([Path(p).name for p, _ in found], ["App.dmg"])
            self.assertEqual((found.coverage["complete"], found.coverage["examined"]), (True, 1))
            self.assertEqual(targeted.installer_candidates(q, []), [])


class SupportFolders(Fixture):
    """Electron apps whose support folder is not named after the bundle."""
    def setUp(self):
        super().setUp()
        (self.cache / "app_graph.sqlite").unlink(missing_ok=True)
        with closing(sqlite3.connect(self.cache / "app_graph.sqlite")) as con, con:
            con.executescript("""
                CREATE TABLE apps(app_id INTEGER PRIMARY KEY, path TEXT, bid TEXT, name TEXT, is_system INTEGER);
                CREATE TABLE app_aliases(alias TEXT, app_id INTEGER, source TEXT);
                CREATE TABLE app_support_tokens(path TEXT, token TEXT);
            """)

    def app(self, title, bundle_id, installed=True, system=0, **aliases):
        path = self.apps / f"{title}.app"
        if installed:
            path.mkdir()
        with closing(sqlite3.connect(self.cache / "app_graph.sqlite")) as con, con:
            ident = con.execute("INSERT INTO apps(path,bid,name,is_system) VALUES(?,?,?,?)",
                                (str(path), bundle_id, title, system)).lastrowid
            con.executemany("INSERT INTO app_aliases VALUES(?,?,?)", [
                (alias, ident, source) for source, names in aliases.items() for alias in names])
        return path

    def cache_of(self, name, *tokens):
        folder = self.home / f"Library/Application Support/{name}"
        with closing(sqlite3.connect(self.cache / "app_graph.sqlite")) as con, con:
            con.executemany("INSERT INTO app_support_tokens VALUES(?,?)", [(str(folder), t) for t in tokens])
        return self.put(folder / "Partitions/main/Cache/data_0", size=9000).parent

    def test_vs_code_and_feishu_are_found_through_the_app_graph(self):
        code = self.app("Visual Studio Code", "com.microsoft.VSCode", name=["visual studio code"],
                        bundle=["code", "electron", "microsoft", "vscode"])
        lark = self.app("Lark", "com.electron.lark", name=["lark"], bundle=["electron", "feishu"])
        for name, tokens, app, title in (("Code", ["code"], code, "Visual Studio Code"),
                                         ("LarkShell", ["lark", "larkshell"], lark, "Lark")):
            with self.subTest(name):
                cache = self.cache_of(name, *tokens)
                facts = targeted.inspect(targeted.DEEP, str(cache))
                self.assertEqual((facts["bundles"], facts["hosts"]), ([str(app)], (f"app:{title}",)))
                self.assertIn(f"（{title}）", facts["label"])
                helper = f"{app}/Contents/Frameworks/{title} Helper.app/Contents/MacOS/{title} Helper"
                self.rows.append((9, helper, helper))
                with self.assertRaises(targeted.Busy) as caught:
                    targeted.inspect(targeted.DEEP, str(cache))
                self.assertEqual(caught.exception.apps, [str(app)])
                self.rows.pop()
                self.refused(targeted.DEEP, cache.parent, "Partitions")
                self.refused(targeted.DEEP, cache.parent / "Local Storage", "Partitions")

    def test_weak_or_ambiguous_evidence_is_refused(self):
        self.app("Visual Studio Code", "com.microsoft.VSCode", name=["visual studio code"],
                 bundle=["code", "electron", "microsoft", "vscode"], embedded=["squirrel"], scheme=["opener"], team=["ubf8t346g9"])
        self.app("System", "com.apple.sys", system=1, name=["sys"])
        self.app("Gone", "com.gone.app2", installed=False, name=["gone"])
        for name in ("electron", "microsoft", "squirrel", "opener", "ubf8t346g9", "sys", "gone"):
            with self.subTest(name):
                self.refused(targeted.DEEP, self.cache_of(name.title(), name), "同名应用")
        # A vendor word in the middle of the folder name belongs to all apps of that vendor.
        self.refused(targeted.DEEP, self.cache_of("com.vscode.else", "vscode"), "同名应用")
        cache = self.cache_of("Code", "code")
        self.assertTrue(targeted.inspect(targeted.DEEP, str(cache)))
        self.app("Code Helper Suite", "org.other.suite", name=["code"])
        self.refused(targeted.DEEP, cache, "同名应用")  # Two products claim the folder.
        (self.cache / "app_graph.sqlite").write_bytes(b"damaged")
        self.refused(targeted.DEEP, cache, "同名应用")


class LinkedDownloads(Fixture):
    """~/Downloads is a link to a folder on another local disk."""

    install = Installers.install

    def setUp(self):
        super().setUp()
        self.disk = Path(self.stack.enter_context(tempfile.TemporaryDirectory(prefix="disk-"))).resolve()
        self.real = self.disk / "download"
        self.real.mkdir()
        self.entry = self.home / "Downloads"
        self.entry.rmdir()
        self.entry.symlink_to(self.real)
        self.volumes = self.patch(scan_safety, "_local_volumes", return_value=[str(self.disk)])
        self.patch(scan_safety, "HARD_PROTECTED_PREFIXES", ())
        self.patch(scan_safety, "HOME_STR", str(self.home))
        self.patch(targeted, "mounted_images", return_value=set())
        # What collect_safety_context finds on a Mac set up like this.
        self.ctx["symlink_targets"] = {scan_safety._key(self.real): frozenset({"~/Downloads"})}
        with closing(sqlite3.connect(self.cache / "app_graph.sqlite")) as con, con:
            con.execute("CREATE TABLE apps(path TEXT, name TEXT)")
        self.install("Widget")
        self.image = self.package("Widget-1.2.dmg")

    def package(self, name, folder=None):
        path = (folder or self.real) / name
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("wb") as f:
            f.truncate(21_000_000)
        self.age(path, 10 * DAY)
        return path

    def test_listed_from_the_index_of_that_disk(self):
        desktop = self.package("Widget-1.1.pkg", self.home / "Desktop")
        self.package("Widget-1.3.dmg", self.disk / "elsewhere")
        self.index()
        self.index(self.disk, f"disk_index_{hashlib.sha256(os.fsencode(self.disk)).hexdigest()[:16]}.sqlite")
        rows = self.listed("stale_installers")
        self.assertEqual(set(rows), {str(self.image), str(desktop)})
        self.assertTrue(all(r["eligible"] for r in rows.values()), rows)
        self.assertIn("~/Downloads", str(rows[str(self.image)]))  # The row says why a file on that disk is listed.
        self.assertEqual(targeted.authorize(targeted.INSTALLERS, str(self.image), identity(self.image))["bytes"],
                         self.image.stat().st_blocks * 512)

    def test_missing_index_or_disk_is_said(self):
        self.index()
        view = self.view("stale_installers")
        self.assertEqual(view["rows"], [])
        self.assertIn(f"~/Downloads 位于外接盘「{self.disk.name}」，该盘还没有索引", view["notice"])
        self.real.rename(self.disk / "away")
        self.assertIn("~/Downloads 指向的磁盘未连接", self.view("stale_installers")["notice"])

    def test_only_the_link_itself_is_excused(self):
        targeted.inspect(targeted.INSTALLERS, str(self.image))
        key = scan_safety._key(self.real)
        for links in ({key: frozenset({"~/Downloads", "~/.local/bin/x"})}, {key: frozenset({"~/Desktop"})},
                      {key: frozenset({"~/Downloads"}), scan_safety._key(self.image): frozenset({"~/Downloads"})},
                      {key: frozenset({"~/Downloads"}), scan_safety._key(self.disk): frozenset({"~/other"})}):
            self.ctx["symlink_targets"] = links
            self.refused(targeted.INSTALLERS, self.image, "软链指向此处")
        self.ctx["symlink_targets"] = {key: frozenset({"~/Downloads"})}
        self.ctx["issues"] = ["软链目录不可读"]
        self.refused(targeted.INSTALLERS, self.image, "软链目录不可读")

    def test_every_rule_holds_at_the_real_place(self):
        self.refused(targeted.INSTALLERS, self.entry / self.image.name, "")  # Through the link: not a real path.
        self.refused(targeted.INSTALLERS, self.package("Widget-9.dmg", self.disk / "download2"), "白名单")
        fresh = self.package("Widget-8.dmg")
        self.age(fresh, DAY)
        self.refused(targeted.INSTALLERS, fresh, "7 天")
        self.refused(targeted.INSTALLERS, self.package("Unknown Tool.dmg"), "未找到对应")

    def test_protection_set_on_either_path_counts(self):
        scan_safety.PINS_PATH.parent.mkdir(parents=True)
        for pinned in (self.entry / self.image.name, self.entry, self.real, self.image):
            scan_safety.PINS_PATH.write_text(json.dumps({"protected_paths": [str(pinned)]}))
            scan_safety.PINS_PATH.chmod(0o600)
            self.refused(targeted.INSTALLERS, self.image, "保护")
        scan_safety.PINS_PATH.unlink()
        mark = self.real / scan_safety.SENTINEL
        mark.touch()
        self.refused(targeted.INSTALLERS, self.image, "保护标记")

    def test_scope_follows_the_link_and_never_widens(self):
        def volumes():
            return [f.volume for f in targeted.installer_folders()]

        self.assertEqual(volumes(), [str(self.disk), None])
        self.entry.unlink()
        self.entry.symlink_to(self.disk / "elsewhere")
        self.refused(targeted.INSTALLERS, self.image, "白名单")  # Pointed elsewhere since it was listed.
        for target in (self.disk, self.home / "Movies", self.image, self.disk / "gone"):
            self.entry.unlink()
            self.entry.symlink_to(target)
            self.assertEqual(volumes(), [None, None], target)
            self.refused(targeted.INSTALLERS, self.image, "白名单")
        self.entry.unlink()
        self.entry.symlink_to(self.real)
        self.volumes.return_value = []  # A network share, or a disk that is no longer there.
        self.assertEqual(volumes(), [None, None])
        self.refused(targeted.INSTALLERS, self.image, "白名单")
        self.volumes.return_value = [str(self.disk)]
        with patch.object(targeted.os, "getuid", return_value=os.getuid() + 1):
            self.assertEqual(volumes(), [None, None])  # A link somebody else made.


class Models(Fixture):
    def test_precisions_and_snapshots_are_report_only(self):
        hub = self.home / ".cache/huggingface/hub"
        for repo in ("models--org--Voice-1.7B-bf16", "models--mlx-community--Voice-1.7B-4bit", "models--org--Single"):
            self.put(hub / repo / "blobs/aa", size=9000)
            (hub / repo / "snapshots/rev1").mkdir(parents=True)
        many = hub / "models--org--Multi"
        for i, name in enumerate(("model.fp16.safetensors", "model-Q4_K_M.gguf")):
            blob = self.put(many / f"blobs/{i}", size=5000)
            snap = many / f"snapshots/rev{i}"
            snap.mkdir(parents=True)
            (snap / name).symlink_to(blob)
        (hub / "datasets--org--Voice-4bit").mkdir()
        manifests = self.home / ".ollama/models/manifests/registry.ollama.ai/library"
        for tag, size in (("7b-q4_K_M", 40), ("7b-fp16", 140), ("13b-q4_0", 70)):
            self.put(manifests / "llm" / tag, data=json.dumps({"layers": [{"size": size}, {"size": 1}]}).encode())
        self.index()
        view = self.view("model_duplicates")
        self.assertEqual(len(view["rows"]), 3, view)
        for row in view["rows"]:
            self.assertIs(row["can_trash"], False)
            self.assertIs(row["eligible"], False)
            self.assertNotIn("identity", row)
        text = "\n".join(r["title"] + r["detail"] for r in view["rows"])
        for token in ("voice-1.7b", "bf16", "4bit", "2 个快照", "fp16", "llm:7b", "q4_k_m"):
            self.assertIn(token, text)
        self.assertNotIn("Single", text)
        self.assertNotIn("13b", text)
        self.assertIn("只读", view["notice"])
        self.refused(targeted.MODELS, many, "白名单")
        with self.assertRaises(SystemExit), patch.object(sys, "argv", [
                "x", "trash-targeted", "--kind", "model_duplicates", "--source", "/x", "--identity", "{}"]), \
                patch.object(sys, "stderr"):
            executor.main()

    def test_precision_words(self):
        for name, family, labels in (("Qwen3-4bit", "qwen3", ["4bit"]), ("Qwen3-8-bit", "qwen3", ["8bit"]),
                                     ("Qwen3-bf16", "qwen3", ["bf16"]), ("whisper-small", "whisper-small", []),
                                     ("llm:7b-instruct-q5_K_M", "llm:7b-instruct", ["q5_k_m"]),
                                     ("GLM-4.5", "glm-4.5", []),
                                     ("Qwen3-30B-IQ4_XS", "qwen3-30b", ["iq4_xs"]), ("m-iq2_xxs", "m", ["iq2_xxs"]),
                                     ("Qwen2.5-7B-AWQ", "qwen2.5-7b", ["awq"]),
                                     ("Qwen2.5-7B-GPTQ-Int4", "qwen2.5-7b", ["gptq", "int4"]),
                                     ("Llama-3-8B-exl2-6.0bpw", "llama-3-8b", ["exl2", "6.0bpw"]),
                                     ("gpt-oss-20b-MXFP4", "gpt-oss-20b", ["mxfp4"]),
                                     ("hawq-v3", "hawq-v3", []), ("iq-test", "iq-test", []), ("Qwen3-4B", "qwen3-4b", [])):
            with self.subTest(name):
                self.assertEqual(targeted.split_precision(name), (family, labels))

    def manifest(self, root, name, *layers):
        self.put(root / name, data=json.dumps({"layers": [dict(digest=d, size=n) for d, n in layers]}).encode())

    def groups(self, db=None):
        with index_query.IndexQuery(db or self.index()) as q:
            return {g["family"]: g for g in targeted.model_duplicates(q)}

    def test_ollama_latest_and_shared_layers(self):
        root = self.home / ".ollama/models/manifests/registry.ollama.ai"
        self.manifest(root, "library/llama3/latest", ("sha256:w", 4000), ("sha256:license", 10))
        self.manifest(root, "library/llama3/q8_0", ("sha256:w8", 8000), ("sha256:license", 10))
        self.manifest(root, "library/llama3/q4_0", ("sha256:w", 4000), ("sha256:license", 10))
        self.manifest(root, "someone/tuned/fp16", ("sha256:t", 100), ("sha256:t", 100))
        self.manifest(root, "someone/tuned/q4_0", ("sha256:u", 50))
        code = self.home / "code"
        self.put(code / "a.py", data=b"ollama.chat(model='llama3')\n")
        self.put(code / "b.py", data=b"x = 'llama3.1'; y = 'llama3:8b'; z = 'my-llama3'\n")
        self.put(code / "c.sh", data=b"ollama run someone/tuned:q4_0\n")
        self.patch(targeted, "code_roots", lambda: [str(code)])
        found = self.groups()
        self.assertEqual(set(found), {"llama3", "tuned"})
        members = {m["name"]: m for m in found["llama3"]["members"]}
        self.assertEqual({n: m["bytes"] for n, m in members.items()},
                         {"llama3:latest": 4010, "llama3:q8_0": 8010, "llama3:q4_0": 4010})
        self.assertEqual(found["llama3"]["bytes"], 12010)  # Each blob is on disk once.
        self.assertEqual([h[:2] for h in members["llama3:latest"]["code_refs"]], [("code/a.py", 1)])
        self.assertEqual(members["llama3:q4_0"]["code_refs"], [])
        tuned = {m["name"]: m for m in found["tuned"]["members"]}
        self.assertEqual(tuned["someone/tuned:fp16"]["bytes"], 100)
        self.assertEqual(len(tuned["someone/tuned:q4_0"]["code_refs"]), 1)

    def test_stores_moved_by_a_variable_or_a_link(self):
        disk = self.home / "External"
        self.manifest(disk / "ollama/manifests/registry.ollama.ai", "library/phi3/fp16", ("sha256:a", 100))
        self.manifest(disk / "ollama/manifests/registry.ollama.ai", "library/phi3/latest", ("sha256:b", 50))
        for repo, size in (("models--org--Voice-bf16", 9000), ("models--org--Voice-AWQ", 5000)):
            blob = self.put(disk / "hf/hub" / repo / "blobs/aa", size=size)
            os.link(blob, blob.with_name("bb"))
        db = self.index(self.home / "Movies")  # The index of the home volume knows nothing about the disk.
        self.assertEqual(self.groups(db), {})
        with patch.dict(os.environ, {"HF_HOME": str(disk / "hf"), "OLLAMA_MODELS": str(disk / "ollama")}):
            found = self.groups(db)
        self.assertEqual({f: len(g["members"]) for f, g in found.items()}, {"voice": 2, "phi3": 2})
        self.assertEqual([m["bytes"] for m in found["voice"]["members"]], [12288, 8192])  # Hard links once.
        (self.home / ".ollama").symlink_to(disk)
        (disk / "models").symlink_to(disk / "ollama")
        (self.home / ".cache/huggingface").symlink_to(disk / "hf")
        self.assertEqual(targeted._model_stores(), ([str(disk / "hf/hub")], [str(disk / "ollama/manifests")]))
        with patch.dict(os.environ, {"HF_HOME": str(disk / "hf")}):  # Both ways lead to one place.
            self.assertEqual(set(self.groups(db)), {"voice", "phi3"})
            self.assertEqual(len(targeted._model_stores()[0]), 1)
        # A second copy of the same model in another store is worth showing even without a second precision.
        (self.home / ".cache/huggingface").unlink()
        for hub in (self.home / ".cache/huggingface/hub", disk / "hf/hub"):
            self.put(hub / "models--org--Twice/blobs/aa", size=4096)
        with patch.dict(os.environ, {"HF_HOME": str(disk / "hf")}):
            self.assertEqual(self.groups(db)["twice"]["bytes"], 8192)
        with patch.object(targeted, "canonical_path", side_effect=lambda p: "/Volumes/NAS/models"), \
                patch.object(targeted.scan_safety, "_local_volumes", return_value=["/Volumes/Disk"]), \
                patch.object(targeted.os.path, "isdir", side_effect=AssertionError("network share opened")):
            self.assertEqual(targeted._model_stores(), ([], []))

    def test_snapshots_depth_three_and_sharing_walk_cap(self):
        hub = self.home / ".cache/huggingface/hub"
        repo = hub / "models--org--Diffuser"
        b1 = self.put(repo / "blobs/b1", size=4096)
        b2 = self.put(repo / "blobs/b2", size=4096)
        b3 = self.put(repo / "blobs/b3", size=4096)
        b4 = self.put(repo / "blobs/b4", size=4096)
        snap = repo / "snapshots/rev1"
        for rel, blob in (
                ("transformer/model.fp16.safetensors", b1),
                ("a/b/weights-bf16.safetensors", b2),
                ("a/b/c/model-Q4_K_M.gguf", b3),
                ("a/b/c/d/too_deep.int8.safetensors", b4)):
            target = snap / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            target.symlink_to(blob)
        revs, variants = targeted._snapshots(str(repo))
        self.assertEqual(revs, ["rev1"])
        self.assertIn("fp16", variants)
        self.assertIn("bf16", variants)
        self.assertIn("q4_k_m", variants)
        self.assertNotIn("int8", variants)  # Depth 4 is beyond the depth-3 cap.

        # inspect_symlink_sharing caps target walk by entry limit / timeout and reports complete=False.
        capped = targeted.inspect_symlink_sharing(str(repo), str(hub), links=([], True), limit=2)
        self.assertIs(capped["complete"], False)
        timed_out = targeted.inspect_symlink_sharing(str(repo), str(hub), links=([], True), timeout_sec=-1.0)
        self.assertIs(timed_out["complete"], False)


class Duplicates(Fixture):
    def test_notice_warns_about_clones(self):
        for name in ("a", "b", "c"):
            self.put(self.home / f"Movies/{name}.mov", size=1 << 20)
        self.index()
        view = self.view("duplicates")
        self.assertEqual(len(view["rows"]), 1)
        self.assertIn("同卷同 SHA-256 若为 APFS 克隆副本，删除单份可能不释放物理空间", view["notice"])
        self.assertIn("逻辑重复量 " + cockpit.fmt_bytes(2 << 20), view["notice"])
        self.assertIn("并非预计释放量", view["notice"])


class Executor(Fixture):
    def setUp(self):
        super().setUp()
        self.clip = self.put(self.home / "Movies/job/render_tmp/overlay_a_rgba.mov")
        self.chunks = self.home / "Movies/job/overlay_chunks"
        self.put(self.chunks / "n/1.mov")

    def run_it(self, path, ident=None, kind=targeted.RENDER):
        return executor.cmd_trash_targeted(kind, str(path), ident or identity(path))

    def ledger(self):
        return json.loads((self.cache / "offload_ledger.json").read_text())

    def test_file_and_allowlisted_folder_move_atomically(self):
        for path in (self.clip, self.chunks):
            with self.subTest(path.name):
                before = identity(path)
                self.idle.reset_mock()
                result = self.run_it(path)
                self.assertTrue(result["ok"], result)
                self.assertFalse(path.exists())
                moved = Path(result["trash_path"])
                self.assertEqual(moved.parent, self.home / ".Trash")
                self.assertTrue(moved.name.startswith(path.stem))
                self.assertEqual(moved.stat().st_ino, before["inode"])
                row = self.ledger()[-1]
                self.assertRegex(row["id"], r"^trash_[0-9a-f]{32}$")
                self.assertEqual((row["original_action"], row["identity"]), ("trashed", before))
                self.assertEqual([c.kwargs["directory"] for c in self.idle.call_args_list], [path == self.chunks] * 2)
        self.assertEqual(stat.S_IMODE((self.cache / "offload_ledger.json").stat().st_mode), 0o600)
        self.assertFalse(executor.cmd_restore(row["id"])["ok"])
        rows = cockpit.history(False)
        self.assertEqual([r["eligible"] for r in rows], [False, False])
        self.assertIn("已移入废纸篓", rows[0]["detail"])

    def test_every_gate_is_rechecked_at_execution(self):
        ident = identity(self.clip)
        self.assertFalse(self.run_it(self.clip, dict(ident, inode=1))["ok"])
        self.assertFalse(executor.cmd_trash_targeted(targeted.RENDER, str(self.clip), None)["ok"])
        self.assertFalse((self.cache / "offload_ledger.json").exists())
        self.idle.side_effect = ValueError("检测到进程占用")
        self.assertIn("占用", self.run_it(self.clip)["error"])
        # Idle on the first pass, opened before the second: the rename never happens.
        self.idle.side_effect = [None, ValueError("检测到进程占用")]
        with patch.object(executor, "_move_to_macos_trash", side_effect=AssertionError("moved")):
            self.assertFalse(self.run_it(self.clip)["ok"])
        self.assertEqual(self.ledger()[-1]["original_action"], "retained")
        self.idle.side_effect = None
        self.rows = [(5, "/x/ffmpeg", "")]
        self.assertIn("请先退出", self.run_it(self.clip)["error"])
        self.rows = [(1, "launchd", "")]
        self.assertTrue(self.clip.exists())
        wrong = self.home / "Movies/job/final_rgba.mov"
        self.put(wrong)
        self.assertIn("白名单", self.run_it(wrong)["error"])
        # The generic folder policy stays closed.
        self.assertEqual(scan_safety.dir_action(self.chunks, identity(self.chunks), dict(SAFE)), "keep")
        with self.assertRaises(ValueError):
            executor._check_idle(self.chunks, identity(self.chunks), "trash")

    def test_parent_swap_is_refused(self):
        real = executor._parent_key
        with patch.object(executor, "_parent_key", side_effect=lambda p: [real(p)[0], 1]):
            result = self.run_it(self.clip)
        self.assertFalse(result["ok"])
        self.assertIn("源目录已变化", result["error"])
        self.assertTrue(self.clip.exists())


class Capacity(unittest.TestCase):
    def check(self, total, free, size, fs="smbfs", **alerts):
        policy = {"alerts": alerts}
        with patch.object(executor, "get_safety_policy", return_value=policy), \
                patch.object(executor.shutil, "disk_usage", return_value=SimpleNamespace(total=total, free=free)):
            executor._check_capacity(Path("/Volumes/Archive"), fs, size)

    def test_red_line(self):
        gib, tib = 1 << 30, 1 << 40
        for total, pct, need in ((100 * gib, 15, 20), (1000 * gib, 15, 150), (20 * tib, 15, 250), (1000 * gib, 10, 100)):
            self.assertEqual(executor.nas_required_free(total, pct), need * gib)
        self.check(1000 * gib, 200 * gib, 50 * gib)
        for args in ((1000 * gib, 200 * gib, 50 * gib + 1), (1000 * gib, 10 * gib, 11 * gib), (0, 0, 0)):
            with self.assertRaisesRegex(ValueError, "NAS"):
                self.check(*args)
        self.check(1000 * gib, 150 * gib, 50 * gib, nas_min_free_pct=10)
        with self.assertRaises(ValueError):  # Policy cannot go below 10 percent.
            self.check(1000 * gib, 149 * gib, 50 * gib, nas_min_free_pct=1)
        with self.assertRaises(ValueError):
            self.check(1000 * gib, 200 * gib, 50 * gib, nas_min_free_pct=20)
        self.check(1000 * gib, 200 * gib, 50 * gib, fs="apfs")
        with self.assertRaisesRegex(ValueError, "目标盘空间不足"):
            self.check(1000 * gib, 50 * gib, 50 * gib, fs="exfat")

    def test_policy_units(self):
        for value, expected in ((None, 15), (0, 10), (5, 10), (0.2, 20), (0.15, 15), (30, 30), (100, 100)):
            alerts = {} if value is None else {"nas_min_free_pct": value}
            with patch.object(executor, "get_safety_policy", return_value={"alerts": alerts}):
                self.assertAlmostEqual(executor.nas_min_free_pct(), expected)

    def test_native_transfer_receives_the_policy(self):
        calls = []

        def transfer(*args, **_):
            calls.append(args)
            raise ValueError("stop")

        with tempfile.TemporaryDirectory(dir=ROOT / "build") as td:
            src = Path(td).resolve() / "a.mov"
            src.write_bytes(b"x")
            with patch.object(executor, "helper_path", return_value="/x"), patch.object(executor, "_check_idle"), \
                    patch.object(executor, "_external", side_effect=lambda *_a, **_k: (Path("/Volumes/N"), fs)), \
                    patch.object(executor, "_transfer", side_effect=transfer), \
                    patch.object(executor, "get_safety_policy", return_value={"alerts": {"nas_min_free_pct": 12.5}}):
                for fs in ("smbfs", "apfs"):
                    self.assertFalse(executor.cmd_offload(str(src), "/Volumes/N", "archive", False, identity(src))["ok"])
        self.assertEqual(calls[0][-2:], ("--min-free-pct", "12.5"))
        self.assertNotIn("--min-free-pct", calls[1])


class NasOnly(unittest.TestCase):
    """A Mac with a share mounted but no local disk still reaches the archive dialog."""
    SIZE = 2_000_000_000

    def setUp(self):
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.check = self.stack.enter_context(patch.object(scan, "check_file"))
        self.stack.enter_context(patch.object(scan, "file_action", return_value="move_external"))
        self.stack.enter_context(patch.object(scan, "evaluate_safety", side_effect=lambda *_: dict(SAFE)))
        self.stack.enter_context(patch.object(scan, "nas_min_free_pct", return_value=15.0))
        self.parent = self.row("item_01", "/Users/Shared/Movies/a.mov")
        self.child = dict(self.row("sub", "/Users/Shared/Movies/a.mov/b.mov"), parent_path=self.parent["path"])

    def row(self, ident, path):
        return dict(id=ident, path=path, display_path=path, is_dir=False, is_package=False, partial=False,
                    identity={"inode": 1}, physical_bytes=self.SIZE, size_human="2 GB", file_count=1, safety=dict(SAFE))

    def share(self, total=1 << 40, avail=600 << 30, **fields):
        return dict(dict(path="/Volumes/Archive", fs_type="smbfs", archive_only=True, write_access_verified=True,
                         total_bytes=total, avail_bytes=avail, used_pct=0.0), **fields)

    def diagnose(self, *shares, disks=()):
        volume = dict(path="/", other_volumes=list(disks), smbfs_targets=list(shares))
        data = scan.build_fallback_diagnosis(volume, [self.parent], "", {"c": self.child}, [], {"issues": []})
        item, = data["items"]
        sub, = item["sub_items"]
        return volume, item, sub

    def test_share_with_room_enables_archive_only_offload(self):
        volume, item, sub = self.diagnose(self.share(path="/Volumes/Full", avail=68 << 30), self.share())
        for row in (item, sub):
            self.assertIs(row["can_offload"], True)
            self.assertEqual((row["recommended_action"], row["recommended_volume"]), ("move_external", "/Volumes/Archive"))
            self.assertIs(row["can_trash"], False)
            self.assertIn("当前仅检测到 NAS 网络盘，仅可核对后归档副本（保留原件，不释放本机空间）", row["why_safe_or_not"])
        self.assertIn("保留原件", scan._answer_item(item, {}, volume, []))
        # A usable local disk still wins. One without room gives way, and the text says so.
        disk = dict(path="/Volumes/Disk", avail_bytes=1 << 40)
        _, item, _ = self.diagnose(self.share(), disks=[disk])
        self.assertEqual(item["recommended_volume"], "/Volumes/Disk")
        self.assertNotIn("NAS", item["why_safe_or_not"])
        _, item, _ = self.diagnose(self.share(), disks=[dict(disk, avail_bytes=1)])
        self.assertEqual(item["recommended_volume"], "/Volumes/Archive")
        self.assertIn("本地外接盘空间不足", item["why_safe_or_not"])
        # File checks keep their veto.
        self.check.side_effect = ValueError("检测到打开的文件句柄")
        self.assertIs(self.diagnose(self.share())[1]["can_offload"], False)

    def test_share_below_red_line_or_unverified_keeps_the_file(self):
        edge = scan_safety.nas_required_free(1 << 40, 15) + self.SIZE
        self.assertTrue(self.diagnose(self.share(avail=edge))[1]["can_offload"])
        for share in (self.share(avail=68 << 30), self.share(avail=edge - 1), self.share(total=0),
                      self.share(fs_type="nfs"), self.share(archive_only=1), self.share(write_access_verified=False),
                      self.share(path="/Volumes/Archive/sub"), self.share(avail="full"), None):
            with self.subTest(share=share):
                volume, item, sub = self.diagnose(share)
                for row in (item, sub):
                    self.assertIs(row["can_offload"], False)
                    self.assertEqual((row["recommended_action"], row["recommended_volume"]), ("keep", ""))
        self.check.reset_mock()
        previous = self.diagnose(self.share())[1]  # The share filled up after the scan.
        self.assertIn("没有核实到可操作条件", scan._answer_item(previous, {}, volume, []))


class Tweaks(unittest.TestCase):
    """The preference store is simulated. The real domain is never touched."""
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(dir=ROOT / "build")
        self.addCleanup(scratch.cleanup)
        self.cache = Path(scratch.name).resolve() / "macpulse"
        self.backup = self.cache / "tweaks_backup.json"
        self.domain, self.calls, self.ignore_writes = {}, [], False
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        for module, name, value in ((executor, "CACHE_DIR", self.cache), (executor, "TWEAKS_BACKUP", self.backup),
                                    (agent_tools, "TWEAKS_BACKUP", self.backup),
                                    (executor.subprocess, "run", self.defaults)):
            self.stack.enter_context(patch.object(module, name, value))

    def defaults(self, args, **_):
        self.assertEqual(args[0], "/usr/bin/defaults")  # No killall, no other tool.
        self.assertEqual(args[2], "com.apple.desktopservices")
        self.calls.append(args[1])
        key, out, rc = "DSDontWriteNetworkStores", b"", 0
        if args[1] == "export":
            out = plistlib.dumps(self.domain)
        elif args[1] == "read":
            rc = 0 if key in self.domain else 1
            out = "1\n" if self.domain.get(key) else "0\n"
        elif args[1] == "delete":
            self.assertEqual(args[3], key)
            del self.domain[key]
        elif args[1] == "write":
            self.assertEqual(args[3], key)
            if not self.ignore_writes:
                self.domain[key] = {"-bool": lambda v: v == "true", "-int": int, "-string": str}[args[4]](args[5])
        else:
            self.fail(args)
        return subprocess.CompletedProcess(args, rc, out, "")

    def test_round_trip_restores_the_exact_original(self):
        for original in ({}, {"DSDontWriteNetworkStores": False}, {"DSDontWriteNetworkStores": 0},
                         {"DSDontWriteNetworkStores": "no", "Other": 3}):
            with self.subTest(original=original):
                self.domain = dict(original)
                result = executor.cmd_apply_fix("ds_dont_write_network_stores", "/")
                self.assertTrue(result["ok"], result)
                self.assertIn("重新登录", result["message"])
                self.assertIs(self.domain["DSDontWriteNetworkStores"], True)
                self.assertEqual(stat.S_IMODE(self.backup.stat().st_mode), 0o600)
                self.assertEqual(agent_tools.network_store_tweak(), "revertible")
                kept = self.backup.read_bytes()
                self.assertTrue(executor.cmd_apply_fix("ds_dont_write_network_stores", "/")["ok"])
                self.assertEqual(self.backup.read_bytes(), kept)  # Applying twice keeps the first original.
                result = executor.cmd_revert_fix("ds_dont_write_network_stores")
                self.assertTrue(result["ok"], result)
                self.assertEqual(self.domain, original)
                self.assertEqual([type(v) for v in self.domain.values()], [type(v) for v in original.values()])
                self.assertFalse(executor.cmd_revert_fix("ds_dont_write_network_stores")["ok"])

    def test_failed_write_keeps_the_first_original(self):
        self.domain = {"DSDontWriteNetworkStores": "no"}
        self.assertTrue(executor.cmd_apply_fix("ds_dont_write_network_stores", "/")["ok"])
        kept = self.backup.read_bytes()
        self.domain = {"DSDontWriteNetworkStores": False}  # Changed by someone else in between.
        self.ignore_writes = True
        with self.assertRaises(ValueError):
            executor.cmd_apply_fix("ds_dont_write_network_stores", "/")
        self.assertEqual(self.backup.read_bytes(), kept)
        self.ignore_writes = False
        self.assertTrue(executor.cmd_revert_fix("ds_dont_write_network_stores")["ok"])
        self.assertEqual(self.domain, {"DSDontWriteNetworkStores": "no"})

    def test_already_enabled_is_not_ours(self):
        self.domain = {"DSDontWriteNetworkStores": True}
        self.assertTrue(executor.cmd_apply_fix("ds_dont_write_network_stores", "/")["ok"])
        self.assertFalse(self.backup.exists())
        self.assertNotIn("write", self.calls)
        self.assertEqual(agent_tools.network_store_tweak(), "on")

    def test_failed_write_and_unsafe_backup(self):
        self.ignore_writes = True
        with self.assertRaises(ValueError):
            executor.cmd_apply_fix("ds_dont_write_network_stores", "/")
        self.assertEqual(json.loads(self.backup.read_text()), {})
        self.ignore_writes = False
        self.backup.chmod(0o644)
        for call in (lambda: executor.cmd_apply_fix("ds_dont_write_network_stores", "/"),
                     lambda: executor.cmd_revert_fix("ds_dont_write_network_stores")):
            with self.assertRaisesRegex(ValueError, "备份"):
                call()
        self.assertEqual(self.domain, {})
        self.assertFalse(executor.cmd_revert_fix("screencapture_location")["ok"])


class Doctor(unittest.TestCase):
    def rows(self, versions=("1",), spotlight="enabled", tweak="off", load=(0, []), items=(), **fields):
        volume = dict(path="/", other_volumes=[], local_snapshots=[], used_pct=10, **fields)
        with ExitStack() as stack:
            for name, value in (("count_chrome_code_sign_clones", 0), ("chrome_framework_versions", list(versions)),
                                ("spotlight_status", spotlight), ("network_store_tweak", tweak),
                                ("render_temp_load", load), ("software_encoders", None),
                                ("accessibility_effects", {"reduce_transparency": None}),
                                ("chrome_local_state", {"background": None, "profiles": {}}),
                                ("recent_trash_files", ([], 0, True))):
                stack.enter_context(patch.object(agent_tools, name, return_value=value))
            return {r["id"]: r for r in agent_tools.run_root_cause_doctor(volume, list(items))}

    def test_rows(self):
        self.assertEqual(self.rows(), {})
        row = self.rows(versions=("1.0", "2.0"))["info_chrome_versions"]
        self.assertIn("Cmd+Q", row["detail"])
        self.assertEqual(row["action_type"], "info")
        row = self.rows(spotlight="abnormal")["info_spotlight"]
        self.assertEqual((row["action_type"], row["fix_id"]), ("open_settings", "spotlight_privacy"))
        self.assertIn("切勿放入工程根目录", row["detail"])
        self.assertEqual(self.rows(spotlight="unknown"), {})
        self.assertIn("info_spotlight", self.rows(load=(30_000_000_000, ["/Volumes/W/tmp"])))
        self.assertEqual(self.rows(load=(1_000, ["/Volumes/W/tmp"])), {})
        self.assertEqual(self.rows(smbfs_targets=[{"path": "/Volumes/N"}])["fix_network_stores"]["fix_id"],
                         "ds_dont_write_network_stores")
        self.assertEqual(self.rows(tweak="on", smbfs_targets=[{"path": "/Volumes/N"}]), {})
        self.assertEqual(self.rows(tweak="revertible")["revert_network_stores"]["action_type"], "revert_fix")

    def test_chrome_versions_ignore_current(self):
        with tempfile.TemporaryDirectory(dir=ROOT / "build") as td:
            root = Path(td)
            for name in ("158.0.1", "159.0.2"):
                (root / name).mkdir()
            (root / "Current").symlink_to("159.0.2")
            (root / "note").touch()
            self.assertEqual(agent_tools.chrome_framework_versions(root), ["158.0.1", "159.0.2"])
            self.assertEqual(agent_tools.chrome_framework_versions(root / "missing"), [])

    def test_spotlight_states(self):
        for rc, text, state in ((0, "/:\n\tIndexing enabled. \n", "enabled"), (0, "/:\n\tIndexing disabled.\n", "abnormal"),
                                (0, "/:\n\tError: unknown indexing state.\n", "abnormal"), (0, "", "unknown"),
                                (0, "/:\n\tIndexing enabled. (read-only)\n", "abnormal"), (1, "", "unknown")):
            with self.subTest(text), patch.object(agent_tools.subprocess, "run", return_value=subprocess.CompletedProcess(
                    [], rc, text, "")) as run:
                self.assertEqual(agent_tools.spotlight_status(), state)
                self.assertEqual(run.call_args[0][0], ["/usr/bin/mdutil", "-s", "/"])  # Read-only.

    def test_render_load_counts_outer_folders_once(self):
        items = [dict(path="/Volumes/W/job/tmp1", physical_bytes=50), dict(path="/Volumes/W/job/tmp1/x", physical_bytes=20),
                 dict(path="/Volumes/W/render_tmp", physical_bytes=70), dict(path="/Volumes/W/final", physical_bytes=900)]
        self.assertEqual(agent_tools.render_temp_load(items), (120, ["/Volumes/W/render_tmp", "/Volumes/W/job/tmp1"]))


class Weekly(Fixture):
    def test_digest_is_read_only_and_complete(self):
        self.put(self.home / "Movies/job/render_tmp/overlay_a_rgba.mov")
        profile = self.tmp / "puppeteer_dev_chrome_profile-w"
        self.put(profile / "x")
        (profile / "SingletonLock").symlink_to(f"h-{dead_pid()}")
        self.age(profile / "SingletonLock", 9 * DAY)
        self.patch(targeted, "PARTITION_MIN_BYTES", 1)
        self.patch(targeted, "INSTALLER_MIN_BYTES", 1)
        db = self.index()
        with closing(sqlite3.connect(db)) as con, con:
            row = con.execute("SELECT dir_id FROM dirs WHERE path=?", (str(self.home / "Movies/job"),)).fetchone()[0]
            con.executemany("INSERT INTO dir_history VALUES(?,?,?)", [(row, 100, 1), (row, 103, 5), (row, 110, 900_000_000)])
        before = sorted(map(str, self.home.rglob("*")))
        self.patch(cockpit, "volume_db", return_value=db)
        self.patch(cockpit, "get_volume_overview",
                   return_value={"msu_prepare_update_snapshots": ["x"], "preboot_bytes": 9_000_000_000})
        real = targeted.render_candidates
        self.patch(targeted, "render_candidates", lambda q, _root: real(q, str(self.home)))
        digest = self.view("weekly")["digest"]
        self.assertEqual((digest["findings"], digest["problems"]), (4, []), digest)
        for token in ("近 7 天", "job", "待安装", "渲染中间层 1 项", "无头 Chrome 目录 1 项", "未改动任何文件"):
            self.assertIn(token, digest["body"])
        self.assertEqual(sorted(map(str, self.home.rglob("*"))), before)
        self.assertLess(len(digest["body"]), 300)

    def test_notification_names_nothing_private(self):
        for path, shown in (("Movies/成片", "成片"), (".claude/skills/客户甲", "某个私有目录"), (".ssh/keys", "某个私有目录"),
                            ("Library/Messages/Attachments", "某个私有目录")):
            self.assertEqual(cockpit.notice_name(str(self.home / path)), shown)
        self.assertNotIn(self.home.name, cockpit.notice_name(f"/Volumes/Disk/{self.home.name}"))
        secret = str(self.home / ".claude/客户甲")
        self.patch(cockpit, "volume_db", side_effect=PermissionError(13, "Permission denied", secret))
        self.patch(cockpit, "get_volume_overview", side_effect=subprocess.TimeoutExpired(["/x", secret], 5))
        text = json.dumps(self.view("weekly"), ensure_ascii=False)
        self.assertNotIn("客户甲", text)
        self.assertNotIn(str(self.home), text)
        self.assertIn("本机命令超时或失败", text)

    def test_missing_index_and_quiet_week(self):
        self.patch(cockpit, "get_volume_overview", return_value={})
        digest = self.view("weekly")["digest"]
        self.assertEqual(digest["findings"], 0)
        self.assertIn("尚无系统盘索引", digest["body"])
        self.patch(cockpit, "volume_db", return_value=self.index())
        self.patch(targeted, "render_candidates", return_value=[])
        self.assertIn("未发现", self.view("weekly")["digest"]["body"])


class CleanupRulesAndReviewedTrash(Fixture):
    def test_electron_updater_xcode_and_jianying_temp_rules(self):
        claude_app = self.apps / "Claude.app"
        claude_app.mkdir(parents=True)
        claude_cache = self.home / "Library/Application Support/Claude/Cache.noindex"
        self.put(claude_cache / "blob.bin", age=4 * DAY, size=8192)
        self.age(claude_cache, 4 * DAY)
        claude_sw = self.home / "Library/Application Support/Claude/Partitions/claude-web/Service Worker/CacheStorage"
        self.put(claude_sw / "sw.bin", age=4 * DAY, size=8192)
        updater = self.home / "Library/Caches/chatcut-desktop-updater"
        self.put(updater / "update.zip", age=5 * DAY, size=8192)
        self.age(updater, 5 * DAY)
        shipit = self.home / "Library/Caches/build.raft.desktop.ShipIt"
        self.put(shipit / "ship.zip", age=5 * DAY, size=8192)
        self.age(shipit, 5 * DAY)
        derived = self.home / "Library/Developer/Xcode/DerivedData/Demo-abc"
        self.put(derived / "out.o", age=10 * DAY, size=8192)
        self.age(derived, 10 * DAY)
        jy_temp = self.home / "Movies/JianyingPro/User Data/Cache/temp"
        self.put(jy_temp / "preview.mp4", age=4 * DAY, size=8192)
        self.age(jy_temp, 4 * DAY)

        self.patch(targeted, "PARTITION_MIN_BYTES", 1)
        self.patch(targeted, "INSTALLER_MIN_BYTES", 1)
        db = self.index()
        with index_query.IndexQuery(db) as q:
            deep_found, storage = targeted.deep_candidates(q)
        deep_paths = {p for p, _ in deep_found}
        self.assertIn(str(claude_cache), deep_paths)
        self.assertIn(str(updater), deep_paths)
        self.assertIn(str(shipit), deep_paths)
        self.assertIn(str(derived), deep_paths)
        self.assertIn(str(jy_temp), deep_paths)
        self.assertIn(str(claude_sw), {p for p, _ in storage})
        self.assertEqual(targeted.find_rule_kind(str(claude_cache)), targeted.DEEP)
        self.assertEqual(targeted.find_rule_kind(str(jy_temp)), targeted.DEEP)
        self.assertIsNone(targeted.find_rule_kind(str(self.home / "Movies/random_dir")))

        rows = {r["path"]: r for r in targeted.review(targeted.DEEP, deep_found, targeted.Evidence())}
        for path in (claude_cache, updater, shipit, derived, jy_temp):
            self.assertTrue(rows[str(path)]["eligible"], (path, rows[str(path)]))

        # Running host blocks Claude cache and names the host app for graceful quit.
        self.rows = [(1, "/sbin/launchd", "/sbin/launchd"),
                     (42, f"{claude_app}/Contents/MacOS/Claude", "Claude")]
        blocked = {r["path"]: r for r in targeted.review(targeted.DEEP, [(str(claude_cache), 8192)], targeted.Evidence())}
        self.assertFalse(blocked[str(claude_cache)]["eligible"])
        self.assertEqual(blocked[str(claude_cache)]["blocked_apps"], [str(claude_app)])

        # Cockpit deep view labels Electron partition storage honestly (not as Chrome).
        self.patch(cockpit, "volume_db", return_value=db)
        deep_view = cockpit.targeted_view(targeted.DEEP, str(self.home))
        sw_rows = [r for r in deep_view["rows"] if r["path"] == str(claude_sw)]
        self.assertEqual(len(sw_rows), 1)
        self.assertIn("Claude", sw_rows[0]["title"])
        self.assertNotIn("Chrome", sw_rows[0]["title"])

    def test_cmd_trash_reviewed_enforces_confirmation_and_safety(self):
        import user_memory
        # Place fixture under /Users/Shared so real scan_safety.evaluate_safety runs unmocked
        # without triggering the workspace's own /coding/ hard-protection rule.
        scratch = tempfile.TemporaryDirectory(prefix="mp-rev-", suffix=".noindex", dir="/Users/Shared")
        self.addCleanup(scratch.cleanup)
        rhome = Path(scratch.name).resolve()
        (rhome / ".Trash").mkdir(mode=0o700)
        (rhome / ".cache/macpulse").mkdir(parents=True, mode=0o700)
        mem_file = rhome / ".config/macpulse/user_memories.json"
        self.patch(user_memory, "MEMORY_PATH", mem_file)
        self.patch(executor, "HOME", rhome)
        self.patch(executor, "CACHE_DIR", rhome / ".cache/macpulse")
        self.patch(executor, "OFFLOAD_LEDGER", rhome / ".cache/macpulse/offload_ledger.json")
        self.patch(executor, "collect_safety_context", lambda: self.ctx)
        self.patch(executor, "require_native_idle", return_value=None)

        target = rhome / "Movies/old_export_v1"
        self.put(target / "clip.mov", age=20 * DAY, size=4096)
        ident = identity(target)

        # 1. Unmarked -> refused
        r1 = executor.cmd_trash_reviewed(str(target), ident)
        self.assertFalse(r1["ok"])
        self.assertIn("确认已废弃", r1["error"])
        self.assertTrue(target.exists())

        # 2. Marked plan_archive -> refused
        user_memory.set_memory(target, user_memory.ARCHIVE, source="user_click", confirmed_by_user=True)
        r2 = executor.cmd_trash_reviewed(str(target), ident)
        self.assertFalse(r2["ok"])
        self.assertIn("确认已废弃", r2["error"])

        # 3. Marked confirmed_obsolete, but contains a keep_long_term child -> refused
        user_memory.set_memory(target, user_memory.OBSOLETE, source="user_click", confirmed_by_user=True)
        user_memory.set_memory(target / "clip.mov", user_memory.KEEP, source="user_click", confirmed_by_user=True)
        r3 = executor.cmd_trash_reviewed(str(target), ident)
        self.assertFalse(r3["ok"])
        self.assertIn("长期有用", r3["error"])
        for rec in user_memory.load_memories():
            if rec["intent"] == user_memory.KEEP:
                user_memory.revoke_memory(rec["id"], confirmed_by_user=True)

        # 4. TOCTOU identity mismatch -> refused
        stale_ident = {**ident, "mtime_ns": ident["mtime_ns"] - 1}
        r4 = executor.cmd_trash_reviewed(str(target), stale_ident)
        self.assertFalse(r4["ok"])
        self.assertIn("变化", r4["error"])

        # 5. Hard-protected directory (launchd service / recovery dir) even if confirmed_obsolete -> strictly refused
        rec_dir = rhome / "MacMini-恢复-测试"
        self.put(rec_dir / "keep.txt", age=20 * DAY, size=4096)
        user_memory.set_memory(rec_dir, user_memory.OBSOLETE, source="user_click", confirmed_by_user=True)
        svc_ctx = {**self.ctx, "launchd_paths": {scan_safety._key(str(rec_dir)): frozenset({"com.example.daemon"})}}
        with patch.object(executor, "collect_safety_context", return_value=svc_ctx):
            r5 = executor.cmd_trash_reviewed(str(rec_dir), identity(rec_dir))
        self.assertFalse(r5["ok"])
        self.assertIn("启动项依赖", r5["error"])
        self.assertTrue(rec_dir.exists())

        # 6. Symlink -> strictly refused
        link = rhome / "Movies/link_old"
        link.symlink_to(target)
        r6 = executor.cmd_trash_reviewed(str(link), identity(link))
        self.assertFalse(r6["ok"])

        # 7. Valid unprotected confirmed_obsolete dir -> atomically moved to same-volume Trash
        res = executor.cmd_trash_reviewed(str(target), ident)
        self.assertTrue(res["ok"], res)
        self.assertEqual(res["kind"], "user_reviewed")
        self.assertIn("废纸篓", res["reclaim"]["message"])
        self.assertFalse(target.exists())
        self.assertTrue(Path(res["trash_path"]).exists())
        self.assertEqual(Path(res["trash_path"]).parent, rhome / ".Trash")


@unittest.skipUnless(HELPERS, "requires a built app")
class Bundled(unittest.TestCase):
    """Real helpers, locks and rename. HOME and its Trash belong to the fixture."""
    def setUp(self):
        self.scanner = Path(HELPERS).resolve().parent / "Resources/scanner"
        scratch = tempfile.TemporaryDirectory(prefix="mp-p3-", suffix=".noindex", dir="/Users/Shared")
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name)
        (self.home / ".cache/macpulse").mkdir(parents=True, mode=0o700)
        (self.home / ".Trash").mkdir(mode=0o700)
        self.profile = Path(tempfile.mkdtemp(prefix="puppeteer_dev_chrome_profile-mptest", dir="/private/tmp"))
        self.addCleanup(shutil.rmtree, self.profile, ignore_errors=True)
        (self.profile / "Default").mkdir()
        (self.profile / "Default/Cookies").write_bytes(b"x" * 9000)
        (self.profile / "SingletonLock").symlink_to(f"h-{dead_pid()}")
        for path in (self.profile / "Default/Cookies", self.profile / "SingletonLock"):
            Fixture.age(path, 3 * DAY)

    def call(self, script, *args, success=True):
        proc = subprocess.run([sys.executable, "-B", self.scanner / script, *args], capture_output=True, timeout=90,
                              env=dict(os.environ, HOME=str(self.home), PYTHONDONTWRITEBYTECODE="1"))
        self.assertEqual(proc.returncode, 0 if success else 1, (proc.stdout, proc.stderr))
        return json.loads(proc.stdout)

    def trash(self, success):
        return self.call("safe_executor.py", "trash-targeted", "--kind", "app_deep_caches", "--source", self.profile,
                         "--identity", json.dumps(identity(self.profile)), success=success)

    def test_open_handle_blocks_then_moves(self):
        with (self.profile / "Default/Cookies").open("rb"):
            self.assertIn("占用", self.trash(False)["error"])
        self.assertTrue(self.profile.is_dir())
        result = self.trash(True)
        self.assertFalse(self.profile.exists())
        self.assertEqual(Path(result["trash_path"]).parent, self.home / ".Trash")
        self.assertEqual((Path(result["trash_path"]) / "Default/Cookies").stat().st_size, 9000)
        print("PASS trash-targeted real mp_locks --tree, open handle blocked, same-volume atomic move")

    def test_views_over_a_real_index(self):
        clip = self.home / "Movies/job/render_tmp/overlay_a_rgba.mov"
        clip.parent.mkdir(parents=True)
        clip.write_bytes(b"x" * 5000)
        Fixture.age(clip, 9 * DAY)
        storage = self.home / "Library/Application Support/Google/Chrome/Default/Service Worker/CacheStorage"
        storage.mkdir(parents=True)
        (storage / "x").write_bytes(b"y" * 5000)
        subprocess.run([Path(HELPERS) / "mp_indexer", "--root", self.home, "--db",
                        self.home / ".cache/macpulse/disk_index.sqlite"], check=True, capture_output=True, timeout=60)
        render = self.call("cockpit.py", "render_intermediates", "--root", self.home)
        self.assertEqual([r["path"] for r in render["rows"]], [str(clip)])
        self.assertIn("共核对 1 项", render["notice"])
        row, = self.call("cockpit.py", "app_deep_caches", "--root", self.home)["rows"]
        self.assertEqual((row["path"], row["can_trash"]), (str(storage), False))
        self.assertEqual(self.call("cockpit.py", "model_duplicates", "--root", self.home)["rows"], [])
        self.assertEqual(self.call("cockpit.py", "stale_installers", "--root", self.home)["rows"], [])


if __name__ == "__main__":
    unittest.main()
