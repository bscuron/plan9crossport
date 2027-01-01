"""Check X11 resource lookup and devdraw qd replies on a private display."""
import os
from pathlib import Path
import runpy
import struct
import subprocess as sp

wire = runpy.run_path(str(Path(__file__).with_name("devdraw-queue.py")))
packet, string = wire["packet"], wire["string"]


def query(server, env, cwd, winsize, dpi):
    command = b"q\x02dd"
    request = (packet(1, 14, string(winsize) + string(b"dpi")) +
               packet(2, 22, string(command)) +
               packet(3, 20, struct.pack(">I", 24)) +
               packet(4, 22, string(b"JI")) +
               packet(5, 20, struct.pack(">I", 144)))
    # A default window on the private 1280x800 display occupies 900x600.
    width, height = map(int, winsize.split(b"x")) if winsize else (900, 600)
    fields = (1, 0, "x8r8g8b8", 0) + (0, 0, width, height) * 2
    info = "".join(f"{field:>11} " for field in fields).encode()
    expected = (packet(1, 15) + packet(2, 23, struct.pack(">I", len(command))) +
                packet(3, 21, string((f"{dpi:11d} " * 2).encode())) +
                packet(4, 23, struct.pack(">I", 2)) +
                packet(5, 21, string(info)))
    actual = sp.check_output([server], input=request, cwd=cwd, env=env, timeout=5)
    if actual != expected:
        raise AssertionError((server, winsize, actual, expected))


if __name__ == "__main__":
    plan9 = Path(os.environ["PLAN9"]).resolve()
    for server in (plan9 / "bin/devdraw", Path(os.environ.get("NINE", "zig-out/bin/9")).resolve().with_name("devdraw")):
        with wire["private_display"](plan9) as (screen, env, cwd):
            env["PLAN9_DISPLAY"] = "x11"
            query(server, env, cwd, b"", 100)
            (cwd / ".Xdefaults").write_text("Xft.dpi: 132\n")
            query(server, env, cwd, b"", 132)
            (cwd / ".Xdefaults").write_text("Xft.dpi: 0132\n")
            query(server, env, cwd, b"", 90)
            sp.run(["xrdb", "-nocpp", "-load"], env=env, cwd=cwd, input=b"Xft.dpi: 225.5\n", check=True)
            query(server, env, cwd, b"", 225)
            sp.run(["xprop", "-root", "-f", "SCREEN_RESOURCES", "8s",
                    "-set", "SCREEN_RESOURCES", "Xft.dpi: 188\n"], env=env, cwd=cwd, check=True)
            query(server, env, cwd, b"", 188)
            query(server, env, cwd, b"320x200", 100)
            print(server, "passed")
