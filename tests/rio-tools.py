"""Compare winwatch, xshove and rio restart on an isolated X11 server."""
import os
from pathlib import Path
import runpy
import shlex
import subprocess as sp
import sys
import time

fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))


def exercise(root):
    with fixture["private_display"](Path(os.environ["PLAN9"])) as (s, env, cwd):
        env["PLAN9_DISPLAY"] = "x11"
        procs = []

        def start(*args):
            proc = sp.Popen(args, cwd=cwd, env=env)
            procs.append(proc)
            time.sleep(.5)
            return proc

        def shove(*args):
            return sp.check_output([root / "bin/xshove", *args], env=env, cwd=cwd, timeout=5)

        try:
            start("xmessage", "-name", "alpha", "-geometry", "200x110+100+60", "one")
            assert b"101,61,301,171 " in shove()
            launcher = cwd / "rio"
            launcher.symlink_to(root / "bin/rio")
            manager = start(launcher)
            assert b"100,60,300,170 " in shove()
            replacement = cwd / "replacement"
            replacement.write_text('#!/bin/sh\necho yes >restarted\nexec '
                                   + shlex.quote(str(root / "bin/rio")) + ' "$@"\n')
            replacement.chmod(0o700)
            replacement.replace(launcher)
            start(root / "bin/rio", "restart").wait(timeout=5)
            assert (cwd / "restarted").is_file()
            assert b"100,60,300,170 " in shove()
            start(root / "bin/rio", "exit").wait(timeout=5)
            manager.wait(timeout=5)
            assert b"101,61,301,171 " in shove()

            shove("alpha", "0200x0120@01400,0110")
            assert b"769,73,897,153 " in shove()
            shove("alpha", "0x80x0x50@0x410,0x30")
            assert b"1041,49,1169,129 " in shove()
            assert sp.run([root / "bin/xshove", "alpha", "08,09"], cwd=cwd, env=env,
                          capture_output=True, timeout=5).returncode

            start(root / "bin/winwatch", "-n")
            for _ in range(25):
                if b"0,0,900,600 " in shove():
                    break
                time.sleep(.1)
            else:
                raise RuntimeError("Wrong winwatch startup geometry")
            time.sleep(.4)
            before = s.snapshot("watch")
            assert before.color(70, 200) == before.color(890, 599) == "eaffff"
            start("xmessage", "-name", "beta", "-geometry", "110x50+1100+200", "two")
            for i in range(18):
                s.move(90, 120+i*2)
            after = s.snapshot("watch-change")
            assert any(before.row(0, y, 200) != after.row(0, y, 200) for y in range(100))
        finally:
            for proc in reversed(procs):
                if proc.poll() is None:
                    proc.terminate()
                    proc.wait(timeout=5)


if __name__ == "__main__":
    exercise(Path(sys.argv[1]).absolute())
