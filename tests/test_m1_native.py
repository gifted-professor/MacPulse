"""M1 APFS ledger and libproc integration. Only test helpers are executed."""

from __future__ import annotations

import sys
sys.dont_write_bytecode = True

from contextlib import ExitStack
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scanner"))
import agent_tools
import apfs_ledger

HELPERS = os.environ.get("MP_TEST_HELPERS")


class NativeContracts(unittest.TestCase):
    def test_broken_native_lock_report_never_retries_lsof(self):
        deny = {"ok": True, "cross_uid_unknown": True, "is_actively_held": False,
                "open_file_processes": []}
        for response in [subprocess.TimeoutExpired("mp_locks", 2), OSError(), b"not JSON",
                         b"{}", json.dumps(deny).encode()]:
            with self.subTest(response=response), patch.object(agent_tools, "helper_path", return_value="/fixture/mp_locks"), \
                    patch.object(subprocess, "run") as run:
                if isinstance(response, bytes):
                    run.return_value = subprocess.CompletedProcess([], 0, response, b"")
                else:
                    run.side_effect = response
                result = agent_tools.tool_check_active_locks("/fixture/file")
                self.assertFalse(result["ok"])
                self.assertTrue(result["cross_uid_unknown"])
                self.assertTrue(result["is_actively_held"])
                self.assertEqual(run.call_count, 1)

    def test_smb_targets_never_become_local_move_destinations(self):
        smb = dict(path="/Volumes/Archive", fs_type="smbfs", archive_only=True, write_access_verified=True,
                   total_bytes=8 << 40, avail_bytes=2 << 40, used_pct=75.0)
        native = {"smbfs_targets": [smb], "fda_granted": False, "local_mounts": {},
                  "apfs_container": dict(ceiling_bytes=500, free_bytes=200, container_used_bytes=300),
                  "snapshots_complete": True, "local_snapshots": []}

        def sample(_exe, flag, *args):
            if flag == "--smbfs-targets":
                return {"smbfs_targets": [smb, dict(smb, write_access_verified=False)]}
            return {"purgeable_bytes": 100}

        with patch.object(apfs_ledger, "helper_path", return_value="/fixture/mp_apfs_ledger"), \
                patch.object(apfs_ledger, "_native_overview", return_value=native), \
                patch.object(apfs_ledger, "_native_probe", side_effect=sample):
            overview = apfs_ledger.get_volume_overview("/")
        self.assertEqual(overview["smbfs_targets"], [smb])
        self.assertEqual(overview["other_volumes"], [])
        self.assertEqual(overview["purgeable_bytes"], 100)
        self.assertEqual(overview["avail_bytes"], 200)  # estimated purgeable is not free
        self.assertFalse(overview["fda_granted"])


@unittest.skipUnless(HELPERS, "set MP_TEST_HELPERS to the directory of test binaries")
class NativeHelpers(unittest.TestCase):
    def setUp(self):
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.home = Path(self.stack.enter_context(tempfile.TemporaryDirectory())).resolve()
        self.helpers = Path(HELPERS).resolve()
        for name in ("mp_apfs_ledger", "mp_locks"):
            self.assertTrue(os.access(self.helpers / name, os.X_OK))
        for module in (agent_tools, apfs_ledger):
            self.stack.enter_context(patch.object(module, "helper_path", side_effect=lambda name: str(self.helpers / name)))

    def invoke(self, name, *args):
        p = subprocess.run([self.helpers / name, *args], capture_output=True, timeout=12)
        self.assertIn(p.returncode, (0, 1), p.stderr)
        self.assertFalse(p.stderr)
        result = json.loads(p.stdout)
        self.assertIs(result["ok"], p.returncode == 0)
        return result

    def test_device_grammar(self):
        for prefix in ("", "com.apple.os.update-UUID@"):
            for suffix in ("", "s4"):
                doc = self.invoke("mp_apfs_ledger", "--parse-device", prefix + "/dev/disk31s12" + suffix)
                self.assertEqual(doc["container_ref"], "disk31")
                self.assertEqual(doc["base_slice"], "/dev/disk31s12")
        for malformed in ("/dev/disk1s", "/dev/disk1s1x", "/dev/disk1", "/dev/disk1s2s"):
            self.assertFalse(self.invoke("mp_apfs_ledger", "--parse-device", malformed)["ok"])

    def test_root_ledger(self):
        doc = self.invoke("mp_apfs_ledger")
        self.assertTrue(doc["root_system_vol_included"])
        apfs = doc["apfs_container"]
        volumes = apfs["volumes"]
        self.assertGreaterEqual(doc["mount_count"], len(volumes))
        self.assertEqual(len(volumes), len({v["base_slice"] for v in volumes}))
        self.assertEqual(sum(v["mount"] == "/" for v in volumes), 1)
        self.assertEqual(sum(v["is_data"] for v in volumes), 1)
        self.assertTrue(all(v["device"].startswith(apfs["container_ref"] + "s") for v in volumes))
        expected_roles = {
            "/": ["System"],
            "/System/Volumes/Data": ["Data"],
            "/System/Volumes/Preboot": ["Preboot"],
            "/System/Volumes/VM": ["VM"],
            "/System/Volumes/Update": ["Update"],
            "/Volumes/Recovery": ["Recovery"],
        }
        for v in volumes:
            self.assertEqual(v["roles"], expected_roles.get(v["mount"], []))
        self.assertIsInstance(doc["partial"], bool)
        self.assertEqual(apfs["partial"], doc["partial"])
        self.assertIsInstance(apfs["sibling_volumes_bytes"], int)
        self.assertGreaterEqual(apfs["sibling_volumes_bytes"], 0)
        self.assertEqual(sum(v["used_bytes"] for v in volumes if not v["is_data"] and v["roles"]), apfs["system_vm_bytes"])
        self.assertEqual(sum(v["used_bytes"] for v in volumes if not v["is_data"] and not v["roles"]), apfs["sibling_volumes_bytes"])
        self.assertEqual(sum(v["used_bytes"] for v in volumes if v["mount"] == "/System/Volumes/Preboot"), apfs["preboot_bytes"])
        self.assertEqual(apfs["container_used_bytes"], apfs["ceiling_bytes"] - apfs["free_bytes"])
        smb_doc = self.invoke("mp_apfs_ledger", "--smbfs-targets")
        self.assertIsInstance(smb_doc["smbfs_targets"], list)
        self.assertTrue(doc["snapshots_complete"])
        self.assertEqual(len(doc["local_snapshots"]), doc["root_snapshot_count"] + doc["data_snapshot_count"])
        self.assertEqual(doc["msu_prepare_update_snapshots"],
                         [s for s in doc["local_snapshots"] if "MSUPrepareUpdate" in s])
        self.assertIsNone(doc["purgeable_bytes"])
        self.assertIn(doc["fda_granted"], (True, False, None))
        with patch.object(apfs_ledger, "_get_apfs_container_for_root", side_effect=AssertionError("diskutil")), \
                patch.object(apfs_ledger, "_tmutil_snapshots", side_effect=AssertionError("tmutil")), \
                patch.object(apfs_ledger, "_parse_mount_fs_types", side_effect=AssertionError("mount")):
            overview = apfs_ledger.get_volume_overview("/")
        self.assertIn("purgeable_bytes", overview)
        if overview["purgeable_bytes"] is not None:
            self.assertGreaterEqual(overview["purgeable_bytes"], 0)
        self.assertTrue(all(v["used_human"] for v in overview["apfs_container"]["volumes"]))
        self.assertFalse(any(v["fs_type"] == "smbfs" for v in overview["other_volumes"]))
        ledger = apfs_ledger.build_closed_ledger(overview, [], 0, 0, 0)
        self.assertEqual(ledger["closure_error_bytes"], 0)
        print("PASS mp_apfs_ledger", json.dumps(dict(
            root_system_vol_included=doc["root_system_vol_included"], mounts=doc["mount_count"],
            unique_slices=len(volumes), deduplicated=doc["duplicate_slices"],
            root_snapshots=doc["root_snapshot_count"], data_snapshots=doc["data_snapshot_count"],
            msu=len(doc["msu_prepare_update_snapshots"]), preboot_bytes=overview["preboot_bytes"],
            purgeable_bytes=overview["purgeable_bytes"], fda_granted=overview["fda_granted"],
            smb_targets=len(overview["smbfs_targets"]), closure_error_bytes=ledger["closure_error_bytes"])))

    def test_live_fd_realpath_and_parent_directory(self):
        directory = self.home / "项目 目录"
        directory.mkdir()
        path = directory / "open file"
        alias = self.home / "alias"
        alias.symlink_to(directory)
        with path.open("wb") as file:
            file.write(b"fixture")
            file.flush()
            for target in (alias / path.name, alias):
                report = self.invoke("mp_locks", target)
                self.assertTrue(report["is_actively_held"])
                self.assertGreater(report["pids_listed"], 0)
                self.assertGreaterEqual(report["matched_fds"], 1)
                self.assertTrue(report["open_file_processes"])
            result = agent_tools.tool_check_active_locks(str(path))
            self.assertEqual(result["source"], "mp_locks")
            self.assertTrue(result["is_actively_held"])
        idle = self.invoke("mp_locks", path)
        self.assertTrue(idle["ok"], idle)
        self.assertFalse(idle["is_actively_held"], idle)
        print("PASS mp_locks", json.dumps(dict(pids=report["pids_listed"], fds=report["fds_checked"],
            active_matches=report["matched_fds"], directory_unknown=report["cross_uid_unknown"],
            idle_single_file=not idle["is_actively_held"])))

    def test_cwd_and_executable(self):
        with subprocess.Popen(["/bin/sleep", "15"], cwd=self.home) as proc:
            try:
                cwd = self.invoke("mp_locks", self.home)
                self.assertGreaterEqual(cwd["cwd_hits"], 1, cwd)
                exe = self.invoke("mp_locks", "/bin/sleep")
                self.assertGreaterEqual(exe["executable_hits"], 1, exe)
                if os.getuid() != os.stat("/bin/sleep").st_uid and exe["eperm_pids"]:
                    self.assertTrue(exe["cross_uid_unknown"])
                    self.assertFalse(exe["ok"])
            finally:
                proc.terminate()

    def test_db_sidecars_count_one_external_pid(self):
        db = self.home / "data.sqlite"
        db.write_bytes(b"fixture")
        wal, shm = Path(str(db) + "-wal"), Path(str(db) + "-shm")
        with wal.open("wb"), shm.open("wb"), db.open("rb"):
            report = self.invoke("mp_locks", "--db", db)
            self.assertEqual(report["external_pids"], 1, report)
        with wal.open("rb"):
            self.assertEqual(self.invoke("mp_locks", "--db", db)["external_pids"], 1)
        self.assertEqual(self.invoke("mp_locks", "--db", db)["external_pids"], 0)
        print("PASS mp_count_external_db_pids DB+WAL+SHM=1 WAL=1 idle=0")

    def test_failed_stat_is_unknown(self):
        missing = self.home / "no-db"
        result = self.invoke("mp_locks", missing)
        self.assertTrue(result["cross_uid_unknown"])
        self.assertTrue(result["is_actively_held"])
        self.assertEqual(result["reason"], "target_unavailable")
        self.assertEqual(self.invoke("mp_locks", "--db", missing)["external_pids"], -1)

    @unittest.skipUnless(shutil.which("clang"), "requires clang for synthetic ledger harness")
    def test_apfs_ledger_roles_partial_and_smb_timeout(self):
        harness = self.home / "ledger_harness.c"
        binary = self.home / "ledger_harness"
        ledger_src = (ROOT / "v2/native/mp_apfs_ledger.c").resolve()
        harness.write_text(f'''
#define _DARWIN_C_SOURCE
#include <errno.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/mount.h>
#include <unistd.h>

static int mock_fail_data = 0;
static int mock_fail_sibling = 0;
static int mock_sleep_access = 0;

static int fake_statfs(const char *path, struct statfs *buf) {{
    if (!strcmp(path, "/System/Volumes/Data")) {{
        memset(buf, 0, sizeof(*buf));
        buf->f_flags = MNT_LOCAL;
        strlcpy(buf->f_fstypename, "apfs", sizeof(buf->f_fstypename));
        strlcpy(buf->f_mntfromname, "/dev/disk3s5", sizeof(buf->f_mntfromname));
        strlcpy(buf->f_mntonname, "/System/Volumes/Data", sizeof(buf->f_mntonname));
        return 0;
    }}
    return statfs(path, buf);
}}

static int fake_getattrlist(const char *path, void *attrList, void *attrBuf, size_t attrBufSize, unsigned int options) {{
    (void)attrList; (void)options;
    if (mock_fail_data && !strcmp(path, "/System/Volumes/Data")) {{ errno = EIO; return -1; }}
    if (mock_fail_sibling && !strcmp(path, "/Volumes/Broken")) {{ errno = EACCES; return -1; }}
    struct __attribute__((packed)) mock_vol_attrs {{
        uint32_t length;
        off_t total, free, used;
        attrreference_t name;
        char payload[128];
    }} out = {{0}};
    const char *label = "Vol";
    off_t used = 0;
    if (!strcmp(path, "/")) {{ label = "Macintosh HD"; used = 10000; }}
    else if (!strcmp(path, "/System/Volumes/Data")) {{ label = "Data"; used = 50000; }}
    else if (!strcmp(path, "/System/Volumes/Preboot")) {{ label = "Preboot"; used = 2000; }}
    else if (!strcmp(path, "/System/Volumes/VM")) {{ label = "VM"; used = 3000; }}
    else if (!strcmp(path, "/System/Volumes/Update")) {{ label = "Update"; used = 4000; }}
    else if (!strcmp(path, "/Volumes/Recovery")) {{ label = "Recovery"; used = 500; }}
    else if (!strcmp(path, "/Volumes/Preboot")) {{ label = "FakePreboot"; used = 7777; }}
    else if (!strcmp(path, "/Volumes/Scratch")) {{ label = "Scratch"; used = 8888; }}
    else {{ errno = ENOENT; return -1; }}
    out.total = 200000;
    out.free = 100000;
    out.used = used;
    size_t nlen = strlen(label) + 1;
    out.name.attr_dataoffset = (int32_t)(sizeof(attrreference_t));
    out.name.attr_length = (uint32_t)nlen;
    memcpy(out.payload, label, nlen);
    out.length = (uint32_t)(offsetof(struct mock_vol_attrs, payload) + nlen);
    if (out.length > attrBufSize) {{ errno = ERANGE; return -1; }}
    memcpy(attrBuf, &out, out.length);
    return 0;
}}

static int fake_access(const char *path, int mode) {{
    (void)mode;
    if (mock_sleep_access && !strcmp(path, "/Volumes/SleepingNAS")) {{
        sleep(5);
        return 0;
    }}
    if (!strcmp(path, "/Volumes/AwakeNAS")) return 0;
    errno = EACCES;
    return -1;
}}

#define statfs(p, b) fake_statfs((p), (b))
#define getattrlist fake_getattrlist
#define access fake_access
#define main ledger_main
#include "{ledger_src}"
#undef main
#undef access
#undef getattrlist
#undef statfs

static void add_vol(struct statfs *t, int *n, const char *from, const char *on) {{
    struct statfs *m = &t[(*n)++];
    memset(m, 0, sizeof(*m));
    m->f_flags = MNT_LOCAL;
    strlcpy(m->f_fstypename, "apfs", sizeof(m->f_fstypename));
    strlcpy(m->f_mntfromname, from, sizeof(m->f_mntfromname));
    strlcpy(m->f_mntonname, on, sizeof(m->f_mntonname));
}}

int main(int argc, char **argv) {{
    (void)ledger_main;
    if (argc == 2 && !strcmp(argv[1], "timeout")) {{
        mock_sleep_access = 1;
        struct statfs awake = {{0}}, asleep = {{0}};
        strlcpy(awake.f_fstypename, "smbfs", sizeof(awake.f_fstypename));
        strlcpy(awake.f_mntonname, "/Volumes/AwakeNAS", sizeof(awake.f_mntonname));
        strlcpy(asleep.f_fstypename, "smbfs", sizeof(asleep.f_fstypename));
        strlcpy(asleep.f_mntonname, "/Volumes/SleepingNAS", sizeof(asleep.f_mntonname));
        int ok_awake = smb_candidate(&awake, true) ? 1 : 0;
        int ok_asleep = smb_candidate(&asleep, true) ? 1 : 0;
        printf("{{\\"awake\\":%d,\\"asleep\\":%d}}\\n", ok_awake, ok_asleep);
        return 0;
    }}
    struct statfs table[16];
    int n = 0;
    if (argc == 2 && !strcmp(argv[1], "partial")) {{
        mock_fail_sibling = 1;
        add_vol(table, &n, "/dev/disk3s9", "/Volumes/Broken");
    }}
    if (argc == 2 && !strcmp(argv[1], "fail_data")) mock_fail_data = 1;
    add_vol(table, &n, "/dev/disk3s1s1", "/");
    add_vol(table, &n, "/dev/disk3s5", "/System/Volumes/Data");
    add_vol(table, &n, "/dev/disk3s2", "/System/Volumes/Preboot");
    add_vol(table, &n, "/dev/disk3s6", "/System/Volumes/VM");
    add_vol(table, &n, "/dev/disk3s4", "/System/Volumes/Update");
    add_vol(table, &n, "/dev/disk3s3", "/Volumes/Recovery");
    add_vol(table, &n, "/dev/disk3s7", "/Volumes/Preboot");
    add_vol(table, &n, "/dev/disk3s8", "/Volumes/Scratch");
    int rc = ledger(table, n);
    if (rc != 0) puts("{{\\"ok\\":false}}");
    return rc;
}}
''')
        cc = subprocess.run(
            ["clang", "-O1", "-std=c11", "-Wall", "-Wextra", "-Werror",
             f"-I{ROOT / 'v2/native'}", "-DSMB_ACCESS_TIMEOUT_MS=250",
             str(harness), "-framework", "CoreFoundation", "-o", str(binary)],
            capture_output=True, text=True,
        )
        self.assertEqual(cc.returncode, 0, cc.stderr)
        # 1. Exact role matching + separate sibling_volumes_bytes
        p_full = subprocess.run([str(binary)], check=True, capture_output=True, text=True, timeout=10)
        doc = json.loads(p_full.stdout)
        self.assertTrue(doc["ok"])
        self.assertFalse(doc["partial"])
        apfs = doc["apfs_container"]
        self.assertEqual(apfs["system_vm_bytes"], 10000 + 2000 + 3000 + 4000 + 500)
        self.assertEqual(apfs["preboot_bytes"], 2000)  # /Volumes/Preboot NOT counted as Preboot!
        self.assertEqual(apfs["sibling_volumes_bytes"], 7777 + 8888)
        by_mount = {v["mount"]: v for v in apfs["volumes"]}
        self.assertEqual(by_mount["/System/Volumes/Preboot"]["roles"], ["Preboot"])
        self.assertEqual(by_mount["/Volumes/Preboot"]["roles"], [])
        self.assertEqual(by_mount["/Volumes/Scratch"]["roles"], [])
        self.assertEqual(by_mount["/Volumes/Recovery"]["roles"], ["Recovery"])

        # 2. Non-essential sibling read_volume() error -> ok=true, partial=true, valid JSON
        p_part = subprocess.run([str(binary), "partial"], check=True, capture_output=True, text=True, timeout=10)
        part = json.loads(p_part.stdout)
        self.assertTrue(part["ok"])
        self.assertTrue(part["partial"])
        self.assertTrue(part["apfs_container"]["partial"])
        self.assertNotIn("/Volumes/Broken", {v["mount"] for v in part["apfs_container"]["volumes"]})

        # 3. Essential Data volume error -> fails ledger
        p_fail = subprocess.run([str(binary), "fail_data"], capture_output=True, text=True, timeout=10)
        self.assertEqual(p_fail.returncode, 1)
        self.assertFalse(json.loads(p_fail.stdout)["ok"])

        # 4. Bounded SMB access probe aborts sleeping NAS well before 5s sleep
        t0 = time.monotonic()
        p_smb = subprocess.run([str(binary), "timeout"], check=True, capture_output=True, text=True, timeout=5)
        elapsed = time.monotonic() - t0
        smb_res = json.loads(p_smb.stdout)
        self.assertEqual(smb_res, {"awake": 1, "asleep": 0})
        self.assertLess(elapsed, 2.0)
        self.assertIn("#define SMB_ACCESS_TIMEOUT_MS 1500", ledger_src.read_text())
        print(f"PASS mp_apfs_ledger exact roles, sibling_volumes_bytes, partial=true, SMB timeout ({elapsed*1000:.0f}ms)")


if __name__ == "__main__":
    unittest.main()
