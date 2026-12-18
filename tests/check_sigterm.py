"""Deliver real SIGTERM only to freshly spawned fixture processes."""
import selectors
import signal
import subprocess
import sys
import time

for mode, marker in (("pre-ui", "stopped"), ("ui", "terminated"), ("watchdog", "")):
    child = subprocess.Popen([sys.argv[1], mode], stdout=subprocess.PIPE, text=True)
    try:
        with selectors.DefaultSelector() as selector:
            selector.register(child.stdout, selectors.EVENT_READ)
            if not selector.select(timeout=10) or child.stdout.readline().strip() != "ready":
                raise RuntimeError(f"{mode}: fixture failed to start")
        started = time.monotonic()
        child.send_signal(signal.SIGTERM)
        output, _ = child.communicate(timeout=6)
        elapsed = time.monotonic() - started
        if child.returncode != 0 or output.strip() != marker:
            raise RuntimeError(f"{mode}: exit {child.returncode}, output {output!r}")
        if mode == "watchdog" and not 2.9 <= elapsed <= 5.5:
            raise RuntimeError(f"unexpected watchdog duration {elapsed}")
        print(f"PASS SIGTERM {mode}: exit {child.returncode} ({elapsed:.3f}s)")
    finally:
        if child.poll() is None:
            child.kill()
            child.wait()

# This mode starts and signals children of its own, checking that they do not
# inherit the caught or ignored SIGTERM of the application.
mode, marker = "child-sigterm", "child-sigterm-ok"
started = time.monotonic()
child = subprocess.run([sys.argv[1], mode], stdout=subprocess.PIPE, text=True, timeout=20)
if child.returncode != 0 or child.stdout.strip() != marker:
    raise RuntimeError(f"{mode}: exit {child.returncode}, output {child.stdout!r}")
print(f"PASS SIGTERM {mode}: exit {child.returncode} ({time.monotonic() - started:.3f}s)")
