"""Run the Zig client's interleaved input test against both X11 servers."""
import ctypes as C
import time
import os
from pathlib import Path
import runpy
import select
import subprocess as sp
import tempfile

private_display = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))["private_display"]
plan9 = Path(os.environ["PLAN9"]).resolve()
ported = Path(os.environ.get("NINE", "zig-out/bin/9")).resolve().with_name("devdraw")
with tempfile.TemporaryDirectory() as tmp:
    client = Path(tmp) / "client"
    sp.run(["zig", "test", "src/drawclient_test.zig", "-lc", "--test-filter",
            "input multiplexing on isolated X11", "--test-no-exec",
            f"-femit-bin={client}"], check=True)
    for server in (plan9 / "bin/devdraw", ported):
        with private_display(plan9) as (screen, env, cwd):
            screen.move(900, 600)
            x, display = screen.x, screen.display
            x.XDefaultRootWindow.restype = C.c_ulong
            root = C.c_ulong(x.XDefaultRootWindow(display))
            x.XSelectInput(display, root, 4)  # ButtonPressMask
            x.XSync(display, 0)
            env.update(PLAN9_DISPLAY="x11", P9_TEST_INPUT_SERVER=str(server))
            with sp.Popen([client], stdout=sp.PIPE, cwd=cwd, env=env) as proc:
                try:
                    if not select.select([proc.stdout], [], [], 10)[0] or proc.stdout.readline() != b"ready\n":
                        raise RuntimeError(f"{server} did not finish initial resize")
                    screen.type("\uffe9XX1F680z")  # Alt, Unicode compose, trailing key
                    event = (C.c_long * 24)()
                    if not x.XCheckTypedWindowEvent(display, root, 4, C.byref(event)):
                        raise RuntimeError(f"{server} did not forward the mouse press")
                    focus, revert = C.c_ulong(), C.c_int()
                    x.XGetInputFocus(display, C.byref(focus), C.byref(revert))
                    x.XGetImage.restype = C.c_void_p

                    def move(px, py):
                        x.XWarpPointer(display, 0, focus, 0, 0, 0, 0, px, py)
                        x.XSync(display, 0)

                    def pixel(px, py):
                        image = C.c_void_p(x.XGetImage(display, focus, px, py, 1, 1, C.c_ulong(-1), 2))
                        if not image:
                            raise RuntimeError("missing sweep image")
                        value = x.XGetPixel(image, 0, 0) & 0xffffff
                        x.XDestroyImage(image)
                        return value

                    for step in (b"sweep", b"cancel"):
                        if not select.select([proc.stdout], [], [], 10)[0] or proc.stdout.readline().strip() != step:
                            raise RuntimeError(f"{server} did not begin {step!r}")
                        move(146, 118)
                        screen.button(3, True)
                        move(20, 30)
                        deadline = time.monotonic() + 3
                        while pixel(20, 60) != 0xff0000 and time.monotonic() < deadline:
                            time.sleep(.02)
                        for px, py in ((20, 60), (23, 60), (145, 60), (80, 30), (80, 117)):
                            assert pixel(px, py) == 0xff0000, (server, step, px, py)
                        assert pixel(24, 60) == pixel(146, 60) == 0
                        if step == b"cancel":
                            screen.button(1, True)
                            screen.button(3, False)
                            screen.button(1, False)
                        else:
                            screen.button(3, False)
                    if proc.wait(timeout=10):
                        raise RuntimeError(f"{server} failed input test")
                finally:
                    if proc.poll() is None:
                        proc.kill()
