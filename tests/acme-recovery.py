"""Exercise Acme hangup and reload without using the user's real home."""
import ctypes as C
import runpy
import signal
import subprocess as sp
import sys
import time
from pathlib import Path

fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))
root = Path(sys.argv[1]).resolve()
b = root / "bin"


def check_recovery(screen, env, cwd, action):
    env.update(PLAN9_DISPLAY="x11", HOME=str(cwd), home=str(cwd))
    (cwd / "file").write_bytes(b"first line\n")
    dump = cwd / "acme.dump"
    dump.write_bytes(b"stale session")
    for restoring in (False, True):
        if restoring:
            # Upstream can leave its dead service socket behind on exit.
            (cwd / "restored").mkdir(mode=0o700)
            env["NAMESPACE"] = str(cwd / "restored")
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
                if action == "hangup":
                    p.send_signal(signal.SIGHUP)
                else:
                    # This private display contains only the editor. Locate
                    # its mapped window before requesting its destruction.
                    screen.move(120, 110)
                    for _ in range(60):
                        window = C.c_ulong(screen.pointer_state()[2])
                        if window.value and screen.snapshot("editor").color(1, 3) == "eaffff":
                            break
                        time.sleep(.05)
                    else:
                        raise RuntimeError("Acme did not map its window")
                    if action == "destroy":
                        screen.x.XDestroyWindow(screen.display, window)
                    else:
                        # rio Delete disconnects a client without WM_DELETE_WINDOW.
                        screen.x.XKillClient(screen.display, window)
                    screen.x.XSync(screen.display, 0)
                assert p.wait(timeout=8) == 1
                assert b"win -n check /bin/cat" in dump.read_bytes()
                assert b"unsaved note" in dump.read_bytes()
            else:
                data = sp.check_output([b / "9p", "read", "acme/1/body"],
                                       cwd=cwd, env=env, timeout=4)
                assert data == b"first line\nunsaved note\n", data
                assert (cwd / "file").read_bytes() == b"first line\n"
<<<<<<< HEAD
                print("Acme hangup, atomic replacement and dirty file and win reload passed")
=======
                print(f"Acme {action}, atomic replacement and dirty reload passed")
>>>>>>> 80f1d43
        finally:
            if child is not None:
                child.terminate()
                child.wait(timeout=5)
            if p.poll() is None:
                p.terminate()
                p.wait(timeout=5)


for action in ("hangup", "destroy", "disconnect"):
    with fixture["private_display"](root) as (screen, env, cwd):
        check_recovery(screen, env, cwd, action)
