#!/usr/bin/env python3
"""Send a single cancellation to an isolated FVM PID or process group."""

import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path


def wait_for(condition, description):
    deadline = time.monotonic() + 10
    while not condition():
        if time.monotonic() >= deadline:
            raise RuntimeError(f"Timed out waiting for {description}")
        time.sleep(0.01)


def flutter():
    # Record *every* delivery, including signals received during cleanup.
    with open("signals", "wb", buffering=0) as received:
        def record(number, _):
            os.write(received.fileno(), bytes([number]))

        for sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
            signal.signal(sig, record)
        Path("ready").write_text(f"{os.getppid()} {os.getpgrp()}")
        wait_for(lambda: received.tell() > 0, "cancellation")
        time.sleep(0.6)
        Path("clean").touch()
    return 37  # FVM must return 128 + signal, not the child's status.


def run(dart, kernel, target, name, stdin='pipe'):
    sig = getattr(signal, name)
    with tempfile.TemporaryDirectory(prefix="fvm_signal_") as root:
        flutter_path = Path(root, "flutter")
        shutil.copyfile(__file__, flutter_path)
        flutter_path.chmod(0o755)
        ready = Path(root, "ready")
        received = Path(root, "signals")
        env = dict(
            os.environ,
            HOME=root,
            FVM_CACHE_PATH=root + "/cache",
            PATH=root + os.pathsep + os.environ["PATH"],
            FVM_SIGNAL_TARGET=target,
        )
        parent = subprocess.Popen(
            [dart, kernel, "flutter", "run"],
            cwd=root,
            env=env,
            stdin=subprocess.PIPE if stdin == "pipe" else subprocess.DEVNULL,
            start_new_session=True,
        )
        try:
            wait_for(lambda: ready.exists() and ready.stat().st_size, "child startup")
            assert ready.read_text() == f"{parent.pid} {parent.pid}"
            if target == "group":
                # Let the child handle the group signal before FVM runs.
                # Otherwise the kernel can coalesce an erroneous second signal.
                parent.send_signal(signal.SIGSTOP)
                wait_for(
                    lambda: os.waitpid(parent.pid, os.WUNTRACED | os.WNOHANG)[0],
                    "parent stop",
                )
                os.killpg(parent.pid, sig)
                wait_for(lambda: received.stat().st_size, "group delivery")
                parent.send_signal(signal.SIGCONT)
            else:
                parent.send_signal(sig)

            status = parent.wait(timeout=10)
            assert status == 128 + sig, status
            assert Path(root, "clean").exists(), "FVM exited before child cleanup"
            deliveries = list(received.read_bytes())
            assert deliveries == [sig], deliveries
            try:
                os.killpg(parent.pid, 0)
            except ProcessLookupError:
                return 0
            raise AssertionError("child process group survived FVM")
        except BaseException:
            try:
                os.killpg(parent.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            parent.wait(timeout=5)
            raise
        finally:
            if parent.stdin:
                parent.stdin.close()


if __name__ == "__main__":
    sys.exit(flutter() if sys.argv[1] == "run" else run(*sys.argv[1:]))
