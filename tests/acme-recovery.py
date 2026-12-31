"""Exercise Acme hangup and reload without using the user's real home."""
import runpy
import signal
import subprocess as sp
import sys
import time
from pathlib import Path

fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))
root = Path(sys.argv[1]).resolve()
b = root / "bin"
with fixture["private_display"](root) as (_, env, cwd):
    env.update(PLAN9_DISPLAY="x11", HOME=str(cwd), home=str(cwd))
    (cwd / "file").write_bytes(b"first line\n")
    dump = cwd / "acme.dump"
    dump.write_bytes(b"stale session")
    for restoring in (False, True):
        args = ["-l", str(dump)] if restoring else ["-c1", "file"]
        p = sp.Popen([b / "acme", "-W", "800x600", *args], cwd=cwd, env=env)
        child = None
        try:
            for _ in range(100):
                if (Path(env["NAMESPACE"]) / "acme").is_socket():
                    break
                time.sleep(.05)
            else:
                raise RuntimeError("No editor service")
            if not restoring:
                child = sp.Popen([b / "win", "-n", "check", "/bin/cat"], cwd=cwd,
                                 env=env, start_new_session=True)
            for _ in range(100):
                index = sp.check_output([b / "9p", "read", "acme/index"],
                                        cwd=cwd, env=env, timeout=4)
                if bytes(cwd / "-check") + b" Del Snarf | Look Send" in index:
                    break
                time.sleep(.05)
            else:
                raise RuntimeError(("missing win client", restoring, index))
            if not restoring:
                sp.run([b / "9p", "write", "acme/1/body"], input=b"unsaved note\n",
                       cwd=cwd, env=env, timeout=4, check=True)
                p.send_signal(signal.SIGHUP)
                assert p.wait(timeout=8) == 1
                assert b"win -n check /bin/cat" in dump.read_bytes()
                assert b"unsaved note" in dump.read_bytes()
            else:
                data = sp.check_output([b / "9p", "read", "acme/1/body"],
                                       cwd=cwd, env=env, timeout=4)
                assert data == b"first line\nunsaved note\n", data
                assert (cwd / "file").read_bytes() == b"first line\n"
                print("Acme hangup, atomic replacement and dirty file and win reload passed")
        finally:
            if child is not None:
                child.terminate()
                child.wait(timeout=5)
            if p.poll() is None:
                p.terminate()
                p.wait(timeout=5)
