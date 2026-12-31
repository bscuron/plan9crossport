"""Exercise faces only on a private Xvfb display with synthetic messages."""
import ctypes as C
from pathlib import Path
import runpy
import select
import subprocess as sp
import sys
import time

fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))
root = Path(sys.argv[1]).resolve()
tools = root / "bin"


def check(value, message):
    if not value:
        raise RuntimeError(message)


with fixture["private_display"](root) as (screen, env, cwd):
    env["PLAN9_DISPLAY"] = "x11"
    processes = []

    def start(*args):
        proc = sp.Popen([tools / args[0], *args[1:]], env=env, cwd=cwd)
        processes.append(proc)
        return proc

    def wait_for(test, description):
        for _ in range(100):
            if test():
                return
            time.sleep(.05)
        raise RuntimeError(description)

    def listing():
        return sp.check_output([tools / "xshove"], env=env, cwd=cwd, timeout=4)

    def title():
        return sp.check_output(["xprop", "-id", hex(window.value), "WM_NAME"],
                               cwd=cwd, env=env, timeout=4)

    def resize(width, height):
        screen.x.XMoveResizeWindow(screen.display, window, 30, 40, width, height)
        screen.x.XSync(screen.display, 0)
        time.sleep(.3)
        return screen.snapshot(f"faces-{width}-{height}")

    def visible(shot, col, row):
        x, y = 33 + 54 * col, 43 + 84 * row
        return any(shot.color(x+i, y+j) != "ffffff" for i in range(48) for j in range(48))

    try:
        (cwd / "inbox").write_text("".join(
            f"From {name} Mon Jan 02 01:02:03 UTC 2006\n"
            f"From: {name}@example.invalid\nSubject: {name}\n\ntext\n"
            for name in ("one", "two", "three")))
        faces = start("faces", "-i", "-m", "inbox", "-W", "54x84")
        wait_for(lambda: b"faces" in listing(), "faces did not open")
        window = C.c_ulong(int(listing().split()[0], 16))
        shot = resize(108, 168)
        check(visible(shot, 0, 0) and visible(shot, 1, 0) and visible(shot, 0, 1),
              "resize did not reveal all three faces")
        check(not visible(shot, 1, 1), "unexpected fourth face")
        resize(12, 20)
        shot = resize(162, 84)
        check(visible(shot, 2, 0), "could not restore after tiny size")
        screen.click(3, 160, 58)
        wait_for(lambda: b"one@example.invalid" in title(), "stale cell hit testing")
        print("Faces resize, reflow and hit testing passed")

        def quit_faces():
            screen.x.XSetInputFocus(screen.display, window, 1, 0)
            screen.type("q")
            check(faces.wait(timeout=4) == 0, "unclean exit from faces")

        quit_faces()
        (cwd / "rules").write_text("plumb to seemail\nplumb to showmail\n")
        start("plumber", "-f", "-p", "rules")
        wait_for((Path(env["NAMESPACE"]) / "plumb").is_socket, "private plumber")
        receiver = sp.Popen([tools / "9p", "read", "plumb/showmail"], env=env,
                            cwd=cwd, stdout=sp.PIPE)
        processes.append(receiver)

        def receive():
            check(select.select([receiver.stdout], [], [], 3)[0], "missing showmail message")
            return receiver.stdout.read1(4096)

        wait_for(lambda: sp.run([tools / "plumb", "-d", "showmail", "ready"],
                                env=env, cwd=cwd, stderr=sp.DEVNULL, timeout=4).returncode == 0,
                 "showmail subscriber")
        check(receive().endswith(b"\n5\nready"), "wrong showmail port")

        def notice(kind, path, digest=""):
            attrs = f"mailtype={kind} sender=aa@example.invalid"
            if digest:
                attrs += f" digest={digest}"
            sp.run([tools / "plumb", "-d", "seemail", "-a", attrs, path],
                   cwd=cwd, env=env, timeout=4, check=True)

        def count(n):
            time.sleep(.3)
            shot = screen.snapshot(f"faces-{n}")
            check([visible(shot, i, 0) for i in range(3)] == [i < n for i in range(3)],
                  f"expected {n} live faces")

        for history in (False, True):
            faces = start("faces", "-W", "162x84", *(["-h"] if history else []))
            wait_for(lambda: b"faces" in listing(), "no live faces")
            window = C.c_ulong(int(listing().split()[0], 16))
            resize(162, 84)
            notice("new", "Mail/other/1", "other")
            count(0)
            notice("new", "Mail/mbox/1", "one")
            notice("new", "/mail/fs/mbox/2", "two")
            notice("new", "Mail/mbox/3", "two")
            count(2)
            screen.click(3, 55, 58)
            frame = receive()
            check(frame == b"faces\nshowmail\n/\ntext\ndigest=two\n11\nMail/mbox/2",
                  f"wrong showmail message {frame!r}")
            notice("delete", "Mail/mbox/2", "wrong")
            count(2)
            notice("delete", "Mail/mbox/2", "two")
            count(2 if history else 1)
            if history:
                screen.click(3, 55, 58)
                check(not select.select([receiver.stdout], [], [], .3)[0],
                      "deleted face still opens mail")
                screen.click(1, 55, 58)
            else:
                notice("delete", "Mail/mbox/1")
            count(0)
            quit_faces()
        print("Faces seemail, showmail, digest matching and history passed")
    finally:
        for proc in reversed(processes):
            if proc.poll() is None:
                proc.terminate()
            proc.wait(timeout=4)
