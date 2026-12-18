"""Offline evidence for scanned items: projects, roles, dependencies, space and honest gaps."""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

import copy
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import tempfile
import time
from types import SimpleNamespace
import unicodedata
import unittest
from unittest.mock import patch

SCANNER = Path(__file__).resolve().parents[1] / "scanner"
sys.path.insert(0, str(SCANNER))
import local_context as context
import space_metrics
import user_memory

DAY = 86400
SHA = "a" * 40
CLEAR = {"hard_protected": False, "hard_reason": "", "launchd_refs": [], "symlink_refs": [], "active_procs": []}
SERVICE = "服务、运行环境或应用状态目录，移动可能导致服务中断或数据丢失"
RECOVERY = "恢复目录仍承载 Homebrew、Codex 和后台服务，移动任何子项都可能断开依赖"
# What no text about a protected item may say (MF-08).
FORBIDDEN = re.compile(r"可删|可以删|废弃|建议移动|建议清理|清理后|可释放|没人用|无人使用|放心")


def guarded(reason, **refs):
    return {**CLEAR, "hard_protected": True, "hard_reason": reason, **refs}


class Fixture(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.tmp = Path(folder.name).resolve()
        self.memory = self.tmp / "config/user_context_memory.json"
        self.work = self.tmp / "work"
        self.work.mkdir()

    def file(self, rel, data=b"x", days=0.0):
        path = self.work / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        stamp = time.time() - days * DAY
        os.utime(path, (stamp, stamp))
        return path

    def repo(self, rel, days=3.0, branch="main", message="commit: 改好了", index_days=None, reflog=True, packed=False):
        git = self.work / rel / ".git"
        stamp = int(time.time() - days * DAY)
        self.file(f"{rel}/.git/HEAD", f"ref: refs/heads/{branch}\n".encode())
        if reflog:
            lines = [f"{'0' * 40} {SHA} 某人 <a@b.cn> {stamp - 90 * DAY} +0800\tcommit (initial): 开始",
                     f"{SHA} {SHA} 某人 <a@b.cn> {stamp} +0800\t{message}"]
            self.file(f"{rel}/.git/logs/HEAD", ("\n".join(lines) + "\n").encode())
        if packed:
            self.file(f"{rel}/.git/packed-refs", f"# pack-refs\n{SHA} refs/heads/{branch}\n".encode(), days)
        else:
            self.file(f"{rel}/.git/refs/heads/{branch}", SHA.encode(), days)
        self.file(f"{rel}/.git/index", b"DIRC", days if index_days is None else index_days)
        return git.parent

    def item(self, path, number=1, **fields):
        path = str(path)
        return {"id": f"item_{number:02d}", "path": path, "display_path": path, "is_dir": os.path.isdir(path),
                "partial": False, "physical_bytes": 5_000_000_000, "size_human": "5.00 GB", "newest_age_days": 60,
                "safety": dict(CLEAR), "recommended_action": "keep", "can_trash": False, "can_offload": False, **fields}

    def scan(self, *items, **options):
        options = {"memory_path": self.memory, "budget_sec": 20, **options}
        out = context.enrich_scan_items(list(items), **options)
        self.check_contract(out)
        return out

    def one(self, path, **fields):
        options = {k: fields.pop(k) for k in ("growth_rows", "model_groups", "budget_sec") if k in fields}
        return self.scan(self.item(path, **fields), **options)["items"][0]

    def check_contract(self, out):
        """Holds for every result of every test."""
        json.dumps(out, allow_nan=False)
        ids = [e["id"] for row in out["items"] for e in row["evidence"]]
        self.assertEqual(len(ids), len(set(ids)))
        for row in out["items"]:
            self.assertEqual(set(row["dimensions"]), set(context.DIMENSIONS))
            for name, value in row["dimensions"].items():
                self.assertIn(value, context.DIMENSIONS[name])
            self.assertIn(row["offline_badge"], context.BADGES.values())
            self.assertEqual(set(row["offline_coverage"]), {"complete", "reason", "depth_limited"})
            self.assertEqual(row["offline_coverage"]["complete"], not row["offline_coverage"]["reason"])
            for e in row["evidence"]:
                self.assertEqual(set(e), {"id", "kind", "source", "trust_level", "summary", "collected_at", "is_counter"})
                self.assertTrue(e["id"].startswith("ev_") and e["summary"] and type(e["is_counter"]) is bool)
                self.assertIn(e["trust_level"], ("high", "medium", "low"))
                self.assertTrue(e["collected_at"].endswith("+08:00"))
            text = row["offline_insight"]
            self.assertTrue(text.endswith("。") and "。。" not in text and "，，" not in text and "None" not in text, text)
            if row["dimensions"]["action_permission"] == "forbidden":
                self.assertIsNone(FORBIDDEN.search(row["offline_badge"] + text), text)
                self.assertNotEqual(row["dimensions"]["recoverability"], "regenerable")
                self.assertNotEqual(row["offline_badge"], context.BADGES["regenerable"])

    def evidence(self, row, kind):
        return [e for e in row["evidence"] if e["kind"] == kind]

    def summary(self, row, kind):
        found = self.evidence(row, kind)
        self.assertTrue(found, (kind, [e["kind"] for e in row["evidence"]]))
        return found[0]["summary"]


class Git(Fixture):
    def test_activity_classes(self):
        for days, activity in ((0, "active_7d"), (7, "active_7d"), (8, "recent_30d"), (30, "recent_30d"),
                               (31, "quiet_90d"), (90, "quiet_90d"), (91, "dormant_90d")):
            with self.subTest(days=days):
                found = context.read_git_activity(str(self.repo(f"r{days}", days + .01, branch="feat/片头")))
                self.assertEqual((found["activity"], found["last_commit_days"]), (activity, days))
                self.assertEqual((found["branch"], found["commit_time_source"]), ("feat/片头", "reflog"))

    def test_checkout_is_activity_but_no_commit(self):
        root = self.repo("r", 5, message="checkout: moving from a to main")
        found = context.read_git_activity(str(root))
        self.assertEqual((found["last_commit_days"], found["last_activity_days"]), (95, 5))

    def test_staged_work_counts(self):
        found = context.read_git_activity(str(self.repo("r", 200, index_days=2)))
        self.assertEqual((found["activity"], found["last_commit_days"], found["index_days"]), ("active_7d", 200, 2))

    def test_without_a_reflog(self):
        found = context.read_git_activity(str(self.repo("loose", 12, reflog=False)))
        self.assertEqual((found["last_commit_days"], found["commit_time_source"]), (12, "ref_mtime"))
        found = context.read_git_activity(str(self.repo("packed", 12, reflog=False, packed=True)))
        self.assertEqual((found["has_commits"], found["last_commit_days"]), (True, None))  # Packing is no commit.
        found = context.read_git_activity(str(self.repo("unborn", 12, reflog=False, packed=True, branch="a")))
        self.file("unborn/.git/HEAD", b"ref: refs/heads/b\n")
        self.assertFalse(context.read_git_activity(str(self.work / "unborn"))["has_commits"])

    def test_detached_worktree_and_damaged(self):
        self.repo("main", 3)
        self.file("main/.git/worktrees/wt/HEAD", SHA.encode())
        self.file("main/.git/worktrees/wt/commondir", b"../..\n")
        self.file("wt/.git", f"gitdir: {self.work}/main/.git/worktrees/wt\n".encode())
        found = context.read_git_activity(str(self.work / "wt"))
        self.assertEqual((found["detached"], found["branch"]), (True, ""))
        for name, head in (("empty", b""), ("text", b"hello"), ("binary", b"\xff" * 5000)):
            self.file(f"{name}/.git/HEAD", head)
            self.assertIsNone(context.read_git_activity(str(self.work / name)), name)
        self.file("escape/.git/refs/heads/x")
        self.file("escape/secret", days=4)
        self.file("escape/.git/HEAD", b"ref: refs/heads/../../../secret\n")
        self.assertIsNone(context.read_git_activity(str(self.work / "escape"))["last_commit_days"])
        self.file("future/.git/HEAD", b"ref: refs/heads/main\n")
        self.file("future/.git/index", b"", days=-400)
        self.assertEqual(context.read_git_activity(str(self.work / "future"))["activity"], "unknown")

    @unittest.skipUnless(shutil.which("git"), "needs git")
    def test_agrees_with_git_itself(self):
        root = self.work / "real"
        env = {**os.environ, "HOME": str(self.tmp), "GIT_CONFIG_NOSYSTEM": "1",
               "GIT_AUTHOR_DATE": f"{int(time.time()) - 40 * DAY} +0000",
               "GIT_COMMITTER_DATE": f"{int(time.time()) - 40 * DAY} +0000"}

        def git(*args):
            subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.com", *args], cwd=root, env=env,
                           check=True, capture_output=True, timeout=30)
        root.mkdir()
        git("init", "-q", "-b", "trunk")
        self.file("real/a", b"1")
        git("add", "a")
        git("commit", "-q", "-m", "x")
        found = context.read_git_activity(str(root))
        self.assertEqual((found["branch"], found["last_commit_days"], found["activity"]), ("trunk", 40, "active_7d"))
        git("pack-refs", "--all")
        self.assertTrue(context.read_git_activity(str(root))["has_commits"])

    def test_item_becomes_an_active_project(self):
        root = self.repo("中台", 2, branch="release")
        row = self.one(root, newest_age_days=2)
        self.assertEqual(row["offline_badge"], "活跃工程")
        self.assertIn("「中台」在 release 分支，最近提交是2 天前", row["offline_insight"])
        self.assertEqual(row["dimensions"]["usage_state"], "active")
        self.assertEqual(row["dimensions"]["project_stage"], "in_production")
        self.assertEqual(row["dimensions"]["recoverability"], "unknown")
        self.assertTrue(self.evidence(row, "git_activity")[0]["is_counter"])

    def test_folder_inside_a_repository(self):
        self.repo("app", 1)
        self.file("app/assets/big/a.bin")
        row = self.one(self.work / "app/assets/big")
        self.assertIn("位于Git 工程「app」", self.summary(row, "git_parent"))
        self.assertEqual(row["offline_badge"], "活跃工程")

    def test_dormant_repository_is_not_called_useless(self):
        row = self.one(self.repo("old", 400), newest_age_days=400)
        self.assertEqual((row["offline_badge"], row["dimensions"]["usage_state"]), ("长期静默·待核实", "dormant"))
        self.assertIn("请保留核实", row["offline_insight"])

    def test_messages_authors_and_secrets_stay_private(self):
        root = self.repo("r", 1, message="commit: 客户甲的秘密方案", branch="fix/sk-abcdefghijk123")
        text = json.dumps(self.scan(self.item(root)), ensure_ascii=False)
        for private in ("秘密方案", "a@b.cn", "某人", "sk-abcdefghijk123"):
            self.assertNotIn(private, text)


class Creative(Fixture):
    def draft(self, rel, days=10, cache=True):
        self.file(f"{rel}/draft_content.json", b'{"id":1}', days)
        if cache:
            self.file(f"{rel}/Resources/proxy/p.mp4", days=days)
        return self.work / rel

    def test_jianying_library_below_movies(self):
        base = "Movies/JianyingPro/User Data/Projects/com.lveditor.draft"
        self.draft(f"{base}/10月27日", 12)
        self.draft(f"{base}/广告片头", 4, cache=False)
        self.file(f"{base}/空草稿/draft_content.json", b"")
        row = self.one(self.work / "Movies")
        self.assertEqual((row["offline_badge"], row["dimensions"]["content_role"]), ("创作母版/工程", "source_material"))
        self.assertEqual(self.summary(row, "creative_project"), "有 2 个剪映草稿，最近改动的是「广告片头」，4 天前")
        self.assertIn("草稿预合成缓存", self.summary(row, "inner_layers"))
        self.assertEqual((row["dimensions"]["usage_state"], row["dimensions"]["project_stage"]), ("active", "in_production"))
        self.assertEqual(row["dimensions"]["recoverability"], "unknown")

    def test_draft_content_is_never_opened(self):
        self.draft("d")
        real = os.open

        def guard(path, *args, **kwargs):
            self.assertNotIn("draft_", os.fspath(path) if not isinstance(path, int) else "")
            return real(path, *args, **kwargs)
        with patch.object(context.os, "open", side_effect=guard):
            self.assertTrue(self.evidence(self.one(self.work / "d"), "creative_project"))

    def test_folder_inside_a_draft(self):
        self.draft("某草稿")
        row = self.one(self.work / "某草稿/Resources")
        self.assertIn("某草稿", self.summary(row, "creative_parent"))
        self.assertEqual(row["offline_badge"], "创作母版/工程")

    def test_other_editors(self):
        for name, tool in (("a.aep", "After Effects"), ("b.prproj", "Premiere"), ("c.blend", "Blender"),
                           ("d.fcpxml", "FCP"), ("e.jypack", "剪映")):
            with self.subTest(name=name):
                self.file(f"{tool}/工程/{name}", days=9)
                row = self.one(self.work / tool)
                self.assertRegex(self.summary(row, "creative_project"), f"{tool}.*「{re.escape(name)}」，9 天前")
                row = self.one(self.work / tool / "工程" / name)  # The same file as an item of its own.
                self.assertEqual(row["offline_badge"], "创作母版/工程")

    def test_final_cut_library_keeps_its_media_apart(self):
        self.file("片库.fcpbundle/CurrentVersion.plist", days=20)
        self.file("片库.fcpbundle/事件/Render Files/r.mov", days=20)
        self.file("片库.fcpbundle/事件/Transcoded Media/Proxy Media/p.mov", days=20)
        self.file("片库.fcpbundle/事件/Original Media/raw.mov", days=20)
        row = self.one(self.work)
        self.assertIn("FCP 工程", self.summary(row, "creative_project"))
        layers = self.summary(row, "inner_layers")
        self.assertIn("Render Files", layers)
        self.assertNotIn("Original Media", layers)
        self.assertIn("Original Media", self.summary(row, "source_material"))

    def test_master_and_intermediate_layers(self):
        self.file("项目/工程.aep", days=50)
        self.file("项目/成片/正片_v3.mov", days=50)
        self.file("项目/输出/宣传_终版.mp4", days=50)
        self.file("项目/overlay_chunks/0001.mov", days=50)
        self.file("项目/render_tmp/a.mov", days=50)
        row = self.one(self.work / "项目", newest_age_days=50)
        self.assertEqual((row["dimensions"]["content_role"], row["dimensions"]["project_stage"]), ("master", "delivered"))
        self.assertIn("成片", self.summary(row, "master"))
        self.assertIn("宣传_终版.mp4", self.summary(row, "master"))
        layers = self.summary(row, "inner_layers")
        self.assertTrue("overlay_chunks" in layers and "render_tmp" in layers)
        self.assertFalse(self.evidence(row, "inner_layers")[0]["is_counter"])
        self.assertEqual(row["dimensions"]["recoverability"], "unknown")

        chunks = self.one(self.work / "项目/overlay_chunks", newest_age_days=50)
        self.assertEqual((chunks["offline_badge"], chunks["dimensions"]["content_role"]), ("可再生缓存候选", "derivative"))
        self.assertEqual(chunks["dimensions"]["recoverability"], "regenerable")
        self.assertIn("确认源工程还在", chunks["offline_insight"])

    def test_complete_layer_outranks_its_folder(self):
        self.file("render_tmp/x_full_rgba.mov")
        row = self.one(self.work / "render_tmp")
        self.assertEqual((row["dimensions"]["content_role"], row["dimensions"]["recoverability"]), ("master", "unknown"))
        self.assertEqual(row["offline_badge"], "创作母版/工程")

    def test_proxy_in_source_code_is_no_media(self):
        self.repo("gateway")
        self.file("gateway/src/proxy/server.py")
        self.file("gateway/src/cache/store.py")
        row = self.one(self.work / "gateway")
        self.assertFalse(self.evidence(row, "inner_layers") or self.evidence(row, "inner_caches"))
        self.file("shoot/proxy/a.mov")
        self.assertIn("代理媒体", self.summary(self.one(self.work / "shoot"), "inner_layers"))

    def test_names_need_whole_words(self):
        self.file("a/finally.mov")
        self.file("a/mastering-notes.mp4")
        self.file("a/交付说明.txt")
        self.assertFalse(self.evidence(self.one(self.work / "a"), "master"))

    def test_largest_files_reach_below_the_survey(self):
        (self.work / "备份").mkdir()
        files = [{"name": "a/b/c/d/e/锁链 成片精剪.mov", "bytes": 9, "age_days": 200},
                 {"name": "a/b/c/d/e/片头.prproj", "bytes": 9, "age_days": 180}, {"name": ".ssh/final.mov"}, None]
        row = self.one(self.work / "备份", largest_files=files, newest_age_days=0)
        self.assertIn("…/e/锁链 成片精剪.mov", self.summary(row, "master"))
        self.assertNotIn(".ssh", json.dumps(row["evidence"]))
        # A fresh copy makes the folder active. The project in it stays delivered.
        self.assertEqual((row["dimensions"]["usage_state"], row["dimensions"]["project_stage"]), ("active", "delivered"))


class Counterproof(Fixture):
    def test_recovery_folder_explains_itself(self):
        root = self.work / "MacMini-恢复-20261101"
        self.file("MacMini-恢复-20261101/工具缓存/pip/a.whl", days=300)
        self.file("MacMini-恢复-20261101/工具/homebrew/bin/brew", days=300)
        safety = guarded(RECOVERY + "；启动项依赖 com.demo.hub、com.demo.bot；软链指向此处 /opt/homebrew；进程正在使用或引用该路径",
                         launchd_refs=["com.demo.hub", "com.demo.bot"], symlink_refs=["/opt/homebrew"], active_procs=["node"])
        cache = str(root / "工具缓存")
        row = self.one(root, newest_age_days=300, safety=safety,
                       sub_items=[{"path": cache, "size_human": "8.20 GB"}])
        self.assertEqual(row["offline_badge"], "核心依赖·建议保留")
        for words in ("300 天没有新写入", "恢复目录", "Homebrew", "com.demo.hub", "/opt/homebrew", "node", "请整体保留",
                      "「工具缓存（8.20 GB）」可以单独审阅"):
            self.assertIn(words, row["offline_insight"])
        for kind in ("recovery", "launchd", "symlink", "process"):
            found = self.evidence(row, kind)
            self.assertEqual([(len(found), e["is_counter"], e["trust_level"]) for e in found], [(1, True, "high")])
        dims = row["dimensions"]
        self.assertEqual((dims["action_permission"], dims["content_role"], dims["usage_state"]),
                         ("forbidden", "runtime_dependency", "active"))

    def test_recovery_path_needs_no_prior_check(self):
        row = self.one("/Volumes/没有这块盘/MacMini-恢复-20250101/工具", safety=None, is_dir=True)
        self.assertEqual((row["offline_badge"], row["dimensions"]["action_permission"]), ("核心依赖·建议保留", "forbidden"))

    def test_each_dependency_alone(self):
        path = self.file("data/a.bin").parent
        for refs, words in (({"launchd_refs": ["com.demo.x"]}, "启动项 com.demo.x"),
                            ({"symlink_refs": ["~/Downloads", "~/Downloads"]}, "软链 ~/Downloads 指向这里")):
            with self.subTest(refs=refs):
                row = self.one(path, newest_age_days=400, safety=guarded("启动项依赖 x；软链指向此处 y", **refs))
                self.assertEqual(row["offline_badge"], "核心依赖·建议保留")
                self.assertEqual(row["dimensions"]["usage_state"], "recently_referenced")
                self.assertIn(words, row["offline_insight"])
        row = self.one(path, safety=guarded("进程正在使用或引用该路径", active_procs=["ffmpeg"]))
        self.assertEqual((row["offline_badge"], row["dimensions"]["usage_state"]), ("正在使用·请保留", "active"))

    def test_application_data_and_system_folders_by_name(self):
        home = context.scan_safety.HOME_STR
        with patch.object(context, "_survey", side_effect=lambda *a: context._Survey()):
            for path, reason, words, badge in (
                    (f"{home}/Library/Application Support/Claude", SERVICE, "「Claude」的应用数据", "核心依赖·建议保留"),
                    (f"{home}/Library/Caches/demo-api", SERVICE, "但保护规则把它算作运行环境", "核心依赖·建议保留"),
                    ("/Applications/iMovie.app", "封装包或用户应用目录，禁止删除或外移；系统、应用或用户资料根目录",
                     "已安装的应用「iMovie」", "系统与应用·请保留"),
                    ("/System/Library/AssetsV2", "系统、应用或用户资料根目录", "macOS 自带的系统文件", "系统与应用·请保留")):
                with self.subTest(path=path):
                    row = self.one(path, newest_age_days=300, is_dir=True, safety=guarded(reason))
                    self.assertIn(words, row["offline_insight"])
                    self.assertEqual(row["offline_badge"], badge)

    def test_old_application_is_not_called_dormant(self):
        row = self.one("/Applications/Demo.app", newest_age_days=303, is_dir=True,
                       safety=guarded("系统、应用或用户资料根目录"))
        self.assertEqual(row["dimensions"]["usage_state"], "unknown")  # Only updates write there.

    def test_protection_silences_every_cleanup_hint(self):
        self.file("overlay_chunks/a.mov")
        for reason in (SERVICE, "工程与后台任务工作区", "目录含受保护的工程「x.aep」，禁止整目录外移", "未知的新规则"):
            with self.subTest(reason=reason):
                row = self.one(self.work / "overlay_chunks", newest_age_days=400, safety=guarded(reason), can_trash=True,
                               recommended_action="trash")
                self.assertEqual(row["dimensions"]["action_permission"], "forbidden")
                self.assertIn("请", row["offline_insight"])

    def test_workspace_protection_still_shows_the_project(self):
        row = self.one(self.repo("中台", 1), safety=guarded("工程与后台任务工作区"))
        self.assertEqual((row["offline_badge"], row["dimensions"]["action_permission"]), ("活跃工程", "forbidden"))

    def test_missing_safety_check_fails_closed(self):
        path = self.file("a/b").parent
        for safety in (None, {}, "ok", {"hard_protected": None}):
            row = self.one(path, safety=safety, can_trash=True, recommended_action="trash")
            self.assertEqual(row["dimensions"]["action_permission"], "view_only")


class Dimensions(Fixture):
    def test_names_and_values_of_the_six_dimensions(self):
        self.assertEqual({k: tuple(v.values()) for k, v in context.DIMENSIONS.items()}, {
            "usage_state": ("活跃", "近期引用", "长期静默", "未知"),
            "project_stage": ("制作中", "交付中", "已交付", "已归档", "未知"),
            "content_role": ("原始素材", "母版", "衍生物", "缓存", "运行依赖", "未知"),
            "recoverability": ("唯一副本", "已验证副本", "可再生成", "未知"),
            "user_intent": ("长期保留", "准备归档", "明确废弃", "未标记"),
            "action_permission": ("禁止", "仅查看", "可核验归档", "允许特定操作")})

    def test_dimensions_are_independent(self):
        # Delivered, long silent, and still the master the user wants to keep.
        self.file("交付项目/a.prproj", days=200)
        self.file("交付项目/成片/a.mov", days=200)
        path = self.work / "交付项目"
        user_memory.set_memory(path, "keep_long_term", source="user_click", confirmed_by_user=True, memory_path=self.memory)
        self.assertEqual(self.one(path, newest_age_days=200)["dimensions"], {
            "usage_state": "dormant", "project_stage": "delivered", "content_role": "master",
            "recoverability": "unknown", "user_intent": "keep_long_term", "action_permission": "forbidden"})
        # An active project whose inner cache can be made again.
        self.file("进行中/a.aep", days=1)
        self.file("进行中/render_tmp/x.mov", days=1)
        dims = self.one(self.work / "进行中/render_tmp", newest_age_days=1)["dimensions"]
        self.assertEqual((dims["usage_state"], dims["recoverability"]), ("active", "regenerable"))

    def test_archived_is_a_stage_and_needs_quiet(self):
        for days, stage in ((200, "archived"), (2, "unknown")):
            self.file(f"已归档{days}/a.aep", days=days)
            self.assertEqual(self.one(self.work / f"已归档{days}", newest_age_days=days)["dimensions"]["project_stage"], stage)

    def test_permission_repeats_the_scan_or_narrows_it(self):
        path = self.file("视频/a.bin").parent
        offload = dict(can_offload=True, recommended_action="move_external")
        trash = dict(can_trash=True, recommended_action="trash")
        for fields, permission in ((offload, "verifiable_archive"), (trash, "specific_action"), ({}, "view_only"),
                                   ({**offload, "newest_age_days": 1}, "view_only"), ({**trash, "partial": True}, "view_only"),
                                   (dict(can_trash=True), "view_only"), (dict(recommended_action="trash"), "view_only")):
            with self.subTest(fields=fields):
                self.assertEqual(self.one(path, **fields)["dimensions"]["action_permission"], permission)
        self.file("视频/工程.prproj", days=60)
        self.assertEqual(self.one(path, **offload)["dimensions"]["action_permission"], "view_only")

    def test_no_evidence_is_said_plainly(self):
        path = self.file("杂项/a.bin").parent
        row = self.one(path, newest_age_days=60)
        self.assertEqual((row["offline_badge"], row["offline_insight"]), ("待核实", context.NO_EVIDENCE))
        self.assertFalse([e for e in row["evidence"] if e["kind"] != "location"])
        row = self.one(path, newest_age_days=210)
        self.assertEqual((row["offline_badge"], row["dimensions"]["usage_state"]), ("长期静默·待核实", "dormant"))
        self.assertIn("210 天没有新写入", row["offline_insight"])
        row = self.one(path, newest_age_days=210, partial=True)  # A part of the files cannot prove silence.
        self.assertEqual(row["dimensions"]["usage_state"], "unknown")

    def test_system_cache_folder_is_only_a_candidate(self):
        path = self.file("Library/Caches/Demo/Default/Cache/x").parents[2]
        row = self.one(path)
        self.assertEqual((row["offline_badge"], row["dimensions"]["content_role"]), ("可再生缓存候选", "cache"))
        self.assertEqual((row["dimensions"]["recoverability"], row["dimensions"]["action_permission"]), ("unknown", "view_only"))
        self.assertIn("核对占用", row["offline_insight"])


class Relations(Fixture):
    def mark(self, path, intent):
        return user_memory.set_memory(path, intent, source="user_click", confirmed_by_user=True, memory_path=self.memory)

    def test_kept_parent_and_child(self):
        path = self.file("片库/素材/a.bin").parents[1]
        self.mark(path, "keep_long_term")
        for target in (path, path / "素材"):
            row = self.one(target, can_trash=True, recommended_action="trash")
            self.assertEqual((row["offline_badge"], row["dimensions"]["user_intent"], row["dimensions"]["action_permission"]),
                             ("你已标记·长期保留", "keep_long_term", "forbidden"))
        row = self.one(self.work, can_offload=True, recommended_action="move_external")
        self.assertEqual((row["dimensions"]["user_intent"], row["dimensions"]["action_permission"]), ("unmarked", "forbidden"))
        self.assertIn("里面有你标记为长期保留的", row["offline_insight"])

    def test_obsolete_mark_adds_no_permission_and_yields_to_new_writes(self):
        path = self.file("旧实验/a.bin").parent
        self.mark(path, "confirmed_obsolete")
        stored = self.memory.read_bytes()
        row = self.one(path)
        self.assertEqual((row["dimensions"]["user_intent"], row["dimensions"]["action_permission"]),
                         ("confirmed_obsolete", "view_only"))
        self.assertIn("重新核对", row["offline_insight"])
        self.assertEqual(self.one(path / "a.bin")["dimensions"]["user_intent"], "unmarked")
        row = self.one(path, safety=guarded(SERVICE))
        self.assertEqual((row["offline_badge"], row["dimensions"]["action_permission"]), ("核心依赖·建议保留", "forbidden"))
        self.file("旧实验/new.bin")
        out = self.scan(self.item(path))
        self.assertEqual(out["items"][0]["dimensions"]["user_intent"], "unmarked")
        self.assertTrue(self.evidence(out["items"][0], "memory_void")[0]["is_counter"])
        self.assertEqual(len(out["offline_profile"]["memory"]["needs_reconfirm_ids"]), 1)
        self.assertEqual(self.memory.read_bytes(), stored)  # Scanning never writes to the marks.

    def test_unreadable_marks_are_not_taken_for_none(self):
        path = self.file("a/b").parent
        self.mark(path, "keep_long_term")
        self.memory.chmod(0o644)
        out = self.scan(self.item(path, can_trash=True, recommended_action="trash"))
        self.assertEqual(out["offline_profile"]["memory"]["status"], "unreadable")
        self.assertEqual(out["items"][0]["dimensions"]["action_permission"], "view_only")
        self.assertTrue(self.evidence(out["items"][0], "memory_unreadable"))

    def test_protection_set_in_the_app(self):
        path = self.file("a/b").parent
        row = self.one(path, safety=guarded("已由你设为保护 ~/a"))
        self.assertEqual((row["offline_badge"], row["dimensions"]["user_intent"]), ("你已标记·长期保留", "keep_long_term"))
        row = self.one(path, safety=guarded("内含你设为保护的 ~/a/b"))
        self.assertEqual((row["offline_badge"], row["dimensions"]["user_intent"]), ("受保护·请保留", "unmarked"))

    def test_growth(self):
        path = self.file("a/sub/x").parents[1]
        rows = [{"path": str(path / "sub"), "delta": 12_300_000_000, "subtree_bytes": 1, "previous_bytes": 0},
                {"path": str(path), "delta": 4_000_000}, {"path": str(self.work), "delta": 99_000_000_000},
                {"path": str(path) + "x", "delta": 88_000_000_000}, {"path": 3}, None]
        row = self.one(path, growth_rows=rows)
        self.assertEqual(self.summary(row, "growth"), "两次索引记录之间，其中的「sub」增长了 12.3 GB")
        self.assertIn("12.3 GB", row["offline_insight"])

    def test_model_references(self):
        path = self.file("hub/models--Qwen--Demo/blobs/x").parents[1]
        member = {"path": str(path), "name": "Qwen/Demo", "code_complete": True, "sharing": None,
                  "code_refs": [("中台/run.py", 12, "Qwen/Demo"), ("a.py", 3, "Qwen/Demo")]}
        row = self.one(path, newest_age_days=120, model_groups=[{"members": [member]}])
        self.assertEqual((row["offline_badge"], row["dimensions"]["usage_state"], row["dimensions"]["content_role"]),
                         ("模型有引用·建议保留", "recently_referenced", "runtime_dependency"))
        self.assertIn("2 处引用，如 中台/run.py", row["offline_insight"])
        shared = {**member, "code_refs": [], "sharing": {"is_shared_blob_host": True}}
        self.assertEqual(self.one(path, model_groups=[{"members": [shared]}])["offline_badge"], "核心依赖·建议保留")
        row = self.one(path, model_groups=[{"members": [{**member, "code_refs": [], "code_complete": False}]}])
        none = self.evidence(row, "model_no_ref")[0]
        self.assertIn("不代表没有依赖", none["summary"])
        self.assertEqual((none["trust_level"], none["is_counter"]), ("low", False))


class SpaceMetrics(Fixture):
    ITEM = {"physical_bytes": 10_000_000_000, "logical_bytes": 12_000_000_000}

    def test_actions_that_release_nothing_yet(self):
        for action, words in (("keep", "保留原件"), ("trash", "清空废纸篓后释放"), ("archive", "保留原件不释放本机空间"),
                              ("move_external", "清空废纸篓后释放"), ("format_disk", "未识别")):
            for shared in (None, 0, 10**9):
                got = space_metrics.build_space_metrics(self.ITEM, action, shared_bytes=shared)
                self.assertEqual(got["immediate_reclaim_bytes"], 0, action)
                self.assertIn(words, got["immediate_reclaim_note"])
                self.assertIn("可立即释放 0 B", got["summary_text"])

    def test_exclusive_space_only_when_verified(self):
        got = space_metrics.build_space_metrics(self.ITEM)
        self.assertEqual((got["logical_bytes"], got["allocated_bytes"], got["exclusive_bytes_est"], got["measured_delta_bytes"]),
                         (12_000_000_000, 10_000_000_000, None, None))
        self.assertIn("独占空间尚未核实", got["summary_text"])
        for shared, exclusive in ((0, 10**10), (4 * 10**9, 6 * 10**9), (10**12, 0), (-1, None), (True, None), ("5", None)):
            got = space_metrics.build_space_metrics(self.ITEM, "delete", shared_bytes=shared)
            self.assertEqual((got["exclusive_bytes_est"], got["immediate_reclaim_bytes"]), (exclusive, exclusive), shared)
        got = space_metrics.build_space_metrics({**self.ITEM, "partial": True}, "delete", shared_bytes=0)
        self.assertEqual((got["exclusive_bytes_est"], got["immediate_reclaim_bytes"]), (None, None))
        self.assertIn("至少 10.0 GB", got["summary_text"])

    def test_measured_change(self):
        got = space_metrics.build_space_metrics(self.ITEM, "trash", measured_delta=-5_000_000)
        self.assertEqual((got["measured_delta_bytes"], got["immediate_reclaim_bytes"]), (-5_000_000, 0))
        self.assertIn("减少 5 MB", got["summary_text"])
        self.assertIsNone(space_metrics.build_space_metrics(self.ITEM, measured_delta=True)["measured_delta_bytes"])

    def test_unknown_size_is_not_zero(self):
        got = space_metrics.build_space_metrics({})
        self.assertEqual((got["allocated_bytes"], got["logical_bytes"]), (None, None))
        self.assertIn("占用大小未知", got["summary_text"])

    def test_in_a_scan(self):
        path = self.file("a.bin", b"x" * 5000)
        row = self.one(path, physical_bytes=8192, can_trash=True, recommended_action="trash")["space_metrics"]
        self.assertEqual((row["action"], row["logical_bytes"], row["allocated_bytes"], row["immediate_reclaim_bytes"]),
                         ("trash", 5000, 8192, 0))
        mounts = [("/volumes/nas", False), ("/volumes/disk", True), ("/", True)]
        with patch.object(context, "_mounts", return_value=mounts):
            for target, action in (("/Volumes/NAS", "archive"), ("/Volumes/Disk", "move_external")):
                row = self.one(path, recommended_action="move_external", recommended_volume=target)["space_metrics"]
                self.assertEqual((row["action"], row["immediate_reclaim_bytes"]), (action, 0))


class Boundaries(Fixture):
    def test_no_network_no_process_and_input_untouched(self):
        self.repo("r")
        items = [self.item(self.work / "r")]
        before = copy.deepcopy(items)
        with patch.object(socket, "socket", side_effect=AssertionError("network")), \
                patch.object(subprocess, "Popen", side_effect=AssertionError("process")):
            self.scan(*items)
        self.assertEqual(items, before)
        self.assertFalse(self.memory.parent.exists())

    def test_private_folders_are_not_listed(self):
        self.file("home/.claude/projects/chat.jsonl")
        self.file("home/.codex/sessions/a/b.jsonl")
        self.file("home/Library/Messages/Archive/chat.db")
        self.file("home/credentials/a.aep")
        self.file("home/doc/a")
        listed, real = [], os.scandir

        def spy(path):
            listed.append(os.fspath(path))
            return real(path)
        with patch.object(context.os, "scandir", side_effect=spy):
            self.one(self.work / "home")
            row = self.one(self.work / "home/.codex/sessions")
        self.assertTrue(any(p.endswith("/doc") for p in listed))
        self.assertFalse([p for p in listed if re.search(r"\.claude|\.codex|Messages|credentials", p)])
        self.assertEqual(row["offline_coverage"]["reason"], "private_folder")

    def test_links_are_not_followed(self):
        self.file("outside/b.aep")
        self.file("a/x")
        (self.work / "a/loop").symlink_to(self.work / "a")
        (self.work / "a/out").symlink_to(self.work / "outside")
        (self.work / "a/linked.aep").symlink_to(self.work / "outside/b.aep")
        row = self.one(self.work / "a")
        self.assertTrue(row["offline_coverage"]["complete"])
        self.assertFalse(self.evidence(row, "creative_project"))
        row = self.one(self.work / "a/out")
        self.assertEqual(row["offline_coverage"]["reason"], "symlink")

    def test_cloud_placeholders_are_not_opened(self):
        path = self.repo("cloud")
        self.file("cloud/sub/b.aep")
        listed, real = [], os.scandir

        def spy(folder):
            listed.append(os.path.basename(folder))
            return real(folder)
        for hidden, reason in (("cloud", "dataless"), ("sub", "dataless")):
            listed.clear()
            inode = (path if hidden == "cloud" else path / hidden).stat().st_ino
            with patch.object(context, "_dataless", side_effect=lambda st: st.st_ino == inode), \
                    patch.object(context.os, "scandir", side_effect=spy):
                row = self.one(path)
            self.assertNotIn(hidden, listed)
            self.assertEqual(row["offline_coverage"], {"complete": False, "reason": reason, "depth_limited": False})
        head = (path / ".git/HEAD").stat().st_ino
        with patch.object(context, "_dataless", side_effect=lambda st: st.st_ino == head):
            self.assertIsNone(context.read_git_activity(str(path)))

    def test_network_volume_is_not_entered(self):
        path = self.repo("share")
        user_memory.set_memory(path, "keep_long_term", source="user_click", confirmed_by_user=True, memory_path=self.memory)
        mounts = [(context._key(str(self.work)), False), ("/", True)]
        with patch.object(context, "_mounts", return_value=mounts), \
                patch.object(context.os, "scandir", side_effect=AssertionError("listed")):
            row = self.one(path)
            self.assertEqual(row["offline_coverage"]["reason"], "network_volume")
            self.assertEqual(row["dimensions"]["user_intent"], "keep_long_term")  # The mark itself still counts.
            user_memory.set_memory(path, "confirmed_obsolete", source="user_click", confirmed_by_user=True,
                                   memory_path=self.memory)
            row = self.one(path)  # Later writes cannot be ruled out without entering the share.
            self.assertEqual(row["dimensions"]["user_intent"], "unmarked")

    def test_mount_table_knows_local_disks(self):
        mounts = context._mounts()
        self.assertIn(("/", True), mounts)
        self.assertFalse(context._is_network(str(Path.home()), mounts))
        self.assertEqual([len(m) for m, _ in mounts], sorted((len(m) for m, _ in mounts), reverse=True))

    def test_running_out_of_time_is_reported(self):
        self.file("恢复/a.aep", days=1)
        items = [self.item(self.work / "恢复", 1, safety=guarded(RECOVERY)), self.item(self.work / "恢复", 2)]
        out = self.scan(*items, budget_sec=0)
        coverage = out["offline_profile"]["coverage"]
        self.assertEqual((coverage["complete"], coverage["reason"], coverage["items_total"], coverage["items_examined"],
                          coverage["items_cut_short"]), (False, "budget", 2, 0, 2))
        self.assertTrue(all(not r["offline_coverage"]["complete"] for r in out["items"]))
        # Dependencies come from the scan itself, so no shortage of time can hide them.
        self.assertEqual(out["items"][0]["offline_badge"], "核心依赖·建议保留")
        self.assertEqual(out["items"][1]["offline_badge"], "未查完·待核实")
        self.assertIn("没有查完", out["items"][1]["offline_insight"])
        self.assertIn("没有查完", out["offline_profile"]["headline"])

    def slow_disk(self, *items, budget_sec, cost=0.01):
        """Scan with a clock that only moves when a folder is listed: (result, seconds used)."""
        clock, real = [1000.0], os.scandir

        def listing(path):
            clock[0] += cost
            return real(path)
        fake = SimpleNamespace(monotonic=lambda: clock[0], time=time.time)
        with patch.object(context, "time", fake), patch.object(context.os, "scandir", side_effect=listing):
            out = self.scan(*items, budget_sec=budget_sec)
        return out, clock[0] - 1000.0

    def test_huge_folder_neither_exceeds_the_budget_nor_starves_others(self):
        for i in range(60):
            self.file(f"big/d{i:02d}/s/x")
        self.file("small/a.aep")
        out, used = self.slow_disk(self.item(self.work / "big", 1), self.item(self.work / "small", 2), budget_sec=0.25)
        self.assertLessEqual(used, 0.25)
        big, small = out["items"]
        self.assertEqual(big["offline_coverage"]["reason"], "budget")
        self.assertEqual((small["offline_coverage"]["complete"], small["offline_badge"]), (True, "创作母版/工程"))
        coverage = out["offline_profile"]["coverage"]
        self.assertEqual((coverage["complete"], coverage["reason"], coverage["items_examined"], coverage["items_cut_short"]),
                         (False, "budget", 2, 1))

    def test_unused_time_goes_to_unfinished_items(self):
        for i in range(12):
            self.file(f"big/d{i:02d}/x")
        rest = [self.item(self.file(f"s{i}/x").parent, i + 2) for i in range(20)]
        out, used = self.slow_disk(self.item(self.work / "big", 1), *rest, budget_sec=0.6)
        self.assertTrue(out["offline_profile"]["coverage"]["complete"])
        self.assertLessEqual(used, 0.6)

    def test_real_clock(self):
        for i in range(300):
            self.file(f"big/d{i:03d}/x")
        started = time.monotonic()
        self.scan(*[self.item(self.work / "big", n) for n in range(1, 40)], budget_sec=0.1)
        self.assertLess(time.monotonic() - started, 2.0)  # Generous, as the machine may be busy.

    def test_entry_limits_and_depth_are_reported(self):
        for i in range(30):
            self.file(f"many/f{i}")
        with patch.object(context, "FOLDER_ENTRIES", 10):
            self.assertEqual(self.one(self.work / "many")["offline_coverage"]["reason"], "entry_limit")
        self.file("deep/1/2/3/4/b.aep")
        row = self.one(self.work / "deep")
        self.assertEqual((row["offline_coverage"]["depth_limited"], self.evidence(row, "creative_project")), (True, []))

    def test_unreadable_and_vanished(self):
        path = self.file("a/closed/x").parents[1]
        (path / "closed").chmod(0)
        self.addCleanup((path / "closed").chmod, 0o700)
        self.assertEqual(self.one(path)["offline_coverage"]["reason"], "read_error")
        self.assertEqual(self.one(self.work / "gone", is_dir=True)["offline_coverage"]["reason"], "missing")

    def test_malformed_rows_do_not_stop_the_rest(self):
        good = self.item(self.repo("r", 1), 1)
        out = self.scan(None, {}, {"id": "x", "path": 5}, {"path": "/a\0b"}, {"path": "relative"}, good,
                        growth_rows=[{"path": None}], model_groups=[{"members": None}, 3], budget_sec=float("nan"))
        self.assertEqual(out["items"][-1]["offline_badge"], "活跃工程")
        self.assertEqual(out["offline_profile"]["coverage"]["skipped"], {"invalid_item": 5})

    def test_hostile_names(self):
        self.file("a/x" + chr(0x202e) + "vom.成片\n.mov")
        text = json.dumps(self.one(self.work / "a")["evidence"], ensure_ascii=False)
        self.assertNotIn(chr(0x202e), text)
        self.assertNotIn("\\n", text)

    def test_sources_hold_no_hidden_characters_and_no_bytecode(self):
        env = {k: v for k, v in os.environ.items() if k != "PYTHONDONTWRITEBYTECODE"}
        for name in ("user_memory", "space_metrics", "local_context"):
            source = (SCANNER / f"{name}.py").read_text(encoding="utf-8")
            self.assertFalse([c for c in source if unicodedata.category(c) in ("Cc", "Cf", "Zl", "Zp") and c != "\n"])
            with tempfile.TemporaryDirectory() as scratch:
                # The folder is imported from a copy, so a missing guard shows up as a cache beside it.
                for module in SCANNER.glob("*.py"):
                    shutil.copy(module, scratch)
                subprocess.run([sys.executable, "-c", "import runpy, sys; sys.path.insert(0, sys.argv[2]);"
                                "runpy.run_path(sys.argv[1], run_name='check')", f"{scratch}/{name}.py", scratch],
                               check=True, timeout=60, env=env, capture_output=True)
                self.assertFalse((Path(scratch) / "__pycache__").exists(), name)


class Profile(Fixture):
    def test_overview_counts_each_project_once(self):
        self.repo("代码/甲", 1)
        self.repo("代码/乙", 400)
        self.file("视频/片头.aep", days=3)
        out = self.scan(self.item(self.work, 1), self.item(self.work / "代码", 2), self.item(self.work / "代码/甲", 3),
                        self.item(self.work / "视频", 4),
                        self.item(self.file("svc/x").parent, 5, safety=guarded(SERVICE)))
        profile = out["offline_profile"]
        self.assertEqual((profile["active_project_count"], profile["git_project_count"], profile["creative_project_count"]),
                         (1, 2, 1))
        self.assertEqual(profile["active_projects"][0]["name"], "甲")
        self.assertEqual(profile["creative_projects"][0]["tool"], "After Effects")
        self.assertEqual((profile["hard_dependency_summary"]["count"], profile["hard_dependency_summary"]["reasons"]),
                         (1, {"服务与运行环境": 1}))
        self.assertTrue(profile["coverage"]["complete"])
        self.assertIn("1 个近 30 天活跃的代码工程、1 个创作工程", profile["headline"])

    def test_empty_scan(self):
        out = self.scan()
        self.assertEqual((out["items"], out["offline_profile"]["coverage"]["complete"]), ([], True))


if __name__ == "__main__":
    unittest.main()
