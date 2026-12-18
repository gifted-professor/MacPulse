"""D5 staged uninstall tests. Only fresh fake bundles in a private test HOME are moved."""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

from contextlib import ExitStack
import json
import os
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scanner"))
import app_uninstaller as d5

HELPERS = os.environ.get("MP_TEST_HELPERS")


def fixture(cleanup=None):
    (ROOT / "build").mkdir(exist_ok=True)
    tmp = tempfile.TemporaryDirectory(prefix="uninstall.", dir=ROOT / "build")
    if cleanup is not None:
        cleanup(tmp.cleanup)
    home = Path(tmp.name)
    app = home / "Applications" / "卸载夹具.app"
    (home / ".Trash").mkdir(mode=0o700)
    (home / ".cache/macpulse").mkdir(mode=0o700, parents=True)
    (app / "Contents/MacOS").mkdir(parents=True)
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "org.macpulse.qa.fixture", "CFBundleExecutable": "fixture",
        "CFBundleName": "卸载夹具", "CFBundlePackageType": "APPL",
    }))
    exe = app / "Contents/MacOS/fixture"
    exe.write_text("#!/bin/sh\nexit 0\n")
    exe.chmod(0o700)
    return home, app


class UninstallSafety(unittest.TestCase):
    def setUp(self):
        self.home, self.app = fixture(self.addCleanup)
        self.cache = self.home / ".cache/macpulse"
        self.trash = self.home / ".Trash"
        self.ledger = self.cache / "uninstall_ledger.json"
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        for key, value in dict(HOME=self.home, CACHE=self.cache, TRASH=self.trash, LEDGER=self.ledger).items():
            self.stack.enter_context(patch.object(d5, key, value))
        st = self.app.stat()
        self.data = {
            "ok": True, "complete": True, "limited": False, "active_pids": 0, "cross_uid_unknown": False,
            "team_refcount": 0,
            "app": {"path": str(self.app), "dev": st.st_dev, "ino": st.st_ino,
                    "is_system": False, "team_id": "DEMOQA0001", "bundle_id": "org.macpulse.qa.fixture"},
            "symlinks": [], "launchd": [], "login_items": [], "support": [],
            "root_components": ["/Library/LaunchDaemons/org.macpulse.qa.fixture.plist",
                                "/Library/PrivilegedHelperTools/org.macpulse.qa.fixture"],
            "receipts": ["org.macpulse.qa.fixture.pkg"],
        }
        self.stack.enter_context(patch.object(d5, "_graph", return_value=self.data))

    def test_reject_stale_partial_system_and_missing_human_confirmation(self):
        token = d5.plan(self.app)["review_token"]
        with self.assertRaisesRegex(ValueError, "confirmation_required"):
            d5.uninstall(self.app, token, False)
        with self.assertRaisesRegex(ValueError, "stale_review"):
            d5.uninstall(self.app, "a"*64, True)
        for key, value in (("active_pids", 1), ("symlinks", [{"path": "tool"}]), ("active_pids", None),
                           ("cross_uid_unknown", True), ("limited", True), ("complete", False),
                           ("team_refcount", -1), ("launchd", [{"path": "/Library/LaunchAgents/qa.plist"}])):
            with self.subTest(field=key), patch.dict(self.data, {key: value}), self.assertRaises(ValueError):
                d5.uninstall(self.app, token, True)
        with patch.dict(self.data["app"], is_system=True), self.assertRaisesRegex(ValueError, "system_app"):
            d5.uninstall(self.app, token, True)
        with patch.dict(self.data["app"], ino=0), self.assertRaisesRegex(ValueError, "identity"):
            d5.uninstall(self.app, token, True)
        (self.app / "Contents/MacOS/fixture").write_text("changed\n")
        with self.assertRaisesRegex(ValueError, "stale_review"):
            d5.uninstall(self.app, token, True)
        self.assertTrue(self.app.is_dir())
        self.assertFalse(self.ledger.exists())

    def test_package_internal_symlink_and_system_paths(self):
        alias = self.app.with_name("Alias.app")
        alias.symlink_to(self.app)
        for path in (alias, self.app / "Contents/MacOS/fixture", self.app / "Contents/Helpers/inner.app",
                     self.home / "Downloads/fake.app", Path("/System/Applications/Fake.app")):
            with self.subTest(path=path), self.assertRaises((OSError, ValueError)):
                d5.plan(path)
        self.assertTrue(alias.is_symlink())
        self.assertTrue(self.app.is_dir())

    def test_root_script_is_not_run_and_restore_never_overwrites(self):
        token = d5.plan(self.app)["review_token"]
        ino = self.app.stat().st_ino
        with patch.object(subprocess, "run", side_effect=AssertionError("unexpected command")):
            moved = d5.uninstall(self.app, token, True)
        script = Path(moved["root_review_script"])
        self.assertEqual(stat.S_IMODE(script.stat().st_mode), 0o600)
        contents = script.read_text()
        self.assertIn("/Users/Shared/.MacPulse_Trash", contents)
        self.assertIn(moved["id"], contents)
        self.assertIn("sudo /bin/mv -n /Library/LaunchDaemons/", contents)
        self.assertIn("sudo /bin/mv -n /Library/PrivilegedHelperTools/", contents)
        self.assertIn("sudo /usr/sbin/pkgutil --forget org.macpulse.qa.fixture.pkg", contents)
        subprocess.run(["/bin/sh", "-n", script], check=True)  # syntax only
        self.assertEqual(stat.S_IMODE(self.ledger.stat().st_mode), 0o600)
        self.assertFalse(self.app.exists())
        self.app.mkdir()
        with self.assertRaisesRegex(ValueError, "destination_exists"):
            d5.restore(moved["id"], True)
        self.app.rename(self.home / "collision")
        self.app.parent.rename(self.home / "previous")
        self.app.parent.mkdir()
        with self.assertRaisesRegex(ValueError, "app_parent_changed"):
            d5.restore(moved["id"], True)
        self.app.parent.rename(self.home / "different")
        (self.home / "previous").rename(self.app.parent)
        self.assertEqual(d5.restore(moved["id"], True)["state"], "restored")
        self.assertEqual(ino, self.app.stat().st_ino)
        with self.assertRaises(ValueError):
            d5.restore(moved["id"], True)
        print("PASS D5 root review script only, no privilege execution, non-overwrite and rollback")

    def test_root_script_rejects_untrusted_inputs(self):
        for key, value in (("receipts", "-h"), ("receipts", "org.a;echo bad"),
                           ("receipts", "com.apple.test"), ("root_components", "/etc/hosts"),
                           ("root_components", "/Library/LaunchDaemons/bad\n.plist"),
                           ("root_components", "/Library/PrivilegedHelperTools/../secret")):
            with self.subTest(value=value), patch.dict(self.data, {key:[value]}):
                review = d5.plan(self.app)  # Still readable, with the reason among the blockers.
                blocker = "unsafe_receipt" if key == "receipts" else "unsafe_root_component"
                self.assertEqual((review["can_uninstall"], review["blockers"], review["review_token"]),
                                 (False, [blocker], None))
                for token in (None, "a" * 64):
                    with self.assertRaises(ValueError):
                        d5.uninstall(self.app, token, True)
                with self.assertRaisesRegex(ValueError, f"blocked:{blocker}"):
                    d5.uninstall(self.app, "a" * 64, True)
        self.assertTrue(self.app.exists())
        self.assertFalse(self.ledger.exists())

    def test_team_assets_preserved(self):
        shared = self.home / "Library/Application Support/Shared"
        shared.mkdir(parents=True)
        self.data["support"] = [dict(path=str(shared), refcount=1, protected=True)]
        self.data["team_refcount"] = 1
        plan = d5.plan(self.app)
        self.assertTrue(plan["graph"]["vendor_assets_protected"])
        doc = d5.uninstall(self.app, plan["review_token"], True)
        self.assertTrue(shared.exists())
        self.assertIsNone(doc["root_review_script"])
        self.assertEqual(doc["remaining_team_apps"], 1)
        self.assertEqual(d5.restore(doc["id"], True)["state"], "restored")

    def test_ledger_tampering_and_atomic_collision(self):
        token = d5.plan(self.app)["review_token"]
        self.ledger.write_text("forged")
        self.ledger.chmod(0o600)
        with self.assertRaises(ValueError):
            d5.uninstall(self.app, token, True)
        self.assertTrue(self.app.exists())
        self.ledger.rename(self.home / "corrupt")
        self.data["root_components"] = []
        self.data["receipts"] = []
        target = self.trash / ("MacPulse-" + "a"*32 + ".app")
        target.mkdir()
        with patch.object(d5.uuid, "uuid4") as uid:
            uid.return_value.hex = "a"*32
            with self.assertRaises(FileExistsError):
                d5.uninstall(self.app, d5.plan(self.app)["review_token"], True)
        self.assertTrue(self.app.exists())
        self.assertTrue(target.is_dir())

    def test_recovery_after_ledger_interruption_and_modified_trash(self):
        doc = d5.uninstall(self.app, d5.plan(self.app)["review_token"], True)
        rows = json.loads(self.ledger.read_text())
        rows[0].pop("trashed_bundle")
        rows[0]["state"] = "moving"
        self.ledger.write_text(json.dumps(rows))
        self.assertEqual(d5.restore(doc["id"], True)["state"], "restored")
        doc = d5.uninstall(self.app, d5.plan(self.app)["review_token"], True)
        (Path(doc["trash"]) / "Contents/MacOS/fixture").write_bytes(b"modified")
        with self.assertRaisesRegex(ValueError, "identity_changed"):
            d5.restore(doc["id"], True)
        self.assertFalse(self.app.exists())

    def interrupted(self):
        """The ledger as a crash leaves it, between the first entry and the rename."""
        with patch.object(d5, "_rename", side_effect=KeyboardInterrupt), self.assertRaises(KeyboardInterrupt):
            d5.uninstall(self.app, d5.plan(self.app)["review_token"], True)
        row, = json.loads(self.ledger.read_text())
        self.assertEqual((row["state"], self.app.is_dir(), os.path.lexists(row["trash"])), ("moving", True, False))
        return row

    def test_restore_settles_a_move_that_never_happened(self):
        row = self.interrupted()
        before = self.app.lstat()
        self.assertEqual(d5.restore(row["id"], True)["state"], "restored")
        self.assertEqual(json.loads(self.ledger.read_text())[0]["state"], "restored")
        self.assertEqual(self.app.lstat(), before)
        with self.assertRaisesRegex(ValueError, "unknown_or_restored"):
            d5.restore(row["id"], True)
        self.assertEqual(d5.uninstall(self.app, d5.plan(self.app)["review_token"], True)["state"], "trashed")

    def test_restore_settles_nothing_it_cannot_vouch_for(self):
        row = self.interrupted()
        aside = self.home / "aside.app"
        self.app.rename(aside)
        with self.assertRaises((OSError, ValueError)):  # In neither place.
            d5.restore(row["id"], True)
        shutil.copytree(aside, self.app)
        with self.assertRaisesRegex(ValueError, "identity_changed"):  # Another copy of the same app.
            d5.restore(row["id"], True)
        shutil.copytree(aside, row["trash"])
        with self.assertRaisesRegex(ValueError, "destination_exists"):  # In both places.
            d5.restore(row["id"], True)
        self.assertEqual(json.loads(self.ledger.read_text())[0]["state"], "moving")

    def test_restore_handles_volatile_ctime_and_rolls_back_on_rename_failure(self):
        doc = d5.uninstall(self.app, d5.plan(self.app)["review_token"], True)
        trash = Path(doc["trash"])
        rows = json.loads(self.ledger.read_text())
        # Simulate volatile ctime_ns change while in Trash (e.g. Finder metadata touch).
        rows[0]["trashed_bundle"]["identity"]["ctime_ns"] -= 12345
        self.ledger.write_text(json.dumps(rows))
        # Failure during _rename rolls state back from "restoring" to "trashed".
        with patch.object(d5, "_rename", side_effect=PermissionError("denied")):
            with self.assertRaises(PermissionError):
                d5.restore(doc["id"], True)
        self.assertEqual(json.loads(self.ledger.read_text())[0]["state"], "trashed")
        self.assertTrue(trash.is_dir() and not self.app.exists())
        # Now real restore succeeds despite stale ctime_ns in trashed_bundle.
        restored = d5.restore(doc["id"], True)
        self.assertEqual(restored["state"], "restored")
        self.assertTrue(self.app.is_dir() and not trash.exists())

    def test_uninstall_ghost_row_rollback_and_creates_missing_trash(self):
        token = d5.plan(self.app)["review_token"]
        with patch.object(d5, "_rename", side_effect=OSError("rename_failed")):
            with self.assertRaises(OSError):
                d5.uninstall(self.app, token, True)
        self.assertTrue(self.app.is_dir())
        self.assertEqual(json.loads(self.ledger.read_text()), [])
        # Missing TRASH is created with 0o700 automatically before _rename.
        self.trash.rmdir()
        doc = d5.uninstall(self.app, d5.plan(self.app)["review_token"], True)
        self.assertEqual(doc["state"], "trashed")
        self.assertEqual(stat.S_IMODE(self.trash.stat().st_mode), 0o700)

    def test_gate_blockers_btm_token_and_early_root_script_validation(self):
        base_plan = d5.plan(self.app)
        with patch.dict(self.data, {"btm_available": True}):
            btm_plan = d5.plan(self.app)
        self.assertNotEqual(base_plan["review_token"], btm_plan["review_token"])
        # Case-insensitive .PLIST is accepted in _root_script and plan().
        with patch.dict(self.data, {"root_components": ["/Library/LaunchDaemons/org.macpulse.qa.fixture.PLIST"]}):
            self.assertTrue(d5.plan(self.app)["can_uninstall"])
        # An unsafe root component is one more blocker at Stage 2, next to those from the gate.
        with patch.dict(self.data, {"root_components": ["/Library/LaunchDaemons/com.apple.evil.plist"], "active_pids": 1}):
            self.assertEqual(d5.plan(self.app)["blockers"], ["active_processes", "unsafe_root_component"])
        # parent_not_writable and cross_volume_trash blockers in _gate().
        bundle = d5._bundle(self.app)
        with patch.object(d5.os, "access", return_value=False):
            self.assertIn("parent_not_writable", d5._gate(self.data, self.app, bundle))
        real_lstat = os.lstat
        with patch.object(d5.os, "lstat", side_effect=lambda p: type("S", (), {
                "st_uid": os.getuid(), "st_dev": real_lstat(self.app).st_dev + 99})() if p == self.trash else real_lstat(p)):
            self.assertIn("cross_volume_trash", d5._gate(self.data, self.app, bundle))


@unittest.skipUnless(HELPERS, "requires native app graph")
class BundleIntegration(unittest.TestCase):
    def test_real_graph_uninstall_restore(self):
        home, app = fixture(self.addCleanup)
        helpers = Path(HELPERS).resolve()
        executable = helpers / "mp_app_graph"
        self.assertTrue(os.access(executable, os.X_OK))
        script = helpers.parent / "Resources/scanner/app_uninstaller.py"
        if not script.is_file():
            # Assemble a private test bundle for a standalone instrumented helper.
            contents = home / "Contents"
            (contents / "Helpers").mkdir(parents=True)
            shutil.copy2(executable, contents / "Helpers/mp_app_graph")
            scanner = contents / "Resources/scanner"
            scanner.mkdir(parents=True)
            for module in (ROOT / "scanner").glob("*.py"):
                shutil.copy2(module, scanner / module.name)
            script = scanner / "app_uninstaller.py"

        def invoke(*args):
            proc = subprocess.run([sys.executable, "-B", script, *args], capture_output=True, timeout=60,
                                  env={**os.environ, "HOME": str(home), "PYTHONDONTWRITEBYTECODE": "1"})
            self.assertEqual(proc.returncode, 0, proc.stdout[:500] or proc.stderr[:500])
            return json.loads(proc.stdout)

        ino = app.stat().st_ino
        plan = invoke("plan", app)
        self.assertTrue(plan["can_uninstall"], plan["blockers"])
        self.assertEqual(plan["stage"], 2)
        doc = invoke("uninstall", app, "--review-token", plan["review_token"], "--confirm")
        self.assertEqual(doc["stage"], 3)
        self.assertFalse(app.exists())
        self.assertEqual(Path(doc["trash"]).parent, home / ".Trash")
        self.assertEqual(Path(doc["trash"]).stat().st_ino, ino)
        self.assertEqual(invoke("restore", doc["id"], "--confirm")["state"], "restored")
        self.assertEqual(app.stat().st_ino, ino)
        ledger = home / ".cache/macpulse/uninstall_ledger.json"
        self.assertEqual(json.loads(ledger.read_text())[0]["state"], "restored")
        self.assertEqual(stat.S_IMODE(ledger.stat().st_mode), 0o600)
        print("PASS D5 native graph Stage 1→2→3, private ledger 0600, atomic app Trash and same-inode restore")


if __name__ == "__main__":
    unittest.main()
