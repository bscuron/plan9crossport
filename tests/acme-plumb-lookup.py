"""Compare B3 messages and event priority with a private capture-only plumber."""
from pathlib import Path
import os
import runpy
import select
import subprocess as sp
import sys
import time

private_display = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))["private_display"]
prefix = Path(sys.argv[1]).resolve()
bin_dir = prefix / "bin"


def receive(reader, suffix):
    data = b""
    deadline = time.monotonic() + 5
    while not data.endswith(suffix):
        wait = max(0, deadline - time.monotonic())
        if not select.select([reader.stdout], [], [], wait)[0]:
            raise AssertionError(("timeout", data, suffix))
        block = os.read(reader.stdout.fileno(), 8192)
        if not block:
            raise AssertionError(("closed", data, suffix))
        data += block
    return data


with private_display(prefix) as (screen, env, cwd):
    env["PLAN9_DISPLAY"] = "x11"
    text = "αtwo:2:5:".encode()
    (cwd / "one").write_bytes(text + b"\n")
    (cwd / "rules").write_text("plumb to edit\n\nsrc is acme\ntype is text\nplumb to capture\n")
    jobs = []

    def start(cmd, *args):
        job = sp.Popen([bin_dir / cmd, *args], env=env, cwd=cwd, stdout=sp.PIPE)
        jobs.append(job)
        return job

    def write(key, msg):
        sp.run([bin_dir / "9p", "write", "acme/1/" + key], input=msg, env=env,
               cwd=cwd, timeout=5, check=True)

    try:
        start("plumber", "-f", "-p", "rules")
        for _ in range(50):
            if (Path(env["NAMESPACE"]) / "plumb").is_socket():
                break
            time.sleep(.1)
        else:
            raise AssertionError("private plumber did not start")
        capture = start("9p", "read", "plumb/capture")
        start("acme", "-c1", "-W", "800x600", "-f", "/lib/font/bit/lucsans/unicode.8.font", "one")
        for _ in range(50):
            time.sleep(.1)
            if screen.snapshot("ready").color(1, 18) == "8888cc":
                break
        else:
            raise AssertionError("private Acme did not start")
        write("ctl", b"name proj/../src/one\n")
        time.sleep(.4)
        # The click counts runes, but the message's data size counts bytes.
        for addr, attr, expected in (
                (None, b"click=5", text),
                (b"#0,#5", b"", "αtwo:".encode()),
                (b"#5,#7", b"", b"2:"),
                (b"#6,#9", b"click=5", text),
                (b"#0,#9", b"", text)):
            if addr:
                write("addr", addr)
                write("ctl", b"dot=addr")
            screen.click(3, 62, 56)
            msg = receive(capture, expected)
            assert msg == b"acme\ncapture\nsrc\ntext\n%s\n%d\n%s" % (attr, len(expected), expected), msg

        # A vertical sweep past the tag selects the remaining text.
        # Clamping to the original row would turn it into a click.
        for y, end, directory, expected in (
                (40, 75, b"src", b"/src/one Del Snarf Undo Put | Look "),
                (40, 6, b"src", b"proj/.."),
                (24, 83, os.fsencode(cwd), b"ut Paste Snarf Sort Zerox Delcol "),
                (6, 78, os.fsencode(cwd), b"ol Kill Putall Dump Exit ")):
            screen.move(62, y)
            screen.button(3, True)
            screen.move(62, end)
            time.sleep(.2)
            screen.button(3, False)
            msg = receive(capture, expected)
            assert msg == b"acme\ncapture\n%s\ntext\n\n%d\n%s" % (directory, len(expected), expected), msg

        events = start("9p", "read", "acme/1/event")
        time.sleep(.4)
        screen.click(3, 62, 56)
        receive(events, b"ML5 5 2 0 \nML0 9 0 9 " + text + b"\n")
        assert not select.select([capture.stdout], [], [], .4)[0], "event also reached plumber"
    finally:
        for job in reversed(jobs):
            if job.poll() is None:
                job.terminate()
            job.wait(timeout=5)
