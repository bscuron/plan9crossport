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


def tags(image, count=600, x=0):
    # The outer left edge of a clean layout box is blue, also on
    # collapsed tags. A black divider precedes each box.
    return [y for y in range(34, count)
            if image.color(x+1, y) == "8888cc" and image.color(x+1, y-1) == "000000"]


def scrollbar(screen, wait, x=0, y=0):
    # Coordinates in the 800x600 client. The thumb measures a 500-line
    # file of ten runes per line. Compare the pointer and thumb together.
    def position(name, py, thumb):
        wait(name, lambda im: screen.pointer_state()[:2] == (x+6, y+py)
             and im.color(x+6, y+thumb) == "ffffea"
             and (thumb == 50 or im.color(x+6, y+thumb-1) == "99994c"))

    screen.move(x+2, y+110)
    screen.button(1, True)
    # With -r textscroll checks the swapped button when repeating.
    time.sleep(.6)
    position("reverse", 110, 54)
    screen.button(1, False)
    screen.move(x+3, y+50)
    screen.button(2, True)
    position("top", 51, 50)
    for name, point, target, thumb in [
        ("middle", 325, 325, 322),
        ("below-client", 700, 599, 597),
        ("same-endpoint", 650, 599, 597),
        ("above-body", 2, 51, 50),
    ]:
        screen.move(x+260, y+point)
        position(name, target, thumb)
    screen.button(2, False)


def main(prefix):
    with acme(prefix, ["-W", "800x600", "-c1", "-r"], ["one"], "123456789\n" * 500) as (screen, wait, _):
        scrollbar(screen, wait)

    def drag(button, x, y, end_x, end_y):
        screen.move(x, y)
        screen.button(button, True)
        screen.move(end_x, end_y)
        screen.button(button, False)

    def positions(name, boxes, pointer, order):
        wait(name, lambda im: screen.pointer_state()[:2] == pointer
             and all(im.color(x+1, 17) == "8888cc" and tags(im, x=x) == ys
                     for x, ys in boxes.items()))
        ids = [int(line.split()[0]) for line in ninep("index").splitlines()]
        assert ids == order, (name, ids)

    # MOUSE-23. A short horizontal flick sends the file to the next column.
    with acme(prefix, ["-W", "800x600", "-c2"], ["one", "three", "four"]) as (screen, wait, ninep):
        positions("initial", {0: [34, 322, 460], 480: []}, (15, 478), [1, 2, 3])
        drag(1, 5, 39, 5, 505)
        positions("down", {0: [34, 460, 493]}, (6, 500), [2, 3, 1])
        drag(2, 5, 498, 12, 185)
        positions("up", {0: [34, 187, 460]}, (6, 194), [2, 1, 3])
        drag(3, 5, 192, 65, 192)
        positions("flick", {0: [34, 187], 480: [34]}, (486, 41), [2, 3, 1])
        drag(1, 5, 39, 490, 360)
        positions("split", {0: [34], 480: [34, 352]}, (486, 359), [3, 1, 2])
        drag(1, 485, 357, 486, 215)
        positions("adjust", {480: [34, 217]}, (486, 224), [3, 1, 2])

    # MOUSE-24. Resize up to both limits, then move the populated column.
    with acme(prefix, ["-W", "800x600", "-c3"], ["one"]) as (screen, wait, ninep):
        positions("three", {0: [34], 480: [], 672: []}, (15, 52), [1])
        drag(1, 485, 22, 18, 22)
        positions("left-limit", {0: [34], 94: [], 672: []}, (100, 24), [1])
        drag(2, 99, 22, 660, 22)
        positions("right-limit", {0: [34], 580: [], 672: []}, (586, 24), [1])
        drag(3, 5, 22, 725, 22)
        positions("last", {0: [], 672: [], 725: [34]}, (731, 24), [1])
        drag(2, 730, 22, 310, 22)
        positions("middle", {0: [], 310: [34], 672: []}, (316, 24), [1])

    # MOUSE-25. Growing the middle pane takes lines from both neighbours.
    with acme(prefix, ["-W", "800x600", "-c1"], ["one", "three", "four"]) as (screen, wait, ninep):
        screen.click(1, 5, 327)
        positions("grow", {0: [34, 307, 524]}, (6, 314), [1, 2, 3])
        screen.click(1, 5, 312)
        positions("grow-again", {0: [34, 247, 554]}, (6, 254), [1, 2, 3])
        screen.click(2, 5, 252)
        positions("pack", {0: [34, 51, 585]}, (6, 58), [1, 2, 3])
        screen.click(3, 5, 56)
        positions("maximize", {0: [34]}, (6, 41), [2, 1, 3])
        screen.click(1, 33, 80)
        positions("still-maximized", {0: [34]}, (33, 80), [2, 1, 3])
        screen.click(1, 5, 39)
        positions("restore", {0: [34, 568, 585]}, (6, 41), [2, 1, 3])

    # MOUSE-28. Closing the most recent copy returns to the launch point.
    body = "Zerox\nDel\none\n" + "a\n"*50
    with acme(prefix, ["-W", "800x600", "-c1"], ["one"], body) as (screen, wait, ninep):
        screen.click(2, 28, 55)
        positions("copy", {0: [34, 322]}, (15, 340), [2])
        screen.click(2, 28, 358)
        positions("return", {0: [34]}, (28, 55), [1])

    # Otherwise the next file moves up and its Del becomes the new target.
    with acme(prefix, ["-W", "800x600", "-c1"], ["one", "three", "four"], body) as (screen, wait, ninep):
        screen.click(2, 28, 358)
        wait("move-up", lambda im: tags(im) == [34, 322] and screen.pointer_state()[1] == 333)
        assert [int(line.split()[0]) for line in ninep("index").splitlines()] == [1, 3]
        # The x coordinate depends on the private directory's name.
        screen.button(2, True)
        screen.button(2, False)
        wait("click-del", lambda im: tags(im) == [34])
        assert [int(line.split()[0]) for line in ninep("index").splitlines()] == [1]

    # MOUSE-28. With click-to-type the tag keeps keyboard focus while
    # the pointer is in the body. Its new row must push the pointer down.
    with acme(prefix, ["-W", "800x600", "-c1", "-b"], ["one"]) as (screen, wait, _):
        screen.move(600, 40)
        window = C.c_ulong(screen.pointer_state()[2])
        screen.x.XSetInputFocus(screen.display, window, 1, 0)
        screen.x.XSync(screen.display, 0)
        screen.click(1, 600, 40)
        screen.move(120, 55)
        screen.type("\nabc")
        wait("expand-tag", lambda im: im.color(640, 64) == "8888cc"
             and screen.pointer_state()[:2] == (120, 67))
        screen.click(4, 130, 55)
        wait("shrink-tag", lambda im: im.color(640, 49) == "8888cc"
             and screen.pointer_state()[:2] == (130, 46))

    # Writes to tag and cleartag update text inside the current frame.
    # A collapse/expand gesture lays out the new lines.
    with acme(prefix, ["-W", "800x600", "-c1"], ["one"]) as (screen, wait, ninep):
        screen.move(120, 55)
        ninep("1/tag", b"\nabc\nxyz")
        assert ninep("1/tag").endswith(b"\nabc\nxyz")
        wait("append-tag", lambda im: im.color(640, 49) == "8888cc"
             and screen.pointer_state()[:2] == (120, 55))
        screen.click(4, 130, 40)
        screen.click(5, 130, 40)
        wait("show-tag", lambda im: im.color(640, 79) == "8888cc")
        screen.move(141, 69)
        ninep("1/ctl", b"cleartag\n")
        assert ninep("1/tag").endswith(b"|")
        wait("clear-tag", lambda im: im.color(640, 79) == "8888cc"
             and screen.pointer_state()[:2] == (141, 69))

    # A 9P client's first window uses the last column. A button 1
    # selection gives the first column to the next two requests.
    with acme(prefix, ["-W", "800x600", "-c2"], ["one"], "a\n"*60) as (screen, wait, ninep):
        for number, point, boxes, order in [
                (2, (495, 52), {0: [34], 480: [34]}, [1, 2]),
                (3, (15, 340), {0: [34, 322], 480: [34]}, [1, 3, 2]),
                (4, (15, 418), {0: [34, 322, 400], 480: [34]}, [1, 3, 4, 2])]:
            if number == 3:
                screen.click(1, 25, 55)
            assert int(ninep("new/ctl").split()[0]) == number
            ninep(f"{number}/body", b"b\n"*60)
            positions(f"client-{number}", boxes, point, order)
        ninep("3/ctl", b"delete\n")
        wait("client-close", lambda im: tags(im) == [34, 322] and screen.pointer_state()[1] == 333)
        assert [int(line.split()[0]) for line in ninep("index").splitlines()] == [1, 4, 2]

    # cons and window/errors open distinct +Errors windows. Each one
    # takes unused text lines at the bottom of the last column.
    with acme(prefix, ["-W", "800x600", "-c1"], ["one", "two"], "a\n"*2) as (screen, wait, ninep):
        screen.click(1, 26, 55)
        ninep("cons", b"first\n")
        positions("cons", {0: [34, 82, 130]}, (15, 148), [1, 2, 3])
        ninep("1/errors", b"second\n")
        positions("errors", {0: [34, 82, 130, 163]}, (15, 181), [1, 2, 3, 4])
        screen.move(26, 55)
        ninep("cons", b"again\n")
        assert ninep("3/body") == b"first\nagain\n"
        positions("reuse", {0: [34, 82, 130, 163]}, (26, 55), [1, 2, 3, 4])

    # devdraw reads Xft.dpi only in the absence of explicit geometry.
    if shutil.which("xrdb"):
        for dpi, header, box, options in ((192, 18, 17, []), (266, 34, 24, []),
                                          (266, 17, 12, ["-W", "800x600"])):
            with acme(prefix, ["-c1", *options], ["one"], "s\n", dpi=dpi, header=header) as (_, wait, _):
                border = {17: 2, 18: 3, 34: 4}[header]
                wait("dpi", lambda im: im.color(border-1, 2*header+10) == "8888cc"
                     and im.color(border, 2*header+10) == "eaffff"
                     and im.color(1, header-1) == "000000"
                     and im.color(box-1, header) == "8888cc"
                     and im.color(box, header) == "eaffff")
                # The leading s should not show through the caret.
                scale = 2 if header == 34 else 1
                x = {17: 16, 18: 23, 34: 32}[header]
                y = 2 * header + 15 * scale + 1
                wait("dpi-caret", lambda im: all(
                    im.color(col, y + dy) == ("000000" if dy < 3*scale or x <= col < x+scale else "ffffea")
                    for dy in range(8) for col in range(x-scale, x+2*scale)))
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

        # Console writes follow the end of the +Errors window.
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

    body = "Zerox\ntwo\nNew\n" + "a\n"*50
    with acme(prefix, ["-W", "800x600", "-c1"], ["one"], body) as (screen, wait, _):
        wait("separators", lambda im: all(im.color(710, y) == "000000" for y in (15, 16, 32, 33))
             and im.color(710, 49) == im.color(5, 49) == "8888cc")
        screen.click(2, 28, 55)
        wait("zerox", lambda im: tags(im) == [34, 322])
        screen.click(2, 28, 55)
        wait("zerox-again", lambda im: tags(im) == [34, 322, 460])
        screen.click(3, 24, 72)
        wait("opened", lambda im: tags(im) == [34, 172, 322, 460])
        screen.click(2, 24, 86)
        wait("new", lambda im: tags(im) == [34, 172, 322, 460, 538])
        screen.click(2, 24, 86)
        wait("new-again", lambda im: tags(im) == [34, 172, 310, 448, 511, 528])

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

    names = [f"z{i:02d}" for i in range(20, 0, -1)]
    with acme(prefix, ["-W", "800x600", "-c1"], names, "Sort\n" + "a\n"*60) as (screen, wait, ninep):
        positions("crowded", {0: [34, *range(232, 522, 17), 569]}, (15, 587), list(range(1, 21)))
        screen.click(2, 20, 55)
        wait("sorted", lambda im: tags(im) == [34, 67, *range(115, 405, 17)])
        assert [int(line.split()[0]) for line in ninep("index").splitlines()] == list(range(20, 0, -1))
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
