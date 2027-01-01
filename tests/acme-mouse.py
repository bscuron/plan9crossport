"""Drive Acme through XTest on an isolated X11 or Wine desktop."""
import argparse
import os
from pathlib import Path
import runpy
import shutil
import subprocess as sp
import time
import zlib

fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))
check = fixture["check"]


def exercise(screen, editor, cwd):
    # Locate the first column square without assuming Wine titlebar metrics.
    square = bytes.fromhex("8888cc") * 12
    for _ in range(30):
        check(editor.poll() is None, "Acme exited on startup")
        time.sleep(.2)
        image = screen.snapshot("start")
        for row in range(image.height):
            start = image.row(0, row, image.width).find(square)
            if start >= 0:
                break
        else:
            continue
        break
    else:
        raise RuntimeError("Missing column square")
    x = start // 3
    bar = x + 6
    body = next(y for y in range(row, row+150) if image.color(bar, y) == "ffffea")
    end = next(y for y in range(body+10, image.height)
               if image.color(bar, y) not in ("99994c", "ffffea"))

    def thumb(shot):
        return next(y for y in range(body, end) if shot.color(bar, y) == "ffffea")

    def wait_thumb(name, changed):
        # XSync flushes XTest events, but the editor can still be painting.
        for _ in range(20):
            y = thumb(screen.snapshot(name))
            if changed(y):
                return y
            time.sleep(.05)
        return y

    screen.move(bar, body + 60)
    screen.button(3, True)
    early = wait_thumb("scroll-first", lambda y: y > body)
    time.sleep(.55)
    late = wait_thumb("scroll-repeat", lambda y: y > early)
    screen.button(3, False)
    check(body < early < late, f"No B3 repeat {body}, {early}, {late}")
    released = thumb(screen.snapshot("released"))
    time.sleep(.3)
    check(thumb(screen.snapshot("stationary")) == released, "Scrolling continued after release")
    screen.button(1, True)
    time.sleep(.6)
    screen.button(1, False)
    check(wait_thumb("back", lambda y: y < released) < released, "No B1 repeat")
    screen.move(bar, body + (end-body)//2)
    screen.button(2, True)
    middle = wait_thumb("middle", lambda y: y > body + (end-body)//3)
    screen.move(bar, body + (end-body)*3//4)
    check(wait_thumb("drag", lambda y: y > middle) > middle > body + (end-body)//3, "No B2 drag")
    # Continue the B2 drag outside the client twice, as in the rio test.
    screen.acme_scroll_stop(bar, end)
    screen.button(2, False)
    screen.click(2, bar, body+1)
    check(wait_thumb("reset", lambda y: y == body) == body, "B2 did not return to top")
    # Search twice without moving the mouse. The second click must wrap.
    screen.click(3, x+32, body+20)
    for target in (body+41, body+26):
        for _ in range(40):
            point = screen.pointer_state()[:2]
            if point == (x+20, target):
                break
            time.sleep(.05)
        check(point == (x+20, target), f"Search pointer {point}, expected {(x+20, target)}")
        if target == body+41:
            screen.button(3, True)
            screen.button(3, False)
    # An intentional B2 sweep should run a local rc command on release.
    marker = cwd / "clicked"
    screen.move(x+16, body+51)
    screen.button(2, True)
    screen.move(x+16+9*len("echo clicked >clicked"), body+51)
    check(not marker.exists(), "Command executed before release")
    screen.button(2, False)
    for _ in range(50):
        if marker.exists() and marker.read_bytes() == b"clicked\n":
            break
        time.sleep(.1)
    else:
        raise RuntimeError("B2 selection did not execute the rc command")
    # Middle-click the word Newcol in the body, then drag its new square.
    screen.click(2, x+30, body+6)
    divider = x + 480
    for _ in range(20):
        before = screen.snapshot("newcol")
        if before.color(divider+5, row+4) == "8888cc":
            break
        time.sleep(.05)
    check(before.color(divider+5, row+4) == "8888cc", "Body B2 did not execute Newcol")
    check(before.color(divider+1, body-10) == "8888cc", "Newcol omitted the unnamed file")
    screen.move(divider+5, row+4)
    screen.button(1, True)
    screen.move(divider+100, row+4)
    during = screen.snapshot("dragging")
    check(during.color(divider+5, row+4) == "8888cc", "Column moved before release")
    screen.button(1, False)
    # The display server can deliver button-up before Acme repaints.
    def wait_divider(name, present):
        for _ in range(20):
            frame = screen.snapshot(name)
            if (frame.color(divider+104, row+4) == "8888cc") == present:
                return frame
            time.sleep(.05)
        raise RuntimeError(f"Divider state did not change after {name}")

    wait_divider("moved", True)
    # Newcol already opened an unnamed file. Delete the left column,
    # then verify its original document and scrollbar disappeared.
    screen.click(2, x+16+9*len("New Cut Paste Snarf Sort Zerox ")+5, row+5)
    after = wait_divider("delcol", False)
    check(not any(after.color(bar, y) == "99994c" for y in range(body+30, end-5)),
          "Delcol retained the original document")
    print("Acme scrollbar, search, B2 execution, deferred resize and Delcol passed")


def paint_crc(image, left, top):
    rgb = b"".join(image.row(left, row, 900) for row in range(top, top+600))
    return zlib.crc32(rgb)


def paint_frame(image, left, top, expected):
    actual = paint_crc(image, left, top)
    check(actual == expected, f"Paint differs from original ({actual:08x}, expected {expected:08x})")


def wait_paint_frame(screen, name, left, top, expected):
    # XSync can return before the Win32 paint loop
    # presents the result. Require the full reference frame.
    for _ in range(40):
        shot = screen.snapshot(name)
        if paint_crc(shot, left, top) == expected:
            return shot
        time.sleep(.05)
    paint_frame(shot, left, top, expected)


def paint_popup(screen, process, marker=None):
    for _ in range(50):
        time.sleep(.15)
        check(process.poll() is None, "Process exited before Paint closed")
        if marker is None or (marker.exists() and marker.read_bytes() == b"ready\n"):
            image = screen.snapshot("paint")
            palette = bytes.fromhex("68372b") * 30
            for y in range(image.height):
                offset = image.row(0, y, image.width).find(palette)
                if offset >= 0:
                    break
            else:
                continue
            break
    else:
        raise RuntimeError("Paint palette or shell ready marker missing")
    # The brown swatch begins 85 pixels into the 680-pixel palette.
    left, top = offset // 3 - 85, y - 580

    paint_frame(image, left, top, 0xb123bc01)
    for key, x0, y0, x1, y1 in [("",80,150,260,210), ("7",350,180,130,310)]:
        if key:
            screen.type(key)
        screen.move(left+x0, top+y0)
        screen.button(1, True)
        screen.move(left+x1, top+y1)
        screen.button(1, False)
    wait_paint_frame(screen, "paint-strokes", left, top, 0x423d8fce)
    x, y = left+360, top+250
    screen.click(1, x, y)
    drawing = screen.snapshot("paint-dot")
    check(drawing.color(x, y) == "000000", "Paint did not draw")
    # Cmd follows the original eenter geometry with the 9x15 font.
    def popup(name, text, expected_crc, frame_crc):
        width = 12 + 9 * (4 + len(text))
        for _ in range(40):
            shot = screen.snapshot(name)
            # Original paint on a 24-bit Xvfb with font unset.
            # Compare only the popup, excluding the surrounding canvas.
            rgb = b"".join(shot.row(x-6, row, width) for row in range(y-21, y+6))
            if zlib.crc32(rgb) == expected_crc:
                break
            time.sleep(.05)
        else:
            raise RuntimeError(f"Paint Cmd differs from plan9port for {text!r} (CRC {zlib.crc32(rgb):08x})")
        paint_frame(shot, left, top, frame_crc)
        check(shot.color(x-3,y-18) == "e2e2f2", "Missing Cmd background")
        check(shot.color(x+width-12,y-9) == "000000", "Missing Cmd caret")
        check(bytes.fromhex("000000") in shot.row(x+36,y-9,width-48), "Missing Cmd text")

    screen.type(">")
    popup("paint-first", ">", 0xa789edb3, 0x678697f0)
    command = "> topng > paint_drawing.png"
    screen.type(command[1:])
    popup("paint-cmd", command, 0xe7b2f5ca, 0x817d69f0)
    return left, top, drawing


def cross_palette(screen, left, top):
    # Drag a stroke beneath the fill tool, then pan up to expose the tip.
    def drag(button, x, y, end):
        screen.move(left+x, top+y)
        screen.button(button, True)
        screen.move(left+x, top+end)
        screen.button(button, False)
    drag(1, 890, 530, 590)
    drag(3, 500, 500, 440)
    shot = wait_paint_frame(screen, "paint-cross", left, top, 0x6557d698)
    check(shot.color(left+890, top+530) == "000000", "Paint stroke stopped at palette")
    # A pan ending in the palette must move the same dot back down.
    drag(3, 500, 530, 590)
    shot = wait_paint_frame(screen, "paint-pan", left, top, 0x80a5227e)
    check(shot.color(left+360, top+250) == "000000", "Paint pan stopped at palette")


def background_paint(screen, cmd, cwd, env):
    shell = sp.Popen(cmd + ["-i"], cwd=cwd, env=env, stdin=sp.PIPE)
    marker = cwd / "front"
    try:
        shell.stdin.write(b"paint &\necho ready >front\nwait $apid\nexit\n")
        shell.stdin.flush()
        left, top, drawing = paint_popup(screen, shell, marker)
        screen.type("\n")
        png = cwd / "paint_drawing.png"
        for _ in range(80):
            if png.exists() and png.read_bytes().endswith(b"IEND\xaeB`\x82"):
                break
            time.sleep(.1)
        data = png.read_bytes()
        check(data.startswith(b"\x89PNG\r\n\x1a\n"), "Invalid PNG signature")
        pos, chunks = 8, []
        while pos < len(data):
            size = int.from_bytes(data[pos:pos+4], "big")
            if data[pos+4:pos+8] == b"IDAT":
                chunks.append(data[pos+8:pos+8+size])
            pos += size+12
        # From the first stroke at (80,150) with radius 1 to the furthest
        # edges at x=360 and y=310 with radius 7, both endpoints included.
        width, height = 289, 169
        check(int.from_bytes(data[16:20], "big") == width and
              int.from_bytes(data[20:24], "big") == height, "Wrong PNG extent")
        check(data[24:26] == bytes([8, 2]), "Expected 8-bit RGB")
        expected = b"".join(b"\0" + drawing.row(left+79, top+149+i, width)
                            for i in range(height))
        check(zlib.decompress(b"".join(chunks)) == expected, "PNG differs from drawing")
        restored = screen.snapshot("paint-export")
        check(all(restored.row(left, y, 900) == drawing.row(left, y, 900)
                  for y in range(top, top+600)), "Popup damaged canvas")
        cross_palette(screen, left, top)
        # paint.c runs > with EOF and creates w output even with no canvas.
        # A bidirectional filter on a blank canvas must never start.
        screen.type("cw empty\n| echo bad > unexpected\n> cat > blank\nq\n")
        check(shell.wait(timeout=10) == 0, "Background Paint failed")
        for name in ("empty", "blank"):
            check((cwd / name).read_bytes() == b"", f"Nonempty output for {name}")
        check(not (cwd / "unexpected").exists(), "Ran filter on missing canvas")
        print("Interactive rc ran paint &, accepted input and waited for Paint")
    finally:
        shell.stdin.close()
        if shell.poll() is None:
            shell.terminate()
            shell.wait(timeout=10)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("prefix", type=Path)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--wine", action="store_true")
    mode.add_argument("--reference-paint", action="store_true",
                      help="check installed plan9port Paint pixels and stop before executing the command")
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    if args.output:
        args.output.mkdir(parents=True, exist_ok=True)
    with fixture["private_display"](args.prefix, args.output) as (screen, env, cwd):
        path = cwd / "lines"
        path.write_text("Newcol\nneedle\nneedle\necho clicked >clicked\n" + "".join(f"line {i:04}\n" for i in range(500)))
        bin_dir = args.prefix.resolve() / "bin"
        if args.reference_paint:
            paint = sp.Popen([bin_dir / "paint"], cwd=cwd, env=env)
            try:
                left, top, _ = paint_popup(screen, paint)
                screen.escape()
                screen.escape()
                cross_palette(screen, left, top)
                print("Original Paint canvas, strokes and Cmd match the recorded reference")
            finally:
                paint.terminate()
                paint.wait(timeout=10)
            return
        cmd = [str(bin_dir / "acme")]
        rc = [str(bin_dir / "rc")]
        if args.wine:
            wine = shutil.which("wine") or shutil.which("wine64")
            check(wine and shutil.which("wineserver"), "Wine required")
            cmd = [wine, cmd[0] + ".exe"]
            rc = [wine, rc[0] + ".exe"]
            env = dict(os.environ, **env)
            env.pop("font", None)
            for name in ("PLAN9", "PLAN9_DISPLAY", "NAMESPACE", "WAYLAND_DISPLAY"):
                env.pop(name, None)
            env.update(WINEPREFIX=str(cwd/"wine"), WINEDEBUG="-all",
                       WINEDLLOVERRIDES="mscoree,mshtml,winemenubuilder.exe,winedbg.exe=")
        else:
            env["PLAN9_DISPLAY"] = "x11"
        try:
            if args.wine:
                sp.run([wine, "wineboot", "-i"], cwd=cwd, env=env, timeout=90, check=True)
            background_paint(screen, rc, cwd, env)
            editor = sp.Popen(cmd + ["-c1", "-W", "800x600", "-f", "/mnt/font/Fixed/15/font", "lines"],
                              cwd=cwd, env=env, stdin=sp.DEVNULL)
            try:
                exercise(screen, editor, cwd)
            finally:
                editor.terminate()
                editor.wait(timeout=10)
        finally:
            if args.wine:
                for flag in ("-k", "-w"):
                    sp.run(["wineserver", flag], env=env, timeout=30)


if __name__ == "__main__":
    main()
