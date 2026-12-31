"""Probe default plumber startup in a disposable group and namespace."""
import getpass
import os
from pathlib import Path
import signal
import subprocess as sp
import sys
import tempfile
import time

root = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory() as tmp:
    ns = Path(tmp) / "ns"
    ns.mkdir(mode=0o700)
    marker = Path(tmp) / "owner"
    recorder = Path(tmp) / "capture"
    recorder.write_text('#!/bin/sh\nprintf "%s\\n" "$PPID" > "$HOME/owner"\n')
    recorder.chmod(0o700)
    rules = Path(tmp) / "rules"
    rules.write_text(f"data is test\nplumb start {recorder}\n")
    env = dict(HOME=tmp, home=tmp, PLAN9=str(root), USER=getpass.getuser(),
               NAMESPACE=str(ns), PATH=str(root / "bin") + os.pathsep + os.environ["PATH"])
    cmd = [root / "bin/plumber"] if len(sys.argv) == 2 else [root / "bin/9", "plumber"]
    launcher = sp.Popen([*cmd, "-p", rules], env=env, cwd=tmp, process_group=0)
    try:
        if launcher.wait(timeout=4) != 0:
            raise AssertionError("could not start plumber")
        if not (ns / "plumb").is_socket():
            raise AssertionError("launcher exited before posting its service")
        sp.run([root / "bin/plumb", "test"], cwd=tmp, env=env, check=True, timeout=4)
        for _ in range(100):
            if marker.exists() and marker.read_text().strip():
                break
            time.sleep(.03)
        if os.getpgid(int(marker.read_text())) not in (launcher.pid, int(marker.read_text())):
            raise AssertionError("unrelated process")
        print("Background plumber served a private request after launcher exit")
    finally:
        # Only terminate processes in this test's own process groups.
        if marker.exists() and marker.read_text().strip():
            pid = int(marker.read_text())
            if os.getpgid(pid) in (launcher.pid,pid):
                os.kill(pid, signal.SIGTERM)
        try:
            os.killpg(launcher.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        launcher.wait(timeout=4)
