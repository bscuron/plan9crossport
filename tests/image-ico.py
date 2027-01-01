"""Check ico header diagnostics and -d reporting against Plan 9 on Xvfb."""
import os
from pathlib import Path
import re
import runpy
import subprocess as sp
import time

private_display = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))["private_display"]
plan9 = Path(os.environ["PLAN9"]).resolve()
ported = Path(os.environ.get("NINE", "zig-out/bin/9")).resolve().parent
source = plan9 / "bin"


def result(program, args, data=b""):
    p = sp.run([program, *args], input=data, capture_output=True, env=env, cwd=cwd, timeout=5)
    return p.returncode, p.stdout, p.stderr.replace(bytes(program), b"command")


def debug(program):
    p = sp.Popen([program, "-dW100x80", "strip"], cwd=cwd, env=env, stderr=sp.PIPE)
    try:
        for _ in range(80):
            tree = sp.check_output(["xwininfo", "-root", "-tree"], env=env, text=True)
            match = re.search(r'(0x[0-9a-f]+).* 100x80\+', tree)
            if match:
                break
            time.sleep(.05)
        else:
            raise AssertionError((program, tree))
        time.sleep(.4)
        screen.x.XResizeWindow(screen.display, int(match[1], 16), 120, 90)
        screen.x.XSync(screen.display, 0)
        time.sleep(.3)
        assert p.poll() is None
    finally:
        p.kill()
        errors = p.communicate(timeout=5)[1]
    return errors


with private_display(plan9) as (screen, env, cwd):
    env["PLAN9_DISPLAY"] = "x11"
    header = b"\0\0\1\0\1\0"
    for args, data in [([], b""), ([], b"foobar"), ([], header),
                       ([], header + b"\0\0\0\1" + bytes(12)),
                       (["-W"], b""), (["-Z", "missing"], b""), (["a", "b"], b"")]:
        a, b = (result(directory / "ico", args, data) for directory in (source, ported))
        assert a == b and a[0] == 1, (a, b)

    raw = b"%11s %11d %11d %11d %11d " % (b"k1", 0, 0, 16, 16) + b"\xaa\x55" * 16
    (cwd / "tile").write_bytes(raw)
    a, b = (result(directory / "toico", ["-Z"] + ["tile"] * 10) for directory in (source, ported))
    assert a == b and a[0] == 0, (a[0], a[2], b[0], b[2])
    (cwd / "strip").write_bytes(a[1])
    a, b = (debug(directory / "ico") for directory in (source, ported))
    assert a == b and a.count(b"w 16 h 16 ") == 10, (a, b)

    # Mix packed greys, indexed, and sparse and full colour layouts in
    # one file. Compare the entire directory, palettes, and padded rows.
    files = []
    for chan, depth in [(b"k1", 1), (b"k2", 2), (b"k4", 4), (b"k8", 8),
                        (b"m8", 8), (b"r8", 8), (b"r5g6b5", 16), (b"r8g8b8", 24)]:
        path = chan.decode()
        files.append(path)
        data = b"%11s %11d %11d %11d %11d " % (chan, 0, 0, 24, 12)
        data += bytes((i * 43 + 71) % 256 for i in range(36 * depth))
        (cwd / path).write_bytes(data)
    a, b = (result(directory / "toico", files) for directory in (source, ported))
    assert a == b and a[0] == 0, (a[0], a[2], b[0], b[2])

    # An oversized later operand fails before any output is written.
    for w, h in [(257, 1), (1, 257)]:
        data = b"%11s %11d %11d %11d %11d " % (b"k8", 0, 0, w, h) + bytes(w * h)
        (cwd / "large").write_bytes(data)
        for args in [[], ["tile", "large"]]:
            a, b = (result(directory / "toico", args, data) for directory in (source, ported))
            assert a == b and a[:2] == (1, b""), (a, b)

    # The port supports ICO's zero byte for a 256-pixel dimension.
    data = b"%11s %11d %11d %11d %11d " % (b"k8", 0, 0, 256, 1) + bytes(range(256))
    status, output, errors = result(ported / "toico", [], data)
    assert (status, errors) == (0, b"")
    assert output[6:9] == b"\0\1\0" and output[26:30] == b"\0\1\0\0"
