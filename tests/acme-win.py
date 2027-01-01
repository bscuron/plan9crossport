"""Compare win's editable input and Send on a private Xvfb display.

Run with python3 tests/acme-win.py "$PLAN9" or a Zig installation prefix.
"""
import ctypes as C
import os
from pathlib import Path
import runpy
import signal
import subprocess as sp
import sys
import time

private_display = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))["private_display"]


def exercise(prefix, mode="cooked"):
    prefix = prefix.resolve()
    tools = prefix / "bin"
    with private_display(prefix) as (screen, env, cwd):
        env["PLAN9_DISPLAY"] = "x11"
        (cwd / "file").write_text("file\n")
        opts = dict(cwd=cwd, env=env)
        font = prefix / "font/lucm/unicode.9.font"
        editor = sp.Popen([tools / "acme", "-b", "-c1", "-W", "800x600", "-f", font, "file"],
                          start_new_session=True, **opts)
        child = None

        def read(leaf):
            return sp.check_output([tools / "9p", "read", "acme/2/" + leaf], timeout=4, **opts)

        def write(leaf, data):
            sp.run([tools / "9p", "write", "acme/2/" + leaf], input=data,
                   timeout=4, check=True, **opts)

        def expect(body):
            for _ in range(50):
                actual = read("body")
                if actual == body:
                    return
                time.sleep(.05)
            raise AssertionError((body, actual))

        try:
            for _ in range(100):
                windows = sp.check_output([tools / "xshove"], timeout=4, **opts).splitlines()
                if windows and (cwd / "ns/acme").exists():
                    break
                time.sleep(.1)
            else:
                raise AssertionError("Acme failed to start")
            window = C.c_ulong(int(windows[-1].split()[0], 16))
            screen.x.XSetInputFocus(screen.display, window, 1, 0)
            screen.x.XSync(screen.display, 0)
            script = (r"stty echo; printf '\033];work/\007run\n'; while ! test -f trigger; do sleep .1; done; "
                      r"printf '\033];work/-host\007delay\n'; "
                      'while read l; do echo "got-$l"; done')
            if mode == "raw":
                script = "stty -echo; echo 'nocook cook'; while read x; do echo got-$x; done"
            elif mode == "prompt":
                script = "stty -echo; printf 'Enter passphrase: '; read discard; stty echo; echo ok; read done"
            elif mode == "interrupt":
                script = "stty -a >modes; echo run; stty raw -echo; exec /bin/dd bs=1 of=typed 2>/dev/null"
            elif mode == "output":
                script = r"stty -opost; printf 'start\r\nabc\b \bD\r\r\nold\rnew\r\n'; read done"
            child = sp.Popen([tools / "win", "-n", "test", "/bin/sh", "-c", script],
                             start_new_session=True, **opts)
            for _ in range(100):
                if b"/-test " in sp.check_output([tools / "9p", "read", "acme/index"],
                                                 timeout=4, **opts):
                    break
                time.sleep(.05)
            if mode == "output":
                expect(b"start\nabcD\n\nnew\n")
                return
            initial = {"raw": b"nocook cook\n", "prompt": b"Enter passphrase: "}.get(mode, b"run\n")
            expect(initial)
            time.sleep(.3)
            shot = screen.snapshot("terminal")
            # The two editors divide vertical space differently.
            top = max(y for y in range(1, 590)
                      if shot.color(500, y) == "ffffea" and shot.color(500, y - 1) != "ffffea")
            if mode == "prompt":
                screen.click(1, 18, 460)
                screen.type("xy")
                expect(initial)
                screen.type("\n")
                expect(initial + b"ok\n")
                screen.type("z")
                expect(initial + b"ok\nz")
                return
            if mode == "interrupt":
                modes = (cwd / "modes").read_bytes()
                assert b"echo" in modes.split(), modes
                assert b"intr = ^?" in modes and b"erase = ^H" in modes, modes
                screen.click(1, 18, 460)
                screen.type("ab")
                expect(b"run\nab")
                key = screen.x.XKeysymToKeycode(screen.display, C.c_ulong(0xffff))
                for down in (1, 0):
                    screen.xt.XTestFakeKeyEvent(screen.display, key, down, C.c_ulong(20))
                screen.x.XSync(screen.display, 0)
                time.sleep(.3)
                # DEL itself disappears, leaving the partial line editable.
                expect(b"run\nab")
                screen.type("z\n")
                expect(b"run\nabz\n")
                assert (cwd / "typed").read_bytes() == b"\x7fabz\n"
                # Ctrl-C discards the partial line but retains its transcript.
                screen.type("xy")
                for symbol, down in ((0xffe3, 1), (ord("c"), 1), (ord("c"), 0), (0xffe3, 0)):
                    key = screen.x.XKeysymToKeycode(screen.display, C.c_ulong(symbol))
                    screen.xt.XTestFakeKeyEvent(screen.display, key, down, C.c_ulong(20))
                screen.x.XSync(screen.display, 0)
                screen.type("w\n")
                expect(b"run\nabz\nxy\x03w\n")
                assert (cwd / "typed").read_bytes() == b"\x7fabz\n\x7fw\n"
                return
            if mode == "raw":
                screen.click(2, 22, top + 5)
                # A newline in the transcript must leave nocook active.
                screen.click(1, 17 + 11 * 9, top + 5)
                screen.type("\n")
                initial += b"\n"
                expect(initial)
                screen.click(1, 18, 460)
                screen.type("ab")
                expect(initial)
                screen.type("\n")
                expect(initial + b"got-ab\n")
                # A newline returns to cooked input. An explicit cook
                # command restores it before a newline too.
                screen.type("c")
                expect(initial + b"got-ab\nc")
                screen.click(2, 22, top + 5)
                screen.click(2, 85, top + 5)
                screen.click(1, 18, 460)
                screen.type("d")
                expect(initial + b"got-ab\ncd")
                return
            assert read("tag").startswith(b"work/-test ")
            screen.click(1, 18, 460)
            screen.type("ab")
            expect(b"run\nab")
            (cwd / "trigger").touch()
            expect(b"run\ndelay\nab")
            assert read("tag").startswith(b"work/-host ")
            screen.type("cd\n")
            body = b"run\ndelay\nabcd\ngot-abcd\n"
            expect(body)
            screen.click(2, 22, top + 5)
            expect(body + b"run\ngot-run\n")
            write("addr", b"#0,#3")
            write("ctl", b"dot=addr\n")
            screen.click(2, 19 + 9 * read("tag").index(b"Send"), top - 8)
            expect(body + 2 * b"run\ngot-run\n")
        finally:
            (cwd / "trigger").touch()
            for process in (child, editor):
                if process is not None and process.poll() is None:
                    os.killpg(process.pid, signal.SIGTERM)
                    process.wait(timeout=5)


if __name__ == "__main__":
    exercise(Path(sys.argv[1]))
    exercise(Path(sys.argv[1]), "raw")
    exercise(Path(sys.argv[1]), "interrupt")
    exercise(Path(sys.argv[1]), "prompt")
    exercise(Path(sys.argv[1]), "output")
    print("Acme win interrupted typing, B2 echo, Send, raw input and output corrections passed")
