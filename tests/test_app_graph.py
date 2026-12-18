"""D5 asset evidence. Isolated HOME and WAL files, no installed app changes."""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

from contextlib import closing
import json
import os
from pathlib import Path
import plistlib
import re
import sqlite3
import struct
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
HELPERS = os.environ.get("MP_TEST_HELPERS")


class GraphPolicy(unittest.TestCase):
    def test_apple_service_names_only(self):
        # Independent audit of the actual exclusion set. A reported zero on
        # its own would not detect a newly hard-coded vendor.
        code = (ROOT / "v2/native/mp_app_graph.m").read_text()
        section = re.findall(r"appleSysOnly\s*=\s*\[NSSet setWithArray:@\[(.*?)\]\]", code, re.S)
        self.assertEqual(len(section), 1)
        actual = set(re.findall(r'@"([^"]+)"', section[0]))
        self.assertEqual(actual, {
            "addressbook", "animoji", "apple", "callhistorydb", "callhistorytransactions", "clouddocs",
            "crashreporter", "differentialprivacy", "facetime", "fileprovider", "knowledge", "music",
            "sesstorage", "networkserviceproxy", "diskimages", "locationaccessstored",
        })

    def test_no_interactive_sfltool_invocation(self):
        # Never invoke sfltool dumpbtm: it requests system.privilege.admin and pops up an auth dialog.
        code = (ROOT / "v2/native/mp_app_graph.m").read_text()
        self.assertNotIn("/usr/bin/sfltool", code)
        self.assertNotIn("dumpbtm", code)

    def test_mdquery_is_scoped(self):
        code = (ROOT / "v2/native/mp_app_graph.m").read_text()
        scope_pos = code.find("MDQuerySetSearchScope(")
        exec_pos = code.find("MDQueryExecute(")
        self.assertGreater(scope_pos, 0)
        self.assertGreater(exec_pos, scope_pos)
        self.assertNotIn("kMDQuerySynchronous", code)
        self.assertIn("kMDQueryDidFinishNotification", code)
        self.assertIn("MDQueryStop(", code)
        self.assertIn('@"pkgutil_failed"', code)
        self.assertIn('list(g,root,@"support_unreadable")', code)
        scan_body = code[code.index("static void scan(MPGraph *g)"):]
        tx_pos = scan_body.index("beginWriteTransaction(g);")
        for step in ("discoverApps(", "discoverSupport(", "discoverJobs(", "discoverCLI(", "dispatch_group_wait("):
            self.assertLess(scan_body.index(step), tx_pos, f"{step} must run before BEGIN IMMEDIATE")


@unittest.skipUnless(HELPERS, "requires bundled mp_app_graph")
class Graph(unittest.TestCase):
    def setUp(self):
        (ROOT / "build").mkdir(exist_ok=True)
        tmp = tempfile.TemporaryDirectory(prefix="graph.", dir=ROOT / "build")
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.support = self.home / "Library/Application Support"
        self.support.mkdir(parents=True)
        self.db = self.home / "graph.sqlite"
        self.exe = Path(HELPERS).resolve() / "mp_app_graph"
        self.env = {**os.environ, "HOME": str(self.home), "PATH": f"{self.home}/cli:/usr/bin:/bin",
                    "NVM_DIR": str(self.home / ".nvm"), "PYTHONDONTWRITEBYTECODE": "1"}

    def invoke(self, *args, default=False, success=True):
        cmd = [self.exe, *args]
        if not default:
            cmd += ["--db", self.db]
        proc = subprocess.run(cmd, capture_output=True, env=self.env, timeout=60)
        self.assertEqual(proc.returncode, 0 if success else 1, proc.stdout[:300])
        doc = json.loads(proc.stdout)
        self.assertIs(doc["ok"], success)
        return doc

    def bundle(self, relpath, bid, **kwargs):
        path = self.home / relpath
        data = path / "Contents"
        (data / "MacOS").mkdir(parents=True)
        info = {"CFBundleIdentifier": bid, "CFBundleName": path.stem, "CFBundleExecutable": "FixtureExec",
                "CFBundlePackageType": "APPL", "TeamIdentifier": "UNTRUSTED", **kwargs}
        (data / "Info.plist").write_bytes(plistlib.dumps(info))
        self.executable(data / "MacOS/FixtureExec")
        return path

    def executable(self, path):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("#!/bin/sh\nexit 0\n")
        path.chmod(0o700)
        return path

    def test_signal_sources_and_difference(self):
        app = self.bundle("Applications/Suite/Test Product.app", "org.unicorn.pulse",
                          CFBundleURLTypes=[{"CFBundleURLSchemes": ["fixtureurl"]}, "invalid", {}])
        self.bundle("Library/Input Methods/Key Input.app", "org.sample.method")
        self.bundle("Library/QuickLook/Metadata.qlgenerator", "org.sample.meta")
        self.bundle("Library/Audio/Plug-Ins/Components/Sound.component", "org.sample.sound")
        for n, folder in enumerate(["MacOS", "Helpers", "PlugIns", "XPCServices", "Library/LoginItems", "Frameworks"]):
            self.bundle(f"{app.relative_to(self.home)}/Contents/{folder}/Sub{n}.app", f"org.helper.alias{n}")
        loc = app / "Contents/Resources/zh-Hans.lproj"
        loc.mkdir(parents=True)
        (loc / "InfoPlist.strings").write_bytes(plistlib.dumps({"CFBundleDisplayName": "本地化名称"}))
        package = json.dumps({"name": "@sample-scope/scoped-name", "productName": "IndexedProduct",
                              "build": {"appId": "io.studio.package", "productName": "BuildName"}}).encode()
        header = json.dumps({"files": {"package.json": {"size": len(package), "offset": "4"}}}).encode()
        padded = (len(header) + 3) & ~3
        (loc.parent / "app.asar").write_bytes(
            struct.pack("<IIII", 4, 8 + padded, 4 + padded, len(header)) +
            header.ljust(padded, b"\0") + b"test" + package)
        self.executable(self.home / "cli/fixture-cli")
        self.executable(self.home / ".nvm/versions/node/v40/bin/fixture-nvm")
        cli = self.home / ".local/bin/bound"
        cli.parent.mkdir(parents=True)
        exe = app / "Contents/MacOS/FixtureExec"
        cli.symlink_to(exe)
        la = self.home / "Library/LaunchAgents"
        la.mkdir()
        for name, program in {"fixturejob": exe, "stalejob": self.home / "absent"}.items():
            (la / (name + ".plist")).write_bytes(plistlib.dumps(
                {"Label": f"org.{name}.runner", "ProgramArguments": [str(program)]}))
        source_plist = self.home / "wrapper.plist"
        source_plist.write_bytes(plistlib.dumps(
            {"Label": "org.testwrapper", "ProgramArguments": ["/usr/bin/open", str(app)]}))
        (la / "wrapper.plist").symlink_to(source_plist)
        for name in ["default.store", "default.store-wal", "default.store-shm"]:
            (self.support / name).touch()
        for name in ["AddressBook", "com.apple.xyz", "Key Input", "Sound", "Metadata", "UnicornPulse",
                     "org.unicorn.pulse.styles", "Test Product-mac", "IndexedProduct", "本地化名称", "alias5",
                     "fixtureurl", "fixture-cli", "fixture-nvm", "fixturejob", "stalejob", "Leftover",
                     "@sample-scope", "scoped-name", "BuildName"]:
            (self.support / name).mkdir()
        scan = self.invoke("scan", "--local-only")
        self.assertEqual(scan["third_party_hardcodes_in_apple_sys"], 0)
        self.assertEqual(len(scan["apple_system_exclusions"]), 16)
        self.assertEqual(scan["apps_scanned"], 4)
        self.assertEqual(scan["non_dir_files_skipped"], 3)
        self.assertEqual(scan["symlink_count"], 1)
        self.assertTrue(scan["limited"])
        self.assertFalse(scan["complete"])
        orphan = self.invoke("orphans")
        self.assertEqual(set(orphan["orphan_candidates_filtered"]), {"stalejob", "Leftover"})
        doc = self.invoke("footprint", app)
        self.assertEqual(doc["app"]["team_id"], "")  # ignore spoofed TeamIdentifier in plist
        self.assertTrue({f"alias{i}" for i in range(6)}.issubset(doc["aliases"]))
        self.assertEqual({r["path"] for r in doc["symlinks"]}, {str(cli)})
        self.assertEqual({r["label"] for r in doc["launchd"]}, {"org.fixturejob.runner", "org.testwrapper"})
        self.assertTrue({"fixtureurl", "@sample-scope", "io.studio.package", "本地化名称"}.issubset(doc["aliases"]))
        self.assertIn("IndexedProduct", {row["name"] for row in doc["support"]})
        self.invoke("check", app, "--local-only", success=False)
        print("PASS D5 scoped discovery apps=4 nested=6 hardcodes=0 files_skipped=3 developer_links=1 "
              "orphans=2 query_us=%.1f footprint_us=%.1f" %
              (orphan["indexed_orphan_sql_query_us"], doc["sql_query_us"]))

    def test_vendor_reference_and_readonly(self):
        first = self.bundle("Applications/One.app", "org.vendor.product")
        other = self.bundle("Applications/Two.app", "org.different.edition")
        (self.support / "Vendor").mkdir()
        self.invoke("scan", "--local-only")
        with closing(sqlite3.connect(self.db)) as conn:
            self.assertEqual(conn.execute("PRAGMA journal_mode").fetchone(), ("wal",))
            # Exercise the real peer-count SQL independently of the machine's
            # signing identities. These rows can only be read as a limited graph.
            conn.execute("UPDATE apps SET team_id='FIXTURE001'")
            conn.commit()
            before = conn.execute("PRAGMA data_version").fetchone()
            data = self.invoke("footprint", first)
            self.assertEqual(conn.execute("PRAGMA data_version").fetchone(), before)
            self.assertEqual(data["team_refcount"], 1)
            self.assertIs(data["support"][0]["protected"], True)
            self.assertEqual(data["support"][0]["refcount"], 1)
            conn.execute("UPDATE apps SET team_id='FIXTURE002' WHERE path=?", (str(other),))
            conn.commit()
            self.assertEqual(self.invoke("footprint", first)["team_refcount"], 0)
        print("PASS D5 synthetic TeamID refs=1 protected=true, refs=0 after split, read-only WAL")

    def test_malformed_bundle_symlinks_and_foreign_db(self):
        app = self.bundle("Applications/Safe.app", "org.safe.target", CFBundleURLTypes=[42, {"CFBundleURLSchemes": 1}])
        res = app / "Contents/Resources"
        res.mkdir()
        (res / "app.asar").write_bytes(struct.pack("<IIII", 4, 0, 4, 0xffffffff))
        (self.support / "Linked").symlink_to(app)
        self.invoke("scan", "--local-only")
        self.assertEqual(self.invoke("orphans")["orphans"], [])
        self.assertEqual(self.invoke("footprint", app)["app"]["bundle_id"], "org.safe.target")
        self.db = self.home / "other.sqlite"
        with closing(sqlite3.connect(self.db)) as conn:
            conn.execute("CREATE TABLE original(col INTEGER)")
            conn.commit()
            self.invoke("scan", "--local-only", success=False)
            self.assertEqual(conn.execute("SELECT name FROM sqlite_master").fetchall(), [("original",)])
        self.db = self.home / "link.sqlite"
        self.db.symlink_to(self.home / "other.sqlite")
        self.invoke("scan", "--local-only", success=False)

    def test_symlinked_bundle_root_daemon_mode_and_tmp_db_alias(self):
        # Symlinked .app bundle in ~/Applications -> external directory
        real_app = self.bundle("External/LinkedApp.app", "org.fixture.linkedapp")
        link_app = self.home / "Applications/LinkedApp.app"
        link_app.parent.mkdir(parents=True, exist_ok=True)
        link_app.symlink_to(real_app)

        # LaunchAgent with executable bit set only for group/other (0401) so
        # access(X_OK) for current UID fails (simulating 0544/0500 root daemon),
        # plus empty & malformed plists that must not falsely flag unreadable.
        la = self.home / "Library/LaunchAgents"
        la.mkdir(parents=True, exist_ok=True)
        daemon_bin = real_app / "Contents/MacOS/RootStyleDaemon"
        daemon_bin.write_text("#!/bin/sh\nexit 0\n")
        daemon_bin.chmod(0o401)
        self.addCleanup(lambda: daemon_bin.chmod(0o700) if daemon_bin.exists() else None)
        (la / "org.fixture.linkedapp.daemon.plist").write_bytes(plistlib.dumps(
            {"Label": "org.fixture.linkedapp.daemon", "Program": str(daemon_bin)}))
        (la / "empty.plist").write_bytes(b"")
        (la / "malformed.plist").write_bytes(b"not a valid plist <<<")

        scan = self.invoke("scan", "--local-only")
        self.assertNotIn("launchd_entry_unreadable", scan["issues"])
        # footprint accepts both the symlink path and the canonical path
        fp_link = self.invoke("footprint", link_app)
        fp_real = self.invoke("footprint", real_app)
        self.assertEqual(fp_link["app"]["path"], str(real_app))
        self.assertEqual(fp_real["app"]["bundle_id"], "org.fixture.linkedapp")
        self.assertEqual({j["label"] for j in fp_link["launchd"]}, {"org.fixture.linkedapp.daemon"})

        # --db under /tmp and /TMP (Darwin root symlink alias) must succeed
        tmp_dir = tempfile.TemporaryDirectory(prefix="mp_graph_alias.", dir="/tmp")
        self.addCleanup(tmp_dir.cleanup)
        tmp_name = Path(tmp_dir.name).name
        for prefix in ("/tmp", "/TMP"):
            alias_db = f"{prefix}/{tmp_name}/graph_{prefix[1:]}.sqlite"
            proc = subprocess.run(
                [self.exe, "scan", "--local-only", "--db", alias_db],
                capture_output=True, env=self.env, timeout=60,
            )
            self.assertEqual(proc.returncode, 0, proc.stdout[:300])
            self.assertTrue(json.loads(proc.stdout)["ok"])

    def test_launchd_eacces_label_nocase_and_support_unreadable(self):
        # Mixed-case bundle ID matched case-insensitively against launchd and receipts.
        app = self.bundle("Applications/CaseApp.app", "Org.CaseVendor.MyApp")
        restricted = self.home / "restricted"
        locked_bin = self.executable(restricted / "locked_daemon")
        restricted.chmod(0o000)
        self.addCleanup(lambda: restricted.chmod(0o700) if restricted.exists() else None)

        la = self.home / "Library/LaunchAgents"
        la.mkdir(parents=True, exist_ok=True)
        # Program fails stat() with EACCES; lowercase Label still matches Org.CaseVendor.MyApp.
        (la / "org.casevendor.myapp.locked.plist").write_bytes(plistlib.dumps(
            {"Label": "org.casevendor.myapp.locked", "Program": str(locked_bin)}))
        # Standalone EACCES daemon still records Label-based signal protecting Application Support.
        (la / "org.lockedonly.daemon.plist").write_bytes(plistlib.dumps(
            {"Label": "org.lockedonly.daemon", "Program": str(locked_bin)}))
        (self.support / "lockedonly").mkdir()

        # Unreadable support root must flag support_unreadable in issues.
        caches = self.home / "Library/Caches"
        caches.mkdir(parents=True, exist_ok=True)
        caches.chmod(0o000)
        self.addCleanup(lambda: caches.chmod(0o700) if caches.exists() else None)

        scan = self.invoke("scan", "--local-only")
        self.assertIn("launchd_program_unreadable", scan["issues"])
        self.assertIn("support_unreadable", scan["issues"])
        self.assertFalse(scan["complete"])

        orphans = self.invoke("orphans")
        self.assertNotIn("lockedonly", orphans["orphan_candidates_filtered"])

        with closing(sqlite3.connect(self.db)) as conn:
            conn.execute("INSERT OR IGNORE INTO receipts VALUES('org.casevendor.myapp.pkg')")
            conn.execute("INSERT OR IGNORE INTO receipts VALUES('ORG.CASEVENDOR.MYAPP')")
            conn.commit()
            fp = self.invoke("footprint", app)
        self.assertIn("org.casevendor.myapp.locked", {j["label"] for j in fp["launchd"]})
        self.assertEqual(set(fp["receipts"]), {"org.casevendor.myapp.pkg", "ORG.CASEVENDOR.MYAPP"})
        print("PASS D5 launchd EACCES label/signal, COLLATE NOCASE bid/receipts, support_unreadable")

    def test_real_scan_and_live_veto(self):
        app = self.bundle("Applications/Fixture.app", "org.fixture.graphsample")
        with (app / "Contents/MacOS/FixtureExec").open("rb"):
            result = self.invoke("check", app, default=True)
        self.assertGreater(result["active_pids"], 0)
        self.assertIs(result["limited"], False)
        self.assertIsInstance(result["cross_uid_unknown"], bool)
        db = self.home / ".cache/macpulse/app_graph.sqlite"
        self.assertEqual(db.parent.stat().st_mode & 0o777, 0o700)
        self.assertEqual(db.stat().st_mode & 0o777, 0o600)
        with closing(sqlite3.connect(db.as_uri() + "?mode=ro", uri=True)) as conn:
            apps, bundles, teams = conn.execute(
                "SELECT COUNT(*), SUM(path LIKE '%.app'), COUNT(DISTINCT NULLIF(team_id,'')) FROM apps"
            ).fetchone()
            aliases = conn.execute("SELECT COUNT(*) FROM app_aliases").fetchone()[0]
            self.assertGreater(apps, 1)
            self.assertGreaterEqual(aliases, apps)
            self.assertGreater(bundles, 1)
            self.assertGreater(conn.execute("SELECT COUNT(*) FROM apps WHERE is_system=1").fetchone()[0], 0)
            group = conn.execute("SELECT MIN(path), COUNT(*) FROM apps WHERE team_id<>'' "
                                 "GROUP BY team_id HAVING COUNT(*)>1 ORDER BY COUNT(*) DESC LIMIT 1").fetchone()
            if group:
                doc = self.invoke("footprint", group[0], default=True)
                self.assertEqual(doc["team_refcount"], group[1] - 1)
        print("PASS D5 system metadata (isolated HOME) apps=%d app_bundles=%d aliases=%d teams=%d "
              "mdquery=%s btm=%s active_pid_veto=%d" %
              (apps, bundles, aliases, teams, result["spotlight_available"],
               result["btm_available"], result["active_pids"]))


if __name__ == "__main__":
    unittest.main()
