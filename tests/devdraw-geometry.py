"""Verify the X11 window position and draw image rectangle for label.geometry."""
import os
from pathlib import Path
import runpy
import select
import struct
import subprocess as sp

wire = runpy.run_path(str(Path(__file__).with_name("devdraw-queue.py")))
packet, string = wire["packet"], wire["string"]


def query(server, env, cwd, resources, expected, size=b"", automatic=False):
    (cwd / ".Xdefaults").write_text(resources + "\n")
    request = (packet(1, 14, string(size) + string(b"geometryprobe")) +
               packet(2, 22, string(b"JI")) + packet(3, 20, struct.pack(">I", 144)))
    proc = sp.Popen([server], stdin=sp.PIPE, stdout=sp.PIPE, cwd=cwd, env=env)
    try:
        proc.stdin.write(request)
        proc.stdin.flush()
        buf = b""
        while len(buf) < 170:
            if not select.select([proc.stdout], [], [], 5)[0]:
                raise TimeoutError(server)
            chunk = os.read(proc.stdout.fileno(), 170 - len(buf))
            if not chunk:
                raise EOFError(server)
            buf += chunk
        x, y, w, h = expected
        dims = tuple(map(int, buf[-144:].split()[4:]))
        windows = sp.check_output(["xshove"], env=env, cwd=cwd, timeout=3, text=True)
        bounds = tuple(map(int, windows.split()[1].split(",")))
        hints = sp.check_output(["xprop", "-name", "geometryprobe", "WM_NORMAL_HINTS"],
                                env=env, cwd=cwd, timeout=3, text=True)
        lines = [line.strip() for line in hints.splitlines()[1:]]
        expected_hints = []
        if not size and not automatic:
            expected_hints.append(f"user specified location: {x}, {y}")
        expected_hints.append("program specified size: 0 by 0" if automatic else
                              f"user specified size: {w} by {h}")
        expected_hints.append("program specified maximum size: 1280 by 800")
        if dims != (0, 0, w, h) * 2 or bounds != (x, y, x + w, y + h) or lines != expected_hints:
            raise AssertionError((server, resources, dims, bounds, lines, expected, expected_hints))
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
            query(server, env, cwd, "geometryprobe.geometry: =300x240+51+82", (51, 82, 300, 240))
            query(server, env, cwd, "geometryprobe*geometry: 210x120-250-170", (1030, 630, 210, 120))
            query(server, env, cwd, "geometryprobe.geometry: +51+22", (51, 22, 900, 600), automatic=True)
            query(server, env, cwd, "*geometry: 500x310", (0, 0, 500, 310))
            query(server, env, cwd, "geometryprobe.geometry: 310x170+40+10", (0, 0, 350, 220), b"350x220")
            query(server, env, cwd, "geometryprobe.geometry: 234+3-20", (3, 780, 900, 600), automatic=True)
            query(server, env, cwd, "geometryprobe.geometry: 123x45junk", (0, 0, 900, 600), automatic=True)
            query(server, env, cwd, "other.geometry: 101x102", (0, 0, 900, 600), automatic=True)
            query(server, env, cwd, "geometryprobe.geometry: 340x230\n*geometry: 100x100", (0, 0, 340, 230))
            sp.run(["xprop", "-root", "-f", "SCREEN_RESOURCES", "8s",
                    "-set", "SCREEN_RESOURCES", "*geometry: 123x145\n"], env=env, cwd=cwd, check=True)
            query(server, env, cwd, "geometryprobe.geometry: 202x133", (0, 0, 202, 133))
            query(server, env, cwd, "*geometry: 101x102", (0, 0, 123, 145))
            for spec in (b"300x220@23,41", b"300x220@23 41", b"23,41,323,261", b"23 41 323 261",
                         b"0x12cx0334@027,0x29"):
                query(server, env, cwd, "", (23, 41, 300, 220), spec)
            for spec in (b"21 22", b"210X130", b"300x200+5+6", b"010x08",
                         b"100,200 250,350", b"300x200@-10,22"):
                request = packet(1, 14, string(spec) + string(b"geometryprobe"))
                result = sp.run([server], env=env, cwd=cwd, capture_output=True, timeout=5, input=request)
                message = b"devdraw: bad syntax in window size '" + spec + b"'\n"
                if result.returncode != 1 or result.stdout or not result.stderr.endswith(message):
                    raise AssertionError((server, spec, result))
            print(server, "passed")
