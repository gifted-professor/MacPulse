"""Exercise service commands with an isolated HOME, synthetic PID and fake launchd.
Functions of the build script are checked one by one. Nothing here builds or installs."""
import fcntl
import os
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
import threading
import unittest


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "service/macpulse-service.sh"
BUILD = ROOT / "v2/scripts/build_v2.sh"
LABEL = "com.giftedprofessor.macpulse"
STUBS = r"""
defaults() {
    if [[ "${1:-}" == read && $# -eq 2 && -n "${defaults_dump:-}" ]]; then
        printf '%s\n' "$defaults_dump"
        return 0
    fi
    if [[ "${3:-}" == apiPort && -n "${probe_port:-}" ]]; then
        echo "$probe_port"
        return 0
    fi
    if [[ "${3:-}" == enableLocalAPI && -n "${enable_local_api:-}" ]]; then
        echo "$enable_local_api"
        return 0
    fi
    return 1
}
pgrep() { echo "UNEXPECTED_PGREP" >&2; return 99; }
sleep() { :; }
open() { return 1; }
ps() {
    if [[ "${1:-}" == "-ww" && "${2:-}" == "-p" ]]; then
        echo "${3} 1 0.5 40960 01:23 /Applications/MacPulse.app/Contents/MacOS/MacPulse"
        return 0
    fi
    echo "$UID 99999992 /unrelated/MacPulse"
    if [[ "$state" == foreign ||
          ( "$state" == managed && -e "$HOME/starting" && ! -e "$HOME/observed" ) ]]; then
        echo "$((UID+1)) 99999991 /Applications/MacPulse.app/Contents/MacOS/MacPulse"
        touch "$HOME/observed"
        return
    fi
    if [[ "$state" != stopped && "$state" != idle_job && "$state" != draining ]]; then
        # crash_loop: the first PID is seen once, then launchd has started another.
        if [[ -n "${crash_loop:-}" && -e "$HOME/first_pid_seen" ]]; then
            echo "$UID 99999993 /Applications/MacPulse.app/Contents/MacOS/MacPulse"
            return
        fi
        touch "$HOME/first_pid_seen"
        echo "$UID 99999991 /Applications/MacPulse.app/Contents/MacOS/MacPulse"
    fi
}
launchctl() {
    echo "launchctl $*" >> "$HOME/events"
    case "$1" in
        print)
            if [[ "$state" == draining ]]; then
                local left=0
                [[ -f "$HOME/drain_left" ]] && left="$(cat "$HOME/drain_left")"
                if (( left > 0 )); then
                    echo $((left - 1)) > "$HOME/drain_left"
                    echo 'state = exiting'
                    return 0
                fi
                state=stopped
                return 113
            fi
            if [[ "$state" == idle_job ]]; then
                echo 'state = waiting'
                return 0
            fi
            [[ "$state" == managed || "$state" == stuck_job ]] || return 113
            echo 'pid = 99999991'
            ;;
        bootout)
            if [[ "$state" != managed && "$state" != idle_job && "$state" != stuck_job ]]; then return 1; fi
            local live="$HOME/Library/LaunchAgents/com.giftedprofessor.macpulse.plist"
            if [[ -f "$live" ]]; then cp "$live" "$HOME/plist_at_bootout"; fi
            if [[ "${bootout_failures:-0}" -gt 0 ]]; then
                bootout_failures=$((bootout_failures - 1))
                return 5
            fi
            if [[ "$state" == stuck_job ]]; then state=stuck; return 0; fi
            if [[ "${bootout_polls:-0}" -gt 0 ]]; then
                echo "${bootout_polls}" > "$HOME/drain_left"
                state=draining
            elif [[ "$state" == idle_job ]]; then
                state=stopped
            else
                state=leaving
            fi
            ;;
        enable) return 0 ;;
        bootstrap)
            [[ "$state" == stopped ]] || return 1
            [[ -z "${bootstrap_rc:-}" ]] || return "$bootstrap_rc"
            state=managed
            if [[ -n "${never_starts:-}" ]]; then state=idle_job; fi ;;
        *) return 1 ;;
    esac
}
kill() {
    echo "kill $*" >> "$HOME/events"
    [[ "$2" == 99999991 ]] || return 1
    case "$1" in
        -0) if [[ "$state" == leaving ]]; then
                state=stopped
                # A clean exit after a refused bootout leaves the job registered.
                if [[ -n "${bootout_failures:-}" ]]; then state=idle_job; fi
                return 0
            fi
            [[ "$state" != stopped && "$state" != draining && "$state" != idle_job ]] ;;
        -TERM) [[ "$state" == stuck || "$state" == stuck_job ]] || state=leaving ;;
        -KILL) state=stopped ;;
    esac
}
source "$@"
"""


def functions(script, *names):
    """Source text of single shell functions."""
    text = script.read_text()
    return "\n".join(re.search(rf"^{name}\(\) \{{\n.*?^\}}$", text, re.M | re.S).group() for name in names) + "\n"


class ServiceTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="MacPulse home & ")
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.log = self.home / "Library/Logs/MacPulse"
        self.plist = self.home / "Library/LaunchAgents" / (LABEL + ".plist")
        self.events = self.home / "events"

    def service(self, state, *args, probe_port="", extra_env=None):
        env = {
            "HOME": str(self.home),
            "PATH": os.environ["PATH"],
            "state": state,
            "probe_port": str(probe_port),
        }
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            ["/bin/bash", "-ec", STUBS, "fixture", str(SCRIPT), *args],
            env=env,
            capture_output=True, text=True, timeout=90,
        )

    def test_hub_status(self):
        requests = []

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                requests.append(self.path)
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b'{"local_api":true,"tailscale_api":true,"tailscale_ip":"127.0.0.1"}')

        with HTTPServer(("127.0.0.1", 0), Handler) as server:
            thread = threading.Thread(target=server.serve_forever, args=(0.05,), daemon=True)
            thread.start()
            try:
                disabled = self.service("stopped", "status", probe_port=server.server_port)
                self.assertEqual(disabled.returncode, 0, disabled.stderr)
                self.assertIn("本地 API 已关闭", disabled.stdout)
                self.assertEqual(requests, [])
                run = self.service("stopped", "status", probe_port=server.server_port,
                                   extra_env={"enable_local_api": "1"})
            finally:
                server.shutdown()
                thread.join(timeout=3)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertNotIn("UNEXPECTED_PGREP", run.stderr)
        self.assertEqual(requests, ["/health", "/health"])
        self.assertIn(f"本机 API (127.0.0.1:{server.server_port}): HTTP 200", run.stdout)
        self.assertIn(f"Tailscale API (127.0.0.1:{server.server_port}): HTTP 200 OK", run.stdout)

    def test_install_restart(self):
        self.log.mkdir(parents=True)
        self.log.chmod(0o755)
        run = self.service("managed", "install-agent", "--bootstrap")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(self.log.stat().st_mode & 0o777, 0o700)
        data = plistlib.loads(self.plist.read_bytes())
        self.assertEqual(data["KeepAlive"], {"SuccessfulExit": False})
        self.assertEqual(data["StandardErrorPath"], str(self.log / "macpulse.err.log"))
        self.assertEqual(data["StandardOutPath"], str(self.log / "macpulse.out.log"))
        events = self.events.read_text()
        self.assertLess(events.index("bootout"), events.index("kill -0"))
        self.assertLess(events.index("kill -0"), events.index("launchctl enable"))
        self.assertLess(events.index("launchctl enable"), events.index("launchctl bootstrap"))
        self.assertNotIn("-KILL", events)
        self.assertNotIn("99999992", events)
        # Old plists are migrated before restarting, retaining any local options.
        data.update(KeepAlive=False, CustomSetting=123)
        self.plist.write_bytes(plistlib.dumps(data))
        self.events.unlink()
        run = self.service("managed", "restart")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stdout.count("MacPulse 已停止"), 1)
        data = plistlib.loads(self.plist.read_bytes())
        self.assertEqual(data["CustomSetting"], 123)
        self.assertEqual(data["KeepAlive"], {"SuccessfulExit": False})
        events = self.events.read_text()
        self.assertEqual(events.count("launchctl bootout"), 1)
        self.assertLess(events.index("launchctl enable"), events.index("launchctl bootstrap"))

    def test_bootstrap_uid_transition_but_never_stop_foreign_process(self):
        (self.home / "starting").touch()
        run = self.service("stopped", "install-agent", "--bootstrap")
        self.assertEqual(run.returncode, 0, run.stderr)
        run = self.service("stopped", "start")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertTrue((self.home / "observed").exists())
        self.assertIn("99999991", run.stdout)
        for cmd in ("start", "stop"):
            run = self.service("foreign", cmd)
            self.assertNotEqual(run.returncode, 0)
            self.assertIn("another session", run.stderr)
        self.assertNotIn("kill ", self.events.read_text())

    def test_unmanaged_timeout(self):
        run = self.service("stuck", "stop")
        self.assertEqual(run.returncode, 0, run.stderr)
        events = self.events.read_text()
        self.assertIn("kill -TERM 99999991", events)
        self.assertGreaterEqual(events.split("kill -KILL")[0].count("kill -0"), 50)
        self.assertEqual(events.count("kill -KILL 99999991"), 1)
        self.assertNotIn("99999992", events)

    def test_reject_symlink_logs(self):
        self.log.parent.mkdir(parents=True)
        self.log.symlink_to(self.home, target_is_directory=True)
        run = self.service("managed", "install-agent", "--bootstrap")
        self.assertNotEqual(run.returncode, 0)
        self.assertFalse(self.plist.exists())
        self.assertFalse(self.events.exists())

    def test_bootout_waits_for_113(self):
        run = self.service("stopped", "install-agent")
        self.assertEqual(run.returncode, 0, run.stderr)
        # Normal draining: bootout succeeds, launchctl print returns 0 three times before 113.
        run = self.service("managed", "restart", extra_env={"bootout_polls": "3"})
        self.assertEqual(run.returncode, 0, run.stderr)
        events = self.events.read_text()
        between = events.split("launchctl bootout", 1)[1].split("launchctl enable", 1)[0]
        # 3 draining polls + 1 final poll returning 113 = at least 4 print calls before enable.
        self.assertGreaterEqual(between.count("launchctl print"), 4)
        self.assertLess(events.index("launchctl enable"), events.index("launchctl bootstrap"))
        self.assertEqual(run.stdout.count("MacPulse 已停止"), 1)

        # Stuck draining (>50 polls without returning 113): cmd_stop must fail closed.
        self.events.unlink()
        run = self.service("managed", "stop", extra_env={"bootout_polls": "80"})
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("未在超时内完成卸载", run.stderr)

    def test_start_bootouts_idle_job_once(self):
        run = self.service("stopped", "install-agent")
        self.assertEqual(run.returncode, 0, run.stderr)
        run = self.service("idle_job", "start")
        self.assertEqual(run.returncode, 0, run.stderr)
        events = self.events.read_text()
        self.assertEqual(events.count("launchctl bootout"), 1)
        self.assertLess(events.index("launchctl bootout"), events.index("launchctl enable"))
        self.assertLess(events.index("launchctl enable"), events.index("launchctl bootstrap"))
        self.assertEqual(run.stdout.count("MacPulse 已停止"), 1)

    def test_api_port_validation(self):
        cases = [
            ("", "18791"),
            ("abc", "18791"),
            ("0", "18791"),
            ("-1", "18791"),
            ("80", "18791"),
            ("1023", "18791"),
            ("1024", "1024"),
            ("01879", "1879"),
            ("18791", "18791"),
            ("65535", "65535"),
            ("65536", "18791"),
            ("99999999999999", "18791"),
            ("18791;id", "18791"),
        ]
        probe_script = (
            'defaults() { [[ "${3:-}" == apiPort && -n "${raw_port:-}" ]] && printf "%s\\n" "$raw_port"; }\n'
            'eval "$(sed -n "/^read_api_port()/,/^}/p" "$1")"\n'
            'LABEL="com.giftedprofessor.macpulse"\n'
            'read_api_port\n'
        )
        for raw, expected in cases:
            with self.subTest(raw=raw):
                res = subprocess.run(
                    ["/bin/bash", "-ec", probe_script, "fixture", str(SCRIPT)],
                    env={"PATH": os.environ["PATH"], "raw_port": raw},
                    capture_output=True, text=True, timeout=10,
                )
                self.assertEqual(res.returncode, 0, res.stderr)
                self.assertEqual(res.stdout.strip(), expected)

    def test_status_local_api_disabled_redaction_symlink_and_app_pids(self):
        requests = []

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                requests.append(self.path)
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b'{"local_api":true}')

        self.plist.parent.mkdir(parents=True, exist_ok=True)
        self.plist.symlink_to(self.home / "missing.plist")
        defaults_dump = "\n".join([
            "{",
            '    apiToken = "super-secret-token";',
            '    quotaProxyURL = "http://alice:p@ssw0rd@proxy.example.com:8080/api";',
            '    plainProxyURL = "http://127.0.0.1:7890";',
            "}",
        ])
        with HTTPServer(("127.0.0.1", 0), Handler) as server:
            thread = threading.Thread(target=server.serve_forever, args=(0.05,), daemon=True)
            thread.start()
            try:
                run = self.service(
                    "managed", "status",
                    probe_port=server.server_port,
                    extra_env={"enable_local_api": "0", "defaults_dump": defaults_dump},
                )
            finally:
                server.shutdown()
                thread.join(timeout=3)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertNotIn("UNEXPECTED_PGREP", run.stderr)
        self.assertEqual(requests, [])
        self.assertIn("本地 API 已关闭 (enableLocalAPI=0)", run.stdout)
        self.assertIn("99999991", run.stdout)
        self.assertNotIn("99999992", run.stdout)
        self.assertIn("是软链接", run.stdout)
        self.assertNotIn("super-secret-token", run.stdout)
        self.assertNotIn("p@ssw0rd", run.stdout)
        self.assertIn("apiToken = <redacted>;", run.stdout)
        self.assertIn('quotaProxyURL = "http://<redacted>@proxy.example.com:8080/api";', run.stdout)
        self.assertIn('plainProxyURL = "http://127.0.0.1:7890";', run.stdout)

    def test_agent_plist_corrupt_sync_permissions_and_cleanup(self):
        # 1) Corrupt live plist (malformed XML and invalid binary) in status: clean warning, no traceback.
        self.plist.parent.mkdir(parents=True, exist_ok=True)
        for bad_bytes in (b"<plist><broken", b"\x00\x01not-a-plist"):
            self.plist.write_bytes(bad_bytes)
            run = self.service("stopped", "status", extra_env={"enable_local_api": "0"})
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertNotIn("Traceback", run.stderr)
            self.assertNotIn("Traceback", run.stdout)
            self.assertIn("存在差异或无法解析", run.stdout)

        # 2) agent_plist sync enforces 0644 on destination (e.g. git-tracked plist).
        run = self.service("stopped", "install-agent")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.plist.chmod(0o600)
        temp_repo = self.home / "repo_copy.plist"
        sync_script = (
            functions(SCRIPT, "resolve_python3", "run_python3", "agent_plist") +
            'LABEL="com.giftedprofessor.macpulse"\n'
            'REPO_PLIST="$2"\n'
            'LIVE_PLIST="$3"\n'
            'agent_plist sync\n'
        )
        res = subprocess.run(
            ["/bin/bash", "-ec", sync_script, "fixture", str(SCRIPT), str(temp_repo), str(self.plist)],
            env={"HOME": str(self.home), "PATH": os.environ["PATH"]},
            capture_output=True, text=True, timeout=10,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(temp_repo.stat().st_mode & 0o777, 0o644)
        synced = plistlib.loads(temp_repo.read_bytes())
        self.assertEqual(synced["StandardOutPath"], "~/Library/Logs/MacPulse/macpulse.out.log")

        # 3) Failed replace (dest is a directory) unlinks temp file cleanly with no traceback.
        fail_dir = self.home / "fail_parent"
        dest_as_dir = fail_dir / "dest.plist"
        dest_as_dir.mkdir(parents=True)
        fail_script = (
            functions(SCRIPT, "resolve_python3", "run_python3", "agent_plist") +
            'LABEL="com.giftedprofessor.macpulse"\n'
            'REPO_PLIST="$2"\n'
            'LIVE_PLIST="$3"\n'
            'agent_plist install\n'
        )
        res = subprocess.run(
            ["/bin/bash", "-ec", fail_script, "fixture", str(SCRIPT), str(temp_repo), str(dest_as_dir)],
            env={"HOME": str(self.home), "PATH": os.environ["PATH"]},
            capture_output=True, text=True, timeout=10,
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertNotIn("Traceback", res.stderr)
        self.assertEqual(list(fail_dir.iterdir()), [dest_as_dir])

    def test_post_start_health_wait(self):
        requests = []

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                requests.append(self.path)
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b'{"local_api":true}')

        run = self.service("stopped", "install-agent")
        self.assertEqual(run.returncode, 0, run.stderr)
        with HTTPServer(("127.0.0.1", 0), Handler) as server:
            thread = threading.Thread(target=server.serve_forever, args=(0.05,), daemon=True)
            thread.start()
            try:
                run = self.service(
                    "stopped", "start",
                    probe_port=server.server_port,
                    extra_env={"MACPULSE_FORCE_HEALTH_WAIT": "1", "enable_local_api": "1"},
                )
                self.assertEqual(run.returncode, 0, run.stderr)
                self.assertEqual(requests, ["/health"])

                requests.clear()
                run = self.service(
                    "stopped", "start",
                    probe_port=server.server_port,
                    extra_env={"MACPULSE_FORCE_HEALTH_WAIT": "1", "enable_local_api": "0"},
                )
                self.assertEqual(run.returncode, 0, run.stderr)
                self.assertEqual(requests, [])
            finally:
                server.shutdown()
                thread.join(timeout=3)

    def test_install_agent_rejects_unknown_arguments(self):
        for args in (("--bootstap",), ("--bootstrap", "now"), ("",)):
            with self.subTest(args=args):
                run = self.service("managed", "install-agent", *args)
                self.assertEqual(run.returncode, 2, run.stderr)
                self.assertIn("未知参数", run.stderr)
        self.assertFalse(self.plist.exists())
        self.assertFalse(self.events.exists())

    def test_install_agent_stops_the_old_job_before_replacing_its_plist(self):
        run = self.service("stopped", "install-agent")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertFalse(self.events.exists())  # without --bootstrap nothing is stopped
        data = plistlib.loads(self.plist.read_bytes())
        data["CustomSetting"] = 123
        self.plist.write_bytes(plistlib.dumps(data))
        run = self.service("managed", "install-agent", "--bootstrap")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(plistlib.loads((self.home / "plist_at_bootout").read_bytes())["CustomSetting"], 123)
        self.assertNotIn("CustomSetting", plistlib.loads(self.plist.read_bytes()))

        # A plist that cannot be replaced is noticed while MacPulse still runs.
        self.events.unlink()
        self.plist.unlink()
        self.plist.symlink_to(self.home / "elsewhere.plist")
        run = self.service("managed", "install-agent", "--bootstrap")
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("拒绝覆盖软链", run.stderr)
        self.assertFalse(self.events.exists())

    def test_failed_starts_return_an_error(self):
        run = self.service("stopped", "install-agent")
        self.assertEqual(run.returncode, 0, run.stderr)
        for args in (("install-agent", "--bootstrap"), ("start",), ("restart",)):
            for env, code, message in (
                ({"never_starts": "1"}, 1, "未检测到 MacPulse 启动"),
                ({"crash_loop": "1"}, 1, "启动后随即退出"),
                ({"bootstrap_rc": "5"}, 5, ""),
            ):
                with self.subTest(args=args, env=env):
                    (self.home / "first_pid_seen").unlink(missing_ok=True)
                    run = self.service("stopped", *args, extra_env=env)
                    self.assertEqual(run.returncode, code, run.stdout + run.stderr)
                    self.assertIn(message, run.stderr)
                    self.assertNotIn("已启动 MacPulse", run.stdout)

    def test_refused_bootout_sends_sigterm_and_retries(self):
        # launchd refuses twice. The managed process must still get SIGTERM, and
        # the job, idle once the process has left, must be gone in the end.
        run = self.service("managed", "stop", extra_env={"bootout_failures": "2"})
        self.assertEqual(run.returncode, 0, run.stderr)
        events = self.events.read_text()
        self.assertEqual(events.count("kill -TERM 99999991"), 1)
        self.assertEqual(events.count("launchctl bootout"), 3)
        self.assertNotIn("-KILL", events)
        self.assertTrue(events.rstrip().splitlines()[-1].startswith("launchctl print"))

        # A successful bootout signals the process itself.
        self.events.unlink()
        run = self.service("managed", "stop")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertNotIn("kill -TERM", self.events.read_text())

        # SIGKILL looks like a crash to KeepAlive. The job has to go first.
        self.events.unlink()
        run = self.service("stuck_job", "stop", extra_env={"bootout_failures": "1"})
        self.assertEqual(run.returncode, 0, run.stderr)
        events = self.events.read_text()
        self.assertEqual(events.count("launchctl bootout"), 2)
        self.assertLess(events.rindex("launchctl bootout"), events.index("kill -KILL"))

        # Never unloadable: report it instead of claiming success.
        run = self.service("managed", "stop", extra_env={"bootout_failures": "999"})
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("未在超时内完成卸载", run.stderr)
        self.assertNotIn("MacPulse 已停止", run.stdout)

    def test_lock_serializes_changes(self):
        lock = self.home / ".cache/macpulse/.service.lock"
        quick = {"MACPULSE_LOCK_TIMEOUT": "0.2"}
        run = self.service("managed", "stop")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(lock.stat().st_mode & 0o777, 0o600)
        self.assertEqual(lock.parent.stat().st_mode & 0o777, 0o700)
        self.assertRegex(lock.read_text(), r"^PID \d+ stop\n$")
        self.events.unlink()
        with lock.open("r+") as held:
            fcntl.flock(held, fcntl.LOCK_EX)
            for args in (("start",), ("stop",), ("restart",), ("build-install", "--help"),
                         ("install-agent", "--bootstrap"), ("sync-agent",)):
                with self.subTest(args=args):
                    run = self.service("managed", *args, extra_env=quick)
                    self.assertNotEqual(run.returncode, 0)
                    self.assertRegex(run.stderr, r"正在进行（PID \d+ stop）")
            self.assertFalse(self.events.exists())
            self.assertFalse(self.plist.exists())
            for args in (("status",), ("logs",)):
                run = self.service("managed", *args, extra_env={"enable_local_api": "0", **quick})
                self.assertEqual(run.returncode, 0, run.stderr)
        # Left by a process that has ended, the file itself blocks nothing.
        run = self.service("managed", "stop", extra_env=quick)
        self.assertEqual(run.returncode, 0, run.stderr)
        lock.unlink()
        lock.symlink_to(self.home / "target")
        run = self.service("managed", "stop", extra_env=quick)
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("不安全的锁文件", run.stderr)
        self.assertFalse((self.home / "target").exists())

    def test_build_install_keeps_the_lock_and_its_exit_code(self):
        # A copy of the service script next to a stand-in for build_v2.sh, which
        # calls back into it like the real one. sync-agent never uses launchctl.
        repo = self.home / "repo"
        (repo / "service").mkdir(parents=True)
        (repo / "v2/scripts").mkdir(parents=True)
        script = shutil.copy(SCRIPT, repo / "service")
        shutil.copy(SCRIPT.with_name(LABEL + ".plist"), repo / "service")
        self.assertEqual(self.service("stopped", "install-agent").returncode, 0)
        build = repo / "v2/scripts/build_v2.sh"
        build.write_text('echo "build $*"\nbash "$(dirname "$0")/../../service/macpulse-service.sh" sync-agent\n'
                         'exit "${build_rc:-0}"\n')

        def run(**env):
            return subprocess.run(
                ["/bin/bash", "-ec", STUBS, "fixture", script, "build-install", "--allow-dr-change"],
                env={"HOME": str(self.home), "PATH": os.environ["PATH"], "state": "stopped",
                     "MACPULSE_LOCK_TIMEOUT": "0.2", **env},
                capture_output=True, text=True, timeout=60)

        result = run()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("build --install --allow-dr-change", result.stdout)
        self.assertIn("已同步", result.stdout)
        self.assertIn("已启动 MacPulse", result.stdout)
        self.events.unlink()
        result = run(build_rc="3")
        self.assertEqual(result.returncode, 3)
        self.assertFalse(self.events.exists())  # a failed build starts nothing

    def test_log_rotation(self):
        limit = 5 * 1024 * 1024
        out, err = self.log / "macpulse.out.log", self.log / "macpulse.err.log"
        old = self.log / "macpulse.out.log.1"
        self.log.mkdir(parents=True)

        def fill():
            for path, size in ((out, limit + 1), (err, limit)):
                path.write_bytes(b"new")
                os.truncate(path, size)
                path.chmod(0o644)
            old.write_bytes(b"older")

        fill()
        run = self.service("stopped", "install-agent")  # MacPulse may be running and writing
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(old.read_bytes(), b"older")
        for state, args in (("managed", ("install-agent", "--bootstrap")), ("stopped", ("start",)),
                            ("managed", ("restart",))):
            with self.subTest(args=args):
                fill()
                run = self.service(state, *args)
                self.assertEqual(run.returncode, 0, run.stderr)
                self.assertFalse(out.exists())
                self.assertEqual(old.stat().st_size, limit + 1)
                self.assertEqual(old.stat().st_mode & 0o777, 0o600)
                self.assertEqual(err.stat().st_size, limit)
                self.assertFalse((self.log / "macpulse.err.log.1").exists())
        fill()
        old.unlink()
        old.symlink_to(self.home)
        run = self.service("stopped", "start")
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("不安全的日志路径", run.stderr)
        self.assertEqual(out.stat().st_size, limit + 1)

    def test_python_is_resolved_like_the_app_does(self):
        source = functions(SCRIPT, "resolve_python3")
        app = (ROOT / "v2/ui/MPJSONTask.m").read_text()
        app = app[app.index("MPResolvePythonPath(void) {"):]
        app = app[:app.index("\n}\n")]
        paths = list(dict.fromkeys(re.findall(r'"(/[^"]+/python3)"', app)))
        self.assertEqual(len(paths), 5)
        self.assertEqual(list(dict.fromkeys(re.findall(r"/\S+/python3\b", source))), paths)
        homebrew, local, tools, xcode, shim = paths
        root = self.home / "root"
        source = re.sub(r"(?<![\w.])(/\S+/python3)\b", lambda m: '"$root"' + m[1], source)

        def resolve(*present):
            shutil.rmtree(root, ignore_errors=True)
            for path in present:
                target = root / path.lstrip("/")
                target.parent.mkdir(parents=True)
                target.touch(mode=0o755)
            run = subprocess.run(["/bin/bash", "-ec", source + "resolve_python3"], capture_output=True, text=True,
                                 env={"root": str(root), "PATH": "/nonexistent"}, timeout=10)
            return run.returncode, run.stdout.strip().removeprefix(str(root))

        self.assertEqual(resolve(*paths), (0, homebrew))
        self.assertEqual(resolve(local, tools, shim), (0, local))
        self.assertEqual(resolve(tools, shim), (0, shim))
        self.assertEqual(resolve(xcode, shim), (0, shim))
        self.assertEqual(resolve(shim), (1, ""))  # would open the installer


class BuildScriptTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="MacPulse build & ")
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        self.dest = self.dir / "Applications/MacPulse.app"
        self.dest.parent.mkdir()

    def bash(self, source, **env):
        return subprocess.run(["/bin/bash", "-euo", "pipefail", "-c", source], cwd=self.dir,
                              env={"PATH": os.environ["PATH"], "DEST": str(self.dest), **env},
                              capture_output=True, text=True, timeout=30)

    def bundle(self, path, requirement=None, sign=True):
        shutil.rmtree(path, ignore_errors=True)
        (path / "Contents/MacOS").mkdir(parents=True)
        (path / "Contents/Info.plist").write_bytes(plistlib.dumps(
            {"CFBundleIdentifier": LABEL, "CFBundleExecutable": "MacPulse", "CFBundlePackageType": "APPL"}))
        shutil.copyfile("/usr/bin/true", path / "Contents/MacOS/MacPulse")
        (path / "Contents/MacOS/MacPulse").chmod(0o755)
        if sign:
            # An explicit requirement stands in for one derived from a certificate.
            explicit = [f"-r=designated => {requirement}"] if requirement else []
            subprocess.run(["codesign", "--force", "--sign", "-", *explicit, path], check=True, capture_output=True)
        else:
            subprocess.run(["codesign", "--remove-signature", path], check=True, capture_output=True)

    def test_designated_requirement_continuity(self):
        first = f'identifier "{LABEL}" and certificate leaf[subject.CN] = "Apple Development: A"'
        second = first.replace("Development: A", "Development: B")
        stage = self.dir / "stage.app"
        source = functions(BUILD, "designated_requirement", "check_dr_downgrade")

        def check(installed, staged, *, install="1", adhoc="0", change="0", early=False, sign_id="cert"):
            if installed is None:
                shutil.rmtree(self.dest, ignore_errors=True)
            else:
                self.bundle(self.dest, installed or None, sign=installed != "unsigned")
            self.bundle(stage, staged or None)
            call = "check_dr_downgrade" + ("" if early else ' "$STAGE"')
            return self.bash(source + call, STAGE=str(stage), INSTALL=install, ALLOW_ADHOC=adhoc,
                             ALLOW_DR_CHANGE=change, SIGN_ID=sign_id)

        allowed = [
            ((None, first), {}), ((first, first), {}), ((first, second), {"install": "0"}),
            ((first, second), {"change": "1"}), ((first, ""), {"change": "1"}), ((first, ""), {"adhoc": "1"}),
            (("", ""), {}), (("", first), {}), (("unsigned", first), {"change": "1"}),
            ((first, second), {"early": True}),  # not signed yet, compared once staged
            ((first, ""), {"early": True, "sign_id": "-", "adhoc": "1"}),
        ]
        blocked = [
            ((first, second), {}), ((first, second), {"adhoc": "1"}), ((first, ""), {}),
            (("unsigned", first), {}), ((first, ""), {"early": True, "sign_id": "-"}),
        ]
        for code, cases in ((0, allowed), (1, blocked)):
            for pair, options in cases:
                with self.subTest(installed=pair[0], staged=pair[1], **options):
                    run = check(*pair, **options)
                    self.assertEqual(run.returncode, code, run.stdout + run.stderr)
                    if code:
                        self.assertIn("已中止安装", run.stderr)
        run = check(first, second)
        self.assertIn("Development: A", run.stderr)
        self.assertIn("Development: B", run.stderr)

        # The staged comparison precedes everything that touches the installed app.
        text = BUILD.read_text()
        order = ['ditto "$APP" "$STAGE"', 'check_dr_downgrade "$STAGE"', "macpulse-service.sh\" stop",
                 'mv "$DEST" "$BACKUP"', 'mv "$STAGE" "$DEST"']
        positions = [text.rindex(step) for step in order]
        self.assertEqual(positions, sorted(positions))

    def test_build_directory_never_leads_to_the_installed_app(self):
        source = functions(BUILD, "check_build_dir") + 'BUILD_DIR="${BUILD_DIR%/}"\ncheck_build_dir'
        self.dest.mkdir()
        (self.dir / "alias").symlink_to(self.dest.parent)
        (self.dir / "linked").mkdir()
        (self.dir / "linked/MacPulse.app").symlink_to(self.dest)
        apps = str(self.dest.parent)
        for good in ("build/v2", "build/release", str(self.dir / "out"), str(self.dir / "out") + "/"):
            with self.subTest(build_dir=good):
                run = self.bash(source, BUILD_DIR=good)
                self.assertEqual(run.returncode, 0, run.stderr)
        for bad in ("/", "build/../..", apps, apps + "/", apps + "/sub", "Applications", "alias", "linked"):
            with self.subTest(build_dir=bad):
                self.assertEqual(self.bash(source, BUILD_DIR=bad).returncode, 2)

    def test_version_has_one_source(self):
        version = (ROOT / "VERSION").read_text().strip()
        self.assertRegex(version, r"^\d+\.\d+\.\d+$")
        self.assertTrue((ROOT / "README.md").read_text().startswith(f"# MacPulse v{version} "))
        text = BUILD.read_text()
        self.assertNotIn(version, text)
        self.assertIn('"-DMP_APP_VERSION=\\"$APP_VERSION\\""', text)
        self.assertRegex(text, r"<key>CFBundleShortVersionString</key>\s*<string>\$APP_VERSION</string>")


if __name__ == "__main__":
    unittest.main()
