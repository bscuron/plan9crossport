"""Compare Trddraw limits, error text and pending replies on private X11."""
import os
from pathlib import Path
import runpy
import struct
import subprocess as sp

wire = runpy.run_path(str(Path(__file__).with_name("devdraw-queue.py")))
packet, string = wire["packet"], wire["string"]


def exercise(server, env, cwd):
    requests, replies = [], []

    def exchange(kind, body, response, error=False):
        tag = len(requests) + 1
        requests.append(packet(tag, kind, body))
        replies.append(packet(tag, 1 if error else kind + 1, response))

    def write(command):
        exchange(22, string(command), struct.pack(">I", len(command)))

    def read(count, data, error=False):
        exchange(20, struct.pack(">I", count), string(data), error)

    def area(rows):
        return struct.pack("<Iiiii", 0, 0, 0, 128, rows)

    exchange(14, string(b"180x180") + string(b"readprobe"), b"")
    read(65536, b"no draw data", True)
    pixels = bytes(range(256)) * 256
    write(b"Jy" + area(128) + pixels)
    write(b"r" + area(128))
    read(65535, b"short read", True)
    read(65536, pixels)
    read(65536, b"no draw data", True)
    # The server clamps the request count before testing the pending size.
    # Failed reads retain the entire reply until another command replaces it.
    write(b"r" + area(129))
    read(66048, b"short read", True)
    read(0xffffffff, b"short read", True)
    write(b"r" + area(128))
    read(0xffffffff, pixels)
    write(b"q\x00")
    read(0, b"")
    read(0, b"no draw data", True)

    actual = sp.check_output([server], input=b"".join(requests), cwd=cwd, env=env, timeout=10)
    for tag, expected in enumerate(replies, 1):
        if not actual.startswith(expected):
            raise AssertionError((server, tag, actual[:30], expected[:30]))
        actual = actual[len(expected):]
    if actual:
        raise AssertionError((server, "extra output", len(actual)))


if __name__ == "__main__":
    plan9 = Path(os.environ["PLAN9"]).resolve()
    for server in (plan9 / "bin/devdraw", Path(os.environ.get("NINE", "zig-out/bin/9")).resolve().with_name("devdraw")):
        with wire["private_display"](plan9) as (screen, env, cwd):
            env["PLAN9_DISPLAY"] = "x11"
            exercise(server, env, cwd)
            print(server, "passed")
