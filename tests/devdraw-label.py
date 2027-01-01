"""Read raw X11 properties for devdraw labels larger than a core X request."""
import ctypes as C
import os
from pathlib import Path
import runpy
import select
import subprocess as sp

wire = runpy.run_path(str(Path(__file__).with_name("devdraw-queue.py")))
packet, string = wire["packet"], wire["string"]


def exercise(server, screen, env, cwd, title):
    proc = sp.Popen([server], stdin=sp.PIPE, stdout=sp.PIPE, cwd=cwd, env=env)
    x, display = screen.x, screen.display
    window = C.c_ulong()

    def request(kind, body):
        proc.stdin.write(packet(1, kind, body))
        proc.stdin.flush()
        if not select.select([proc.stdout], [], [], 5)[0]:
            raise TimeoutError(server)
        if proc.stdout.read(6) != packet(1, kind + 1):
            raise AssertionError((server, kind))

    def check(atom, expected):
        ty, n, after = C.c_ulong(), C.c_ulong(), C.c_ulong()
        fmt, data = C.c_int(), C.c_void_p()
        status = x.XGetWindowProperty(display, window, atom, 0, 1 << 18, 0, 31, C.byref(ty),
                                      C.byref(fmt), C.byref(n), C.byref(after), C.byref(data))
        try:
            if (status or ty.value != 31 or fmt.value != 8 or after.value or
                    C.string_at(data, n.value) != expected):
                raise AssertionError((server, atom, n.value, len(expected)))
        finally:
            if data.value:
                x.XFree(data)

    try:
        request(14, string(b"210x150\0suffix") + string(title))
        request(24, b"")
        x.XGetInputFocus(display, C.byref(window), C.byref(C.c_int()))
        name = title.split(b"\0")[0] + b"\0"
        for i, text in enumerate((title, b"short\0ignored", b"x" * 300000 + b"end", b"")):
            if i:
                request(12, string(text))
            check(39, text.split(b"\0")[0])  # WM_NAME
            check(37, text.split(b"\0")[0])  # WM_ICON_NAME
            check(34, name)  # WM_COMMAND
            check(67, name * 2)  # WM_CLASS
    finally:
        proc.stdin.close()
        try:
            proc.wait(timeout=5)
        except sp.TimeoutExpired:
            proc.kill()
            proc.wait()
            raise
        proc.stdout.close()


if __name__ == "__main__":
    plan9 = Path(os.environ["PLAN9"]).resolve()
    for server in (plan9 / "bin/devdraw", Path(os.environ.get("NINE", "zig-out/bin/9")).resolve().with_name("devdraw")):
        with wire["private_display"](plan9) as (screen, env, cwd):
            env["PLAN9_DISPLAY"] = "x11"
            for label in (b"init\0suffix", b"a" * 1023 + "λ".encode() + b"b" * 15000):
                exercise(server, screen, env, cwd, label)
            print(server, "passed")
