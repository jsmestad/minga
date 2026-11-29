#!/usr/bin/env python3
"""Diagnostic only: ask LaunchServices to key a waiting PreviewHost window."""

import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time


def private_processes(binary):
    result = subprocess.run(["/usr/sbin/lsof", "-nP", "-t", "-a", "-d", "txt", "--", str(binary)],
                            capture_output=True, text=True, timeout=3)
    if result.returncode not in (0, 1) or result.stderr.strip():
        raise RuntimeError(f"Cannot verify private bundle processes: {result.stderr.strip()}")
    return [int(pid) for pid in result.stdout.splitlines()]


def stop_private_processes(binary):
    for sig in (signal.SIGTERM, signal.SIGKILL):
        pids = private_processes(binary)
        if not pids:
            return
        for pid in pids:
            try:
                os.kill(pid, sig)
            except ProcessLookupError:
                pass
        deadline = time.monotonic() + 2
        while time.monotonic() < deadline:
            if not private_processes(binary):
                return
            time.sleep(0.05)
    survivors = private_processes(binary)
    if survivors:
        raise RuntimeError(f"Private preview did not exit: {survivors}")


def stop_process(process):
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=2)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


def main(original, output):
    output.mkdir(parents=True, exist_ok=True)
    private = Path(tempfile.mkdtemp(prefix="minga-drawable-activation-")).resolve()
    bundle = private / original.name
    binary = bundle / "Contents/MacOS/PreviewHost"
    try:
        shutil.copytree(original, bundle, symlinks=True)
        if binary.is_symlink():
            raise RuntimeError("PreviewHost must be a private executable, not a symlink")
        ready = private / "ready"
        log_path = output / "AgentChromeView.log"
        env = dict(os.environ, MINGA_NATIVE_ACTIVATION_DIAGNOSTIC="activate", PREVIEW_ACTIVATION_READY=str(ready),
                   PREVIEW_EAGER_LAYOUT="1", PREVIEW_VIEW="AgentChromeView", PREVIEW_AGENT_WIDTH="1200",
                   PREVIEW_THEME="doom-one", PREVIEW_OUTPUT_NAME="AgentChromeView", PREVIEW_OUTPUT_DIR=str(output),
                   PREVIEW_BUILD_CONFIGURATION="Debug", LC_ALL="en_US.UTF-8", TZ="UTC")
        with log_path.open("wb") as trace, subprocess.Popen([str(binary)], env=env, stdout=trace,
                                                            stderr=subprocess.STDOUT) as preview:
            opener = None
            try:
                deadline = time.monotonic() + 10
                while not ready.is_file() and preview.poll() is None and time.monotonic() < deadline:
                    time.sleep(0.01)
                if not ready.is_file() or ready.read_text() != str(preview.pid) or preview.poll() is not None:
                    print(f"No waiting-drawable activation receipt from original PID {preview.pid}", file=sys.stderr)
                    return 1
                print(f"Opening isolated bundle for original waiting PID {preview.pid}", flush=True)
                opener = subprocess.Popen(["/usr/bin/open", "-W", str(bundle)], env=env)
                return preview.wait(timeout=10)
            finally:
                stop_process(preview)
                try:
                    if opener is not None:
                        try:
                            opener.wait(timeout=2)
                        except subprocess.TimeoutExpired:
                            stop_private_processes(binary)
                            opener.wait(timeout=2)
                        if opener.returncode:
                            raise RuntimeError(f"LaunchServices open returned {opener.returncode}")
                finally:
                    if opener is not None:
                        stop_process(opener)
    finally:
        try:
            if binary.is_file() and not binary.is_symlink():
                stop_private_processes(binary)
        except Exception:
            print(f"Private process exit was not verified; retained {private}", file=sys.stderr, flush=True)
            raise
        shutil.rmtree(private)
        print(f"Private executable processes exited; trace: {output / 'AgentChromeView.log'}", flush=True)


if __name__ == "__main__":
    sys.exit(main(*(Path(arg).resolve() for arg in sys.argv[1:])))
