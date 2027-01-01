"""Compare paint file commands, filters and brush selection on a private X server."""
from contextlib import contextmanager
import os
from pathlib import Path
import re
import runpy
import subprocess as sp
import time

private_display = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))["private_display"]
plan9 = Path(os.environ["PLAN9"]).resolve()
original = plan9 / "bin/paint"
ported = Path(os.environ.get("PAINT", "zig-out/bin/paint")).resolve()
raw = b"         k8           0           0           4           1 "
compressed = b"compressed\n" + raw


@contextmanager
def window(exe, screen, env, cwd, *args):
    with sp.Popen([exe, *args], env=env, cwd=cwd) as proc:
        try:
            for _ in range(50):
                tree = sp.check_output(["xwininfo", "-root", "-tree"], env=env)
                match = re.search(rb'(0x[0-9a-f]+) "paint"', tree)
                if match:
                    break
                time.sleep(.1)
            else:
                raise RuntimeError(f"{exe} did not open a window")
            screen.x.XSetInputFocus(screen.display, int(match[1], 16), 2, 0)
            screen.move(140, 160)
            time.sleep(.5)
            yield int(match[1], 16)
        finally:
            proc.terminate()
            proc.wait(timeout=5)


def palette(exe):
    frames = {}
    with private_display(plan9) as (screen, env, cwd):
        env.update(PLAN9_DISPLAY="x11", font="*default*")
        with window(exe, screen, env, cwd) as wid:
            for width, height in [(320, 170), (130, 130), (230, 16)]:
                screen.x.XResizeWindow(screen.display, wid, width, height)
                screen.x.XSync(screen.display, 0)
                time.sleep(.5)
                for action in ("brush", "fill", "left"):
                    if action == "brush":
                        screen.click(1, width - 111, height - 8)
                    elif action == "fill":
                        screen.type("f")
                    else:
                        screen.click(1, 8, height - 6)
                    image = screen.snapshot(f"{width}-{action}")
                    frames[width, action] = b"".join(image.row(0, y, width) for y in range(height))
    return frames


def exercise(exe):
    with private_display(plan9) as (screen, env, cwd):
        env.update(PLAN9_DISPLAY="x11", font="*default*")
        failures = {}
        inputs = [
            ("empty", b""), ("short", raw + b"x"), ("header", raw[:20]),
            ("channel", raw.replace(b"k8", b"qq")), ("block", compressed),
            ("bad", compressed + b"          2           2 "),
            ("count", compressed + b"          1           0 "),
            ("missing", None), (".", None), ("-x", None), ("-", None),
        ]
        for name, data in inputs:
            if data is not None:
                (cwd / name).write_bytes(data)
        for args in [[name] for name, _ in inputs] + [["a", "b"], ["--", "-x"]]:
            p = sp.run(["paint", *args], executable=exe, env=env, cwd=cwd, capture_output=True, timeout=5)
            assert p.returncode == 1 and not p.stdout and p.stderr, (args, p)
            failures[tuple(args)] = p.stderr
        with window(exe, screen, env, cwd):
            frames = {}

            def capture(name):
                image = screen.snapshot(name)
                frames[name] = b"".join(image.row(120, y, 480) for y in range(130, 180))

            capture("before")
            screen.type("r")
            screen.type(" bad\n")
            capture("error")
            screen.type("\n")
            capture("dismissed")
            screen.type("w")
            capture("remembered")
            return failures, frames


errors, frames = exercise(original)
actual, images = exercise(ported)
for name in errors:
    assert errors[name] == actual[name], (name, errors[name], actual[name])
assert frames["before"] == frames["dismissed"] != frames["error"]
for name in frames:
    assert images[name] == frames[name], name


def save(exe, width):
    with private_display(plan9) as (screen, env, cwd):
        env.update(PLAN9_DISPLAY="x11", font="*default*")
        header = b"%11s %11d %11d %11d %11d " % (b"k8", 0, 0, width, 1)
        (cwd / "in").write_bytes(header + b"x" * width)
        with window(exe, screen, env, cwd, "in"):
            screen.type("w")
            screen.type("out\n")
            image = screen.snapshot("saved")
            return (cwd / "inout").read_bytes(), b"".join(image.row(120, y, 540) for y in range(130, 180))


for width in (8000, 8001):
    reference = save(original, width)
    assert bool(reference[0]) == (width == 8000)
    assert save(ported, width) == reference, width

# The pinned Unix rfork rejects shared-memory subprocesses. Check the
# port's rc implementation against the file transfer results above.
with private_display(plan9) as (screen, env, cwd):
    env.update(PLAN9_DISPLAY="x11", font="*default*")
    (cwd / "picture").write_bytes(raw + b"abcd")
    with window(ported, screen, env, cwd):
        def command(text):
            screen.type(text[0])
            screen.type(text[1:] + "\n")

        command(">cat > empty")
        assert (cwd / "empty").read_bytes() == b""
        command("<cat picture; exit 1")
        command(">cat > first; exit 1")
        first = (cwd / "first").read_bytes()
        assert first.startswith(b"compressed\n" + raw)
        command("|cat; exit 1")
        command("w second")
        assert (cwd / "second").read_bytes() == first


reference = palette(original)
actual = palette(ported)
for stage in reference:
    assert actual[stage] == reference[stage], stage


def flood(exe, channel, width, height, pixels):
    with private_display(plan9) as (screen, env, cwd):
        env.update(PLAN9_DISPLAY="x11", font="*default*")
        header = b"%11s %11d %11d %11d %11d " % (channel, 4, 6, width + 4, height + 6)
        (cwd / "in").write_bytes(header + pixels)
        with window(exe, screen, env, cwd, "in"):
            screen.type("f")
            screen.click(1, 450, 300)
            image = screen.snapshot(f"filled-{width}")
            return b"".join(image.row(0, y, 900) for y in range(298, 303))


for case in [
    (b"x8r8g8b8", 6, 1, b"".join(bytes((50, 30, 90, i)) for i in range(6))),
    (b"r8g8b8a8", 6, 1, bytes((255, 10, 40, 50)) * 6),
    (b"k2", 16, 2, b"\xff" * 8),
    (b"k8", 4, 3, bytes([80, 80, 80, 20, 80, 80, 20, 80, 80, 80, 80, 80])),
    (b"k8", 2666, 1, b"x" * 2666),
]:
    reference = flood(original, *case)
    assert reference == flood(ported, *case), case[:3]


def canvas(exe, channel, sample):
    with private_display(plan9) as (screen, env, cwd):
        env.update(PLAN9_DISPLAY="x11", font="*default*")
        header = b"%11s %11d %11d %11d %11d " % (channel, -3, 6, 3, 9)
        (cwd / "in").write_bytes(header + sample * 18)
        with window(exe, screen, env, cwd, "in"):
            def frame(stage):
                image = screen.snapshot(stage)
                return b"".join(image.row(440, y, 20) for y in range(295, 305))

            native = frame("native")
            screen.move(450, 300)
            screen.type("+")
            zoom = frame("zoom")
            screen.type("0")
            screen.click(1, 450, 300)
            return native, zoom, frame("stroke")


for channel, sample in [(b"r8", b"\x40"), (b"a8", b"\x80"), (b"m8a8", b"\xff\x21")]:
    reference = canvas(original, channel, sample)
    assert canvas(ported, channel, sample) == reference, channel
