"""Exercise pending read limits and reply ordering on isolated X11 servers."""
import os
from pathlib import Path
import runpy
import select
import struct
import subprocess as sp

private_display = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))["private_display"]


def packet(tag, kind, data=b""):
    return struct.pack(">IBB", 6 + len(data), tag, kind) + data


def string(data):
    return struct.pack(">I", len(data)) + data


def exercise(server, plan9):
    with private_display(plan9) as (screen, env, cwd):
        screen.move(900, 600)
        env["PLAN9_DISPLAY"] = "x11"
        proc = sp.Popen([server], stdin=sp.PIPE, stdout=sp.PIPE, bufsize=0, cwd=cwd, env=env)

        def read(n):
            buf = bytearray()
            while len(buf) < n:
                if not select.select([proc.stdout], [], [], 3)[0]:
                    raise TimeoutError(f"{server}: missing devdraw reply")
                chunk = proc.stdout.read(n - len(buf))
                if not chunk:
                    raise EOFError(server)
                buf.extend(chunk)
            return bytes(buf)

        def receive():
            size, tag, kind = struct.unpack(">IBB", read(6))
            return tag, kind, read(size - 6)

        def expect(tag, kind, body):
            actual = receive()
            if actual != (tag, kind, body):
                raise AssertionError((server, actual, (tag, kind, body)))

        try:
            proc.stdin.write(packet(0, 14, string(b"180x150") + string(b"queue")))
            expect(0, 15, b"")
            proc.stdin.write(packet(0, 24))
            expect(0, 25, b"")
            # The 16-bit and 32-bit keyboard requests use a single ring.
            proc.stdin.write(b"".join(packet(i, 10 if i % 2 else 32) for i in range(1, 256)))
            proc.stdin.write(packet(0, 32))
            expect(0, 1, string(b"too many queued keyboard reads"))
            screen.type("ab")
            expect(1, 11, b"\x00a")
            expect(2, 33, b"\x00\x00\x00b")
            proc.stdin.write(packet(1, 32) + packet(2, 10) + packet(0, 10))
            expect(0, 1, string(b"too many queued keyboard reads"))

            proc.stdin.write(b"".join(packet(i, 2) for i in range(1, 256)))
            proc.stdin.write(packet(0, 2))
            expect(0, 1, string(b"too many queued mouse reads"))
            proc.stdin.write(packet(0, 26, struct.pack(">iiii", 0, 0, 200, 180)))
            replies = sorted([receive(), receive()])
            if replies[0] != (0, 27, b"") or replies[1][:2] != (1, 3) or replies[1][2][13] != 1:
                raise AssertionError((server, replies))
            proc.stdin.write(packet(1, 2) + packet(0, 2))
            expect(0, 1, string(b"too many queued mouse reads"))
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
        exercise(server, plan9)
        print(server, "passed")
