"""Check Acme layout against the same pixels on plan9port and the Zig port."""
import argparse
import ctypes as C
from contextlib import contextmanager
from pathlib import Path
import runpy
import shutil
import subprocess as sp
import time

fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))


@contextmanager
def acme(prefix, options, names, body=None, dpi=None, header=17):
    with fixture["private_display"](prefix) as (screen, env, cwd):
        env["PLAN9_DISPLAY"] = "x11"
        if dpi:
            sp.run(["xrdb", "-merge"], cwd=cwd, env=env, check=True,
                   input=f"Xft.dpi: {dpi}\n".encode())
        for name in {*names, "two"}:
            (cwd / name).write_bytes((body or "Zerox\ntwo\n" + "a\n" * 50).encode())
        cmd = [prefix / "bin/acme", "-f", "/lib/font/bit/lucsans/unicode.8.font"]
        editor = sp.Popen([*cmd, *options, *names], cwd=cwd, env=env, stdin=sp.DEVNULL)
        try:
            def wait(name, matches):
                for _ in range(30):
                    if editor.poll() is not None:
                        raise RuntimeError("Acme exited during " + name)
                    time.sleep(.12)
                    image = screen.snapshot(name)
                    if matches(image):
                        return
                raise RuntimeError("Unexpected Acme geometry during " + name)

            wait("ready", lambda im: im.color(1, header+1) == "8888cc")
            if dpi:
                ctl = sp.check_output([prefix / "bin/9p", "read", "acme/1/ctl"],
                                      cwd=cwd, env=env, timeout=10).split()
                width = 800 if "-W" in options else 900
                assert width - int(ctl[5]) == {17: 16, 18: 23, 34: 32}[header], ctl
                assert int(ctl[7]) == (72 if header == 34 else 36), ctl
            def ninep(path, data=None):
                return sp.check_output([prefix / "bin/9p", "read" if data is None else "write",
                                        "acme/" + path], input=data, cwd=cwd, env=env, timeout=10)
            yield screen, wait, ninep
        finally:
            if editor.poll() is None:
                editor.terminate()
            editor.wait(timeout=10)


def tags(image, count=600):
    # The outer left edge of a clean layout box is blue, also on
    # collapsed tags. A black divider precedes each box.
    return [y for y in range(34, count)
            if image.color(1, y) == "8888cc" and image.color(1, y-1) == "000000"]


def main(prefix):
    # devdraw reads Xft.dpi only in the absence of explicit geometry.
    if shutil.which("xrdb"):
        for dpi, header, box, options in ((192, 18, 17, []), (266, 34, 24, []),
                                          (266, 17, 12, ["-W", "800x600"])):
            with acme(prefix, ["-c1", *options], ["one"], dpi=dpi, header=header) as (_, wait, _):
                border = {17: 2, 18: 3, 34: 4}[header]
                wait("dpi", lambda im: im.color(border-1, 2*header+10) == "8888cc"
                     and im.color(border, 2*header+10) == "eaffff"
                     and im.color(1, header-1) == "000000"
                     and im.color(box-1, header) == "8888cc"
                     and im.color(box, header) == "eaffff")
    # The private screen is 1280 by 800. The 3:2 limit reduces the
    # default width from 960 to 900. Explicit sizes take precedence.
    for opts, w, h in (([], 900, 600), (["-W", "622x453"], 622, 453)):
        with acme(prefix, ["-c1", *opts], ["one"]) as (_, wait, _):
            wait("startup", lambda im: im.color(w-1, 5) == "eaffff"
                 and im.color(w, 5) != "eaffff"
                 and im.color(w-5, h-1) == "ffffea"
                 and im.color(w-5, h) != "ffffea")

    body = "needle\n" + ("line\n"*99 + "needle\n")*2
    with acme(prefix, ["-W", "800x600", "-c2"], ["lines"], body) as (screen, wait, ninep):
        screen.click(3, 32, 57)
        for i, (y, thumb) in enumerate(((196, 298), (196, 571), (61, 50))):
            if i:
                screen.button(3, True)
                screen.button(3, False)
            wait(f"look-{i}", lambda im: screen.pointer_state()[:2] == (20, y)
                 and im.color(1, thumb) == "ffffea" and im.color(1, thumb-1) != "ffffea")

        # Console writes follow the end without moving focus to +Errors.
        for i, (data, thumb) in enumerate(((b"warning\n", 50), (b"second\n"*50, 503),
                                           (b"last\n", 496))):
            ninep("cons", data)
            wait(f"cons-{i}", lambda im: im.color(481, thumb) == "ffffea"
                 and im.color(481, thumb-1) != "ffffea" and im.color(481, 599) == "ffffea")
            entry = ninep("index").splitlines()[-1].split()
            assert entry[4:] == [b"1", b"+Errors", b"Del", b"Snarf", b"|", b"Look"], entry

    with acme(prefix, ["-W", "800x600", "-c2"], ["one"], "Del\n") as (screen, wait, ninep):
        screen.move(485, 22)
        screen.button(1, True)
        screen.move(577, 22)
        try:
            wait("dragging", lambda im: im.color(481, 24) == "8888cc")
            for _ in range(20):
                screen.pointer("box")
                rows = (screen.output / "cursor-box.txt").read_text().splitlines()
                if len(rows) == 220:
                    break
                time.sleep(.05)
            pixels = {(int(x), int(y)): int(c, 16) & 0xffffffff
                      for x, y, c in map(str.split, rows)}
            expected = {}
            for y in range(16):
                for x in range(16):
                    edge = min(x, y, 15-x, 15-y)
                    if edge < 5:
                        expected[x-7, y-7] = 0xffffffff if edge in (0, 4) else 0xff000000
            assert pixels == expected, len(pixels)
        finally:
            screen.button(1, False)
        wait("moved", lambda im: im.color(581, 24) == "8888cc"
             and screen.pointer_state()[:2] == (585, 24))
        screen.click(2, 23, 56)
        wait("last-del", lambda im: im.color(40, 100) == "ffffff")
        assert not ninep("index")

    dump = ".\n/lib/font/bit/lucsans/unicode.8.font\n/lib/font/bit/lucm/unicode.9.font\n"
    dump += " ".join(f"{n:11d}" for n in range(0, 100, 10)) + "\n"
    with acme(prefix, ["-W", "1200x600", "-l", "two"], [], dump) as (screen, wait, _):
        wait("ten-columns", lambda im: im.color(1081, 21) == "8888cc")
        screen.move(1085, 22)
        screen.button(1, True)
        screen.move(65, 22)
        screen.button(1, False)
        wait("ten-reordered", lambda im: screen.pointer_state()[:2] == (71, 24)
             and all(im.color(x+1, 21) == "8888cc" for x in (0, 65, *range(120, 961, 120))))

    with acme(prefix, ["-W", "800x600", "-c2"], []) as (screen, wait, _):
        wait("columns", lambda im: im.color(315, 210) == "ffffff"
             and im.color(478, 21) == im.color(479, 21) == "000000"
             and im.color(480, 21) == "8888cc")
        screen.click(2, 26, 8)
        wait("newcol", lambda im: im.color(480, 21) == im.color(672, 21) == "8888cc"
             and im.color(673, 38) == "8888cc")

    with acme(prefix, ["-W", "800x600", "-c1"], ["one"]) as (screen, wait, _):
        wait("separators", lambda im: all(im.color(710, y) == "000000" for y in (15, 16, 32, 33))
             and im.color(710, 49) == im.color(5, 49) == "8888cc")
        screen.click(2, 28, 55)
        wait("zerox", lambda im: tags(im) == [34, 322])
        screen.click(2, 28, 55)
        wait("zerox-again", lambda im: tags(im) == [34, 322, 460])
        screen.click(3, 24, 72)
        wait("opened", lambda im: tags(im) == [34, 172, 322, 460])

    with acme(prefix, ["-W", "800x600", "-c2"], ["one"]) as (screen, wait, _):
        screen.click(2, 28, 55)
        wait("before-resize", lambda im: tags(im) == [34, 322])
        screen.click(2, 28, 55)
        wait("three-panes", lambda im: tags(im) == [34, 322, 460])
        screen.move(50, 60)
        window = C.c_ulong(screen.pointer_state()[2])
        for width, height, col, y1, y2 in [(1024, 712, 613, 367, 520),
                                           (700, 360, 419, 187, 250),
                                           (800, 600, 478, 292, 385)]:
            screen.x.XResizeWindow(screen.display, window, width, height)
            screen.x.XSync(screen.display, 0)
            wait(f"resize-{width}", lambda im: tags(im, height) == [34, y1, y2]
                 and im.color(col-1, 18) == "000000" and im.color(col, 18) == "8888cc")

    with acme(prefix, ["-W", "800x600", "-c1"], [f"file{i}" for i in range(20)]) as (_, wait, _):
        wait("crowded", lambda im: len(tags(im)) == 20)
    body = "    first one      two      \nA\r\nA\n" + "λλλλ\n"*33 + "aaaa\n"*36
    with acme(prefix, ["-W", "800x600", "-c1"], ["body"], body) as (screen, wait, _):
        wait("thumb", lambda im: im.color(5, 338) == "ffffea" and im.color(5, 339) == "99994c")
        wait("caret", lambda im: all(im.color(16, y) == "000000" for y in range(50, 65))
             and im.color(15, 50) == im.color(17, 50) == "000000")
        wait("crlf", lambda im: any(im.color(30, y) == "000000" for y in range(65, 80))
             and all(im.color(30, y) == "ffffea" for y in range(80, 95)))
        for row, primary in [(50, "eeee9e"), (0, "9eeeee"), (17, "9eeeee"), (34, "9eeeee")]:
            screen.move(40, row+5)
            screen.button(1, True)
            screen.move(70, row+5)
            screen.button(1, False)
            wait(f"select-{row}", lambda im: im.color(50, row) == primary)
            for button, overlay in [(2, "aa0000"), (3, "006600")]:
                screen.move(100, row+5)
                screen.button(button, True)
                screen.move(140, row+5)
                wait(f"sweep-{row}-{button}", lambda im: im.color(50, row) == primary
                     and im.color(120, row) == overlay)
                # Cancel each sweep without executing its contents.
                screen.button(5-button, True)
                screen.button(button, False)
                screen.button(5-button, False)
                wait(f"cancel-{row}-{button}", lambda im: im.color(50, row) == primary
                     and im.color(120, row) != overlay)
    print("Acme geometry, separators, split positions, crowded tags, scroll thumb and selections passed")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("prefix", type=Path)
    main(parser.parse_args().prefix.resolve())
