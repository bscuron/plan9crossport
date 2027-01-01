"""Capture real Win32 rio/9term interactions on an isolated Xvfb and Wine."""
import argparse
from contextlib import contextmanager
import ctypes as C
from ctypes.util import find_library
import multiprocessing
import os
from pathlib import Path
import secrets
import shutil
import struct
import subprocess as sp
import tempfile
import time
import zlib


def png_chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))


def check(ok, detail):
    if not ok:
        raise RuntimeError(detail)


class Image:
    def __init__(self, width, height, data):
        self.width, self.height, self.data = width, height, data

    def row(self, x, y, width):
        offset = (self.width * 3 + 1) * y + 1 + x * 3
        return self.data[offset:offset + 3 * width]

    def color(self, x, y):
        return self.row(x, y, 1).hex()


class Cursor(C.Structure):
    _fields_ = [
        ("x", C.c_short), ("y", C.c_short),
        ("width", C.c_ushort), ("height", C.c_ushort),
        ("xhot", C.c_ushort), ("yhot", C.c_ushort),
        ("serial", C.c_ulong), ("pixels", C.POINTER(C.c_ulong)),
    ]


class XImage(C.Structure):
    _fields_ = [
        ("width", C.c_int), ("height", C.c_int), ("offset", C.c_int),
        ("format", C.c_int), ("data", C.c_void_p), ("order", C.c_int),
        ("unit", C.c_int), ("bit_order", C.c_int), ("pad", C.c_int),
        ("depth", C.c_int), ("stride", C.c_int), ("bits_per_pixel", C.c_int),
        ("red", C.c_ulong), ("green", C.c_ulong), ("blue", C.c_ulong),
    ]


def host_windows(display, ready):
    """Give Wine the X11 map and configure replies missing on bare Xvfb.

    Without WM_STATE transitions the Win32 window becomes hidden but
    Wine can leave its X window mapped. Honor every requested geometry
    without adding host decorations or interfering with input.
    """
    class Changes(C.Structure):
        _fields_ = [
            ("x", C.c_int), ("y", C.c_int), ("width", C.c_int), ("height", C.c_int),
            ("border", C.c_int), ("above", C.c_ulong), ("detail", C.c_int),
        ]

    class Request(C.Structure):
        _fields_ = [
            ("type", C.c_int), ("serial", C.c_ulong), ("sent", C.c_int),
            ("display", C.c_void_p), ("parent", C.c_ulong), ("window", C.c_ulong),
        ] + Changes._fields_ + [("mask", C.c_ulong)]

    x = C.CDLL(find_library("X11"))
    x.XOpenDisplay.restype = C.c_void_p
    d = C.c_void_p(x.XOpenDisplay(display.encode()))
    check(d.value, "Cannot open private Xvfb display")
    x.XDefaultRootWindow.restype = C.c_ulong
    root = C.c_ulong(x.XDefaultRootWindow(d))
    # SubstructureRedirectMask and SubstructureNotifyMask.
    x.XSelectInput(d, root, C.c_long((1 << 20) | (1 << 19)))
    x.XInternAtom.restype = C.c_ulong
    state = C.c_ulong(x.XInternAtom(d, b"WM_STATE", 0))
    normal = (C.c_ulong * 2)(1, 0)
    x.XSync(d, 0)

    @C.CFUNCTYPE(C.c_int, C.c_void_p, C.c_void_p)
    def gone(_, event):
        # A window may have been destroyed before its UnmapNotify arrived.
        return 0

    x.XSetErrorHandler(gone)
    ready.send(True)
    event = (C.c_long * 24)()
    request = Request.from_buffer(event)
    while True:
        x.XNextEvent(d, C.byref(event))
        window = C.c_ulong(request.window)
        if request.type == 20:  # MapRequest
            x.XMapWindow(d, window)
            x.XChangeProperty(d, window, state, state, 32, 0, normal, 2)
        elif request.type == 23:  # ConfigureRequest
            values = Changes.from_buffer(event, Request.x.offset)
            x.XConfigureWindow(d, window, request.mask, C.byref(values))
        elif request.type == 18:  # UnmapNotify
            x.XDeleteProperty(d, window, state)
        x.XFlush(d)


def watch_pixel(display, pipe, x, y):
    # Use an independent connection so sampling continues during presses,
    # screen captures and process startup.
    lib = C.CDLL(find_library("X11"))
    lib.XOpenDisplay.restype = C.c_void_p
    d = C.c_void_p(lib.XOpenDisplay(display.encode()))
    lib.XDefaultRootWindow.restype = C.c_ulong
    root = C.c_ulong(lib.XDefaultRootWindow(d))
    lib.XGetImage.restype = C.POINTER(XImage)
    pipe.send(True)
    samples = 0
    while not pipe.poll(0):
        raw = lib.XGetImage(d, root, x, y, 1, 1, C.c_ulong(-1), 2)
        check(raw, "Cannot sample private display")
        rgb = lib.XGetPixel(raw, 0, 0) & 0xffffff
        lib.XDestroyImage(raw)
        samples += 1
        if rgb != 0xffffff:
            break
    pipe.send((samples, rgb if samples else None))
    lib.XCloseDisplay(d)


@contextmanager
def steady_terminal(screen, enabled=True, point=(550, 360)):
    if not enabled:
        yield
        return
    ctx = multiprocessing.get_context("spawn")
    reader, child = ctx.Pipe()
    probe = ctx.Process(target=watch_pixel, args=(screen.env["DISPLAY"], child, *point))
    probe.start()
    try:
        check(reader.poll(10) and reader.recv(), "Flash monitor failed to start")
        yield
        reader.send(True)
        check(reader.poll(5), "Flash monitor stalled")
        count, rgb = reader.recv()
        check(rgb == 0xffffff, f"Terminal at {point} flashed at sample {count}, got {rgb!r}")
        check(count > 10, "Insufficient flash samples")
        print(f"Terminal at {point} remained visible for {count} samples", flush=True)
    finally:
        if probe.is_alive():
            probe.terminate()
        probe.join(5)
        reader.close()
        child.close()


DRAG_CURSORS = ("05-moving", "06-resizing", "06-menu-moving", "06-middle-resizing", "08-nested-sweep")


class Screen:
    def __init__(self, env, output):
        self.env = env
        self.output = output
        self.x = C.CDLL(find_library("X11"))
        self.xt = C.CDLL(find_library("Xtst"))
        self.x.XOpenDisplay.restype = C.c_void_p
        self.display = C.c_void_p(self.x.XOpenDisplay(env["DISPLAY"].encode()))
        if not self.display.value:
            raise RuntimeError("Cannot open private display")

        self.fixes = C.CDLL(find_library("Xfixes"))
        self.fixes.XFixesGetCursorImage.restype = C.POINTER(Cursor)

    def pointer(self, name):
        # XGetImage excludes the pointer. Read the composited cursor separately,
        # ignoring serial numbers since the shell and terminals own distinct handles.
        raw = self.fixes.XFixesGetCursorImage(self.display)
        check(raw, "Cannot read cursor from private display")
        try:
            cur = raw.contents
            w, h = cur.width, cur.height
            data = bytearray()
            for y in range(h):
                data.append(0)
                for x in range(w):
                    pixel = cur.pixels[y*w+x]
                    alpha = (pixel >> 24) & 255
                    for shift in (16, 8, 0):
                        channel = (pixel >> shift) & 255
                        data.append(min(255, channel * 255 // alpha) if alpha else 0)
                    data.append(alpha)
            # Win32 pads 16px cursors to the system cursor size. Compare
            # visible pixels relative to the hotspot, ignoring empty margins.
            visible = None
            if name in DRAG_CURSORS or name in ("desktop", "first", "second", "inactive", "held", "released", "aim", "box", "target", "menu-target", "menu-press", "nested-aim") or name.startswith(("border-", "reshape-")):
                visible = [f"{x-cur.xhot} {y-cur.yhot} {cur.pixels[y*w+x]:08x}\n"
                           for y in range(h) for x in range(w) if cur.pixels[y*w+x] >> 24]
                check(visible, f"Empty {name} cursor")
                (self.output / ("cursor-" + name + ".txt")).write_text("".join(visible))
            header = struct.pack(">2I5B", w, h, 8, 6, 0, 0, 0)
            png = b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", header)
            png += png_chunk(b"IDAT", zlib.compress(data)) + png_chunk(b"IEND", b"")
            (self.output / ("cursor-" + name + ".png")).write_bytes(png)
            if name in ("desktop", "first", "second", "inactive"):
                return visible
            return cur.xhot, cur.yhot, png
        finally:
            self.x.XFree(raw)

    def move(self, x, y):
        self.xt.XTestFakeMotionEvent(self.display, 0, x, y, C.c_ulong(0))
        self.x.XSync(self.display, 0)
        time.sleep(.08)

    def button(self, button, pressed):
        self.xt.XTestFakeButtonEvent(self.display, button, int(pressed), C.c_ulong(0))
        self.x.XSync(self.display, 0)
        time.sleep(.2)

    def click(self, button, x, y):
        self.move(x, y)
        self.button(button, True)
        self.button(button, False)

    def acme_scroll_stop(self, bar, end):
        # Wine can omit captured motion outside the client. Repeating the
        # same bottom stop also catches a suppressed second cursor warp.
        for dy in (80, 40):
            self.move(bar+240, end+dy)
            for _ in range(40):
                if self.pointer_state()[:2] == (bar, end-1):
                    shot = self.snapshot(f"acme-outside-{dy}")
                    if shot.color(bar, end-1) == "ffffea" and shot.color(bar, end-5) == "99994c":
                        break
                time.sleep(.05)
            else:
                raise RuntimeError(f"Acme missed bottom scroll stop at {(bar, end-1)}, pointer {self.pointer_state()[:2]}")

    def terminal_button_three(self, before):
        # A plain press in 9term text must leave the terminal unobscured.
        self.move(320, 310)
        self.button(3, True)
        try:
            during = self.snapshot("07-terminal-button-three")
            for y in range(210, 410):
                check(during.row(220, y, 200) == before.row(220, y, 200),
                      "Button three in terminal text opened a menu")
        finally:
            self.button(3, False)

    def pointer_state(self):
        root, child = C.c_ulong(), C.c_ulong()
        x, y, local_x, local_y = (C.c_int() for _ in range(4))
        buttons = C.c_uint()
        self.x.XDefaultRootWindow.restype = C.c_ulong
        window = C.c_ulong(self.x.XDefaultRootWindow(self.display))
        ok = self.x.XQueryPointer(self.display, window, C.byref(root), C.byref(child),
                                  C.byref(x), C.byref(y), C.byref(local_x), C.byref(local_y),
                                  C.byref(buttons))
        check(ok, "Pointer left the isolated screen")
        return x.value, y.value, child.value, buttons.value

    def drag(self, button, x, y, dx, dy, preview=None):
        self.move(x, y)
        if preview == "02-sweep-first":
            self.pointer("aim")
        elif preview == "06-menu-moving":
            self.pointer("menu-target")
        elif preview == "08-nested-sweep":
            self.pointer("nested-aim")
        if preview:
            start = self.pointer_state()
            check(start[:2] == (x, y), f"{preview}: expected pointer at {(x, y)}, got {start}")
        self.button(button, True)
        if preview == "06-menu-moving":
            self.pointer("menu-press")
        for i in range(1, 8):
            self.move(x + dx * i // 7, y + dy * i // 7)
        if preview:
            time.sleep(.15)
            end = self.pointer_state()
            check(end[:2] == (x + dx, y + dy) and end[3] & (128 << button),
                  f"{preview}: drag from {start} missed endpoint or lost button {button}, got {end}")
            if preview == "02-sweep-first":
                self.pointer("box")
            if preview in DRAG_CURSORS:
                self.pointer(preview)
            shot = self.outline_snapshot(preview)
        self.button(button, False)
        if preview:
            return shot

    def outline_snapshot(self, preview):
        shot = self.snapshot(preview)
        # XSync on the input connection cannot flush the manager's drawing.
        # Keep the button down for at most another half second if the
        # screen still lacks even one four-pixel segment of the outline.
        for _ in range(5):
            if b"\xdd\x00\x00" * 4 in shot.data:
                break
            time.sleep(.1)
            shot = self.snapshot(preview)
        return shot

    def escape(self):
        code = self.x.XKeysymToKeycode(self.display, C.c_ulong(0xff1b))
        for down in (1, 0):
            self.xt.XTestFakeKeyEvent(self.display, code, down, C.c_ulong(10))
        self.x.XSync(self.display, 0)
        time.sleep(.45)

    def type(self, chars):
        self.x.XKeycodeToKeysym.restype = C.c_ulong
        shift = self.x.XKeysymToKeycode(self.display, C.c_ulong(0xffe1))
        for c in chars:
            symbol = 0xff0d if c == "\n" else ord(c)
            code = self.x.XKeysymToKeycode(self.display, C.c_ulong(symbol))
            if not code:
                raise RuntimeError("No keycode for " + repr(c))
            shifted = self.x.XKeycodeToKeysym(self.display, code, 0) != symbol
            if shifted:
                self.xt.XTestFakeKeyEvent(self.display, shift, 1, C.c_ulong(5))
            for state in (1, 0):
                self.xt.XTestFakeKeyEvent(self.display, code, state, C.c_ulong(10))
            if shifted:
                self.xt.XTestFakeKeyEvent(self.display, shift, 0, C.c_ulong(5))
        self.x.XSync(self.display, 0)
        time.sleep(.5)

    def snapshot(self, name):
        # Read the composed screen directly. Some builds of xwd replace
        # the narrow frame windows with black strips.
        # The display is always a private 24-bit Xvfb screen.
        width, height = 1280, 800
        self.x.XDefaultRootWindow.restype = C.c_ulong
        root = self.x.XDefaultRootWindow(self.display)
        self.x.XGetImage.restype = C.POINTER(XImage)
        raw = self.x.XGetImage(self.display, C.c_ulong(root), 0, 0, width, height, C.c_ulong(-1), 2)
        if not raw:
            raise RuntimeError("XGetImage failed")
        try:
            h = raw.contents
            step = h.bits_per_pixel // 8
            if step not in (3, 4) or (h.red, h.green, h.blue) != (0xff0000, 0xff00, 0xff):
                raise RuntimeError("Unexpected Xvfb image format")
            image = bytearray()
            for y in range(height):
                row = C.string_at(h.data + h.stride * y, width * step)
                rgb = bytearray(width * 3)
                for i, src in enumerate((2, 1, 0) if h.order == 0 else range(step - 3, step)):
                    rgb[i::3] = row[src::step]
                image.append(0)
                image.extend(rgb)
        finally:
            self.x.XDestroyImage(raw)
        png = b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", struct.pack(">2I5B", width, height, 8, 2, 0, 0, 0))
        png += png_chunk(b"IDAT", zlib.compress(image)) + png_chunk(b"IEND", b"")
        path = self.output / (name + ".png")
        path.write_bytes(png)
        print(path, flush=True)
        return Image(width, height, image)


def check_outline(shot, x, y, w, h):
    red = bytes.fromhex("dd0000")
    for row in range(h):
        line = shot.row(x, y + row, w)
        if row < 4 or row >= h - 4:
            check(line == red * w, f"Obscured horizontal outline at {x},{y + row}")
        else:
            check(line[:12] == line[-12:] == red * 4, f"Obscured vertical outline at y={y + row}")
    # Sample perpendicular to each edge, including one pixel either side.
    for edge_x, edge_y, dx, dy in ((x, y + h // 2, 1, 0), (x + w - 1, y + h // 2, -1, 0),
                                   (x + w // 2, y, 0, 1), (x + w // 2, y + h - 1, 0, -1)):
        for i in range(-1, 5):
            px, py = edge_x + dx * i, edge_y + dy * i
            check((shot.color(px, py) == "dd0000") == (0 <= i < 4),
                  f"Expected a four-pixel red outline at {edge_x},{edge_y}, got {shot.color(px, py)} at {px},{py}")


def check_frame(shot, x, y, w, h, active):
    color = "55aaaa" if active else "9eeeee"
    for dx, dy in ((2, h // 2), (w - 2, h // 2), (w // 2, 2), (w // 2, h - 2)):
        check(shot.color(x + dx, y + dy) == color,
              f"Wrong frame color at {x + dx},{y + dy}")


def border_cursors(screen, x, y, w, h):
    for name, dx, dy in (("n", w//2, 2), ("ne", w-12, 2), ("e", w-2, h//2),
                         ("se", w-2, h-12), ("s", w//2, h-2), ("sw", 12, h-2),
                         ("w", 2, h//2), ("nw", 2, 12)):
        screen.move(x + dx, y + dy)
        time.sleep(.08)
        screen.pointer("border-" + name)
    screen.move(x + 200, y + 180)


def desktops(screen, first, background):
    # The middle-button menu and wheel switch only on the background.
    screen.move(855, 150)
    screen.button(2, True)
    screen.snapshot("03-desktops")
    screen.move(855, 166)
    screen.button(2, False)
    time.sleep(.4)
    empty = screen.snapshot("03-two")
    check(empty.data == background.data, "Second desktop was not empty")
    screen.click(5, 855, 166)
    check(screen.snapshot("03-end").data == empty.data, "Wheel wrapped past desktop Two")
    screen.click(4, 855, 166)
    time.sleep(.4)
    check(screen.snapshot("03-back").data == first.data, "Wheel did not restore desktop One")
    screen.click(4, 855, 166)
    check(screen.snapshot("03-start").data == first.data, "Wheel wrapped before desktop One")


def reshape_checks(screen):
    # Reshape is already selected. Use a second client so the original
    # forward sweep and the following New still see their usual geometry.
    first = (40, 160, 570, 328)
    second = (655, 215, 503, 410)
    smaller = (715, 265, 395, 300)

    def cursor(stage, expected):
        name = "reshape-" + stage
        wanted = (screen.output / f"cursor-{expected}.txt").read_bytes()
        for _ in range(10):
            screen.pointer(name)
            if (screen.output / f"cursor-{name}.txt").read_bytes() == wanted:
                return
            time.sleep(.05)
        raise AssertionError(f"{name} did not show the {expected} cursor")

    def pick():
        screen.move(850, 380)
        cursor("target", "target")
        # A real click can finish between the manager's 16ms timer ticks.
        for pressed in (1, 0):
            screen.xt.XTestFakeButtonEvent(screen.display, 3, pressed, C.c_ulong(5))
        screen.x.XSync(screen.display, 0)
        cursor("aim", "aim")

    # Releasing over another client aborts selectwin before the sweep.
    screen.drag(3, 850, 380, -530, -70)
    screen.move(950, 100)
    cursor("pick-abort", "desktop")
    unchanged = screen.snapshot("reshape-pick-abort")
    check_frame(unchanged, *first, True)
    check_frame(unchanged, *second, False)

    # A second button during the sweep cancels even a valid rectangle.
    screen.click(3, 950, 100)
    pick()
    screen.move(1110, 565)
    screen.button(3, True)
    screen.move(715, 265)
    cursor("abort-box", "box")
    check_outline(screen.outline_snapshot("reshape-cancelling"), *smaller)
    screen.button(1, True)
    screen.button(1, False)
    screen.button(3, False)
    screen.move(950, 100)
    cursor("sweep-abort", "desktop")
    cancelled = screen.snapshot("reshape-cancelled")
    check_frame(cancelled, *first, True)
    check_frame(cancelled, *second, False)
    check(cancelled.color(716, 266) != "dd0000", "Cancelled Reshape left its outline")

    # Both endpoints and the entire reverse drag are over the client.
    screen.click(3, 950, 100)
    pick()
    screen.move(1110, 565)
    screen.button(3, True)
    cursor("box", "box")
    # Repeatedly expose the lower corners by shrinking and expanding.
    # A single sample can miss a stale square copied from the client.
    for _ in range(3):
        screen.move(915, 420)
        screen.move(715, 265)
        cursor("reverse", "box")
        preview = screen.outline_snapshot("reshape-reverse")
        check_outline(preview, *smaller)
        check_frame(preview, *second, False)
    screen.button(3, False)
    screen.move(850, 380)
    cursor("released", "second")
    changed = screen.snapshot("reshape-reversed")
    check_frame(changed, *smaller, True)
    check_frame(changed, *first, False)

    # Pick the second client, then start the rectangle inside the first.
    # Neither the sweep press nor crossing the gap may retarget Reshape.
    screen.click(3, 950, 100)
    pick()
    across = (510, 270, 545, 270)
    preview = screen.drag(3, *across, "reshape-across")
    check_outline(preview, *across)
    check_frame(preview, *smaller, True)
    check_frame(screen.snapshot("reshape-across-done"), *across, True)

    screen.click(3, 950, 100)
    screen.click(3, 850, 380)
    check_outline(screen.drag(3, *second, "reshape-restoring"), *second)
    restored = screen.snapshot("reshape-restored")
    check_frame(restored, *second, True)
    check_frame(restored, *first, False)
    screen.click(3, 950, 100)


def acme_chord(screen, rio, env, wine):
    # Exercise the native capture transitions rather than only posting
    # messages. Check disk contents as well as recording the selection.
    cwd = Path(env["WINEPREFIX"]) / "drive_c"
    file = cwd / "chord.txt"
    tail = b"123456789\n" * 500
    file.write_bytes("abcdeλ\nsecond\n".encode() + tail)
    manager = sp.Popen([wine, str(rio)], cwd=cwd, env=env)
    time.sleep(1)
    editor = sp.Popen([wine, str(rio.with_name("acme.exe")), "-c1", "-W", "1000x600",
                       "-f", "/mnt/font/Fixed/15/font", file.name], cwd=cwd, env=env)
    try:
        for _ in range(20):
            time.sleep(.4)
            shot = screen.snapshot("acme-original")
            top = next((y for y in range(800) if shot.color(600, y) == "eaffff"), None)
            # rio replaces the Wine title bar and resizes the client.
            # Wait for Acme to paint all the way to both frame edges.
            if not top or shot.color(600, top-1) != "55aaaa":
                continue
            row = next((y for y in range(top, 700) if shot.color(600, y) == "ffffea"), None)
            if row is None:
                continue
            end = next((y for y in range(row, 800) if shot.color(600, y) != "ffffea"), None)
            if end and shot.color(600, end) == "55aaaa":
                break
        else:
            raise RuntimeError("Acme did not fill the rio frame")
        left = next(x for x in range(1280) if shot.color(x, row + 3) == "ffffea")
        bar = left + 6
        screen.move(bar, row + 2)
        screen.button(2, True)
        screen.acme_scroll_stop(bar, end)
        screen.move(bar + 120, row)
        for _ in range(40):
            if screen.pointer_state()[:2] == (bar, row + 1) and screen.snapshot("acme-top").color(bar, row) == "ffffea":
                break
            time.sleep(.05)
        else:
            raise RuntimeError("Acme did not return to the top of its scrollbar")
        screen.button(2, False)
        screen.move(left + 17, row + 3)
        screen.button(1, True)
        screen.move(left + 62, row + 3)
        screen.snapshot("acme-selection")
        screen.button(2, True)
        screen.button(2, False)
        screen.snapshot("acme-cut")
        screen.button(1, False)
        screen.click(2, left + 142, top + 7)  # Putall
        for _ in range(50):
            if file.read_bytes() == "λ\nsecond\n".encode() + tail:
                break
            time.sleep(.05)
        else:
            raise RuntimeError(("B1-B2 cut did not save the expected text", file.read_bytes()[:40]))
        print("Acme B1-B2 cut under Windows rio passed")
    finally:
        for proc in (editor, manager):
            if proc.poll() is None:
                proc.terminate()
            proc.wait(timeout=5)


def exercise(screen, rio, env, wine, font):
    # A predictable, private working directory keeps host paths off screen.
    cwd = Path(env["WINEPREFIX"]) / "drive_c"
    command = [wine, str(rio), "-virtuals", "2"]
    live = os.environ.get("RIO_TEST_LIVE") == "1"
    if live:
        command.append("-live")
    grey = os.environ.get("RIO_TEST_GREY") == "1"
    if grey:
        command.append("-grey")
    if font:
        target = cwd / font.name
        shutil.copyfile(font, target)
        command.extend(["-font", target.name])
    proc = sp.Popen(command, cwd=cwd, env=env, stdin=sp.DEVNULL)
    time.sleep(2)
    check(proc.poll() is None, "rio exited on startup")
    screen.move(630, 110)
    # devdraw bigarrow and rio bigarrow share pixels. The terminal's
    # hotspot is (1,1), while the root arrow is anchored at (0,0).
    arrow = []
    for line in screen.pointer("desktop"):
        x, y, pixel = line.split()
        arrow.append(f"{int(x)-1} {int(y)-1} {pixel}\n")
    desktop = screen.snapshot("01-desktop")
    if grey:
        for x in range(8):
            for y in range(8):
                expected = "000000" if x % 4 == 2 * (y % 2) else "ffffff"
                check(desktop.color(x, y) == expected, "Wrong rio -grey pattern")
    else:
        check(desktop.color(500, 500) == "4d4d4d", "Missing rio desktop")
    for i, (x, y, label) in enumerate(((40, 90, "first"), (655, 215, "second"))):
        screen.move(620, 110)
        with steady_terminal(screen, i == 1):
            screen.button(3, True)
            if i == 0:
                # XSync acknowledges the injected press before Wine has
                # necessarily painted the menu. Only retry an unchanged
                # desktop. Any visible but incorrect menu must still fail.
                deadline = time.monotonic() + 2
                while True:
                    menu = screen.snapshot("02-menu")
                    if menu.data != desktop.data or time.monotonic() >= deadline:
                        break
                    time.sleep(.05)
                check(menu.color(590, 110) == "448844" and menu.color(590, 180) == "e9ffe9",
                      "Missing New selection or menu background")
            screen.button(3, False)
            outline = screen.drag(3, x, y, 570, 410, "02-sweep-" + label)
            check_outline(outline, x, y, 570, 410)
            time.sleep(1)
        screen.move(x + 200, y + 180)
        check(screen.pointer(label) == arrow, "Hover cursor changed on " + label + " terminal")
        screen.click(1, x + 200, y + 180)
        # Echo the same rc list through file redirection and to the terminal.
        screen.type(f"x=(rio {label}); echo $x>{label}.txt; echo $x\n")
        output = cwd / (label + ".txt")
        for _ in range(30):
            expanded = output.is_file() and output.read_bytes() == f"rio {label}\n".encode()
            if expanded:
                break
            time.sleep(.1)
        shot = screen.snapshot("04-pair" if i else "03-first")
        check(shot.color(x + 200, y + 180) == "ffffff", "Missing 9term text area")
        check(expanded, "rc list expansion failed in " + label + " terminal")
        check_frame(shot, x, y, 570, 410, True)
        if i == 0:
            screen.escape()
            screen.move(x + 210, y + 180)
            screen.pointer("held")
            held = screen.snapshot("hold-on")
            check(held.color(x+2, y+120) == "000099", "Missing 9term hold border")
            screen.escape()
            screen.move(x + 200, y + 180)
            screen.pointer("released")
            check_frame(screen.snapshot("hold-off"), x, y, 570, 410, True)
            desktops(screen, shot, desktop)
            border_cursors(screen, x, y, 570, 410)
    check_frame(shot, 40, 90, 570, 410, False)
    screen.move(245, 280)
    check(screen.pointer("inactive") == arrow, "Hover cursor changed on inactive terminal")
    screen.move(632, 340)
    with steady_terminal(screen):
        screen.button(3, True)
        overlay = screen.snapshot("04-menu-over-terminals")
        check(overlay.color(603, 340) == "448844", "Menu hidden behind 9term")
        screen.move(640, 510)
        screen.button(3, False)
    # Button three moves a frame. Button one resizes an edge.
    moving = screen.drag(3, 330, 92, 20, 110, "05-moving")
    check_outline(moving, 60, 200, 570, 410)
    check_frame(moving, 655, 215, 570, 410, True)
    moved = screen.snapshot("05-moved")
    check_frame(moved, 60, 200, 570, 410, True)
    check_frame(moved, 655, 215, 570, 410, False)
    if live:
        screen.move(628, 390)
        screen.button(1, True)
        screen.move(500, 390)
        time.sleep(.4)
        shrink = screen.snapshot("live-shrink")
        check_outline(shrink, 60, 200, 440, 410)
        check(shrink.color(555, 365) == desktop.color(555, 365), "Resize did not expose desktop")
        screen.escape()
        check_outline(screen.snapshot("live-escape"), 60, 200, 440, 410)
        screen.button(2, True)
        check_frame(screen.snapshot("live-chord"), 60, 200, 570, 410, True)
        screen.button(2, False)
        screen.button(1, False)
        check_frame(screen.snapshot("chord-release"), 60, 200, 570, 410, True)
    resizing = screen.drag(1, 1223, 434, -65, 0, "06-resizing")
    check_outline(resizing, 655, 215, 503, 410)
    check_frame(resizing, 60, 200, 570, 410, True)
    resized = screen.snapshot("06-resized")
    check_frame(resized, 60, 200, 570, 410, False)
    check_frame(resized, 655, 215, 503, 410, True)
    # The previous selection opens under the pointer. Choose Move, then
    # drag from inside the client, keeping button 3 down through the move.
    screen.drag(3, 950, 100, 0, 32)
    moving = screen.drag(3, 310, 370, -20, -40, "06-menu-moving")
    check_outline(moving, 40, 160, 570, 410)
    check_frame(moving, 655, 215, 503, 410, True)
    check_frame(screen.snapshot("06-menu-moved"), 40, 160, 570, 410, True)
    middle = screen.drag(2, 370, 568, 0, -80, "06-middle-resizing")
    check_outline(middle, 40, 160, 570, 328)
    check_frame(screen.snapshot("06-middle-resized"), 40, 160, 570, 328, True)
    for shot, x, y in ((resizing, 1200, 450), (middle, 275, 535)):
        expected = desktop.color(x, y) if live else "ffffff"
        check(shot.color(x, y) == expected, "Wrong client bounds while resize button held")
    # Reshape is one row above Move. Select the first terminal, then sweep.
    screen.drag(3, 950, 100, 0, -16)
    screen.pointer("target")
    reshape_checks(screen)
    screen.click(3, 320, 310)
    shaping = screen.drag(3, 115, 145, 430, 515, "07-reshaping")
    check_outline(shaping, 115, 145, 430, 515)
    shaped = screen.snapshot("07-reshaped")
    check_frame(shaped, 115, 145, 430, 515, True)
    screen.terminal_button_three(shaped)
    # Open New on the desktop. Both corners of the new sweep
    # lie over the first terminal so mouse capture must survive the drag.
    with steady_terminal(screen, point=(800, 350)):
        screen.drag(3, 950, 100, 0, -16)
        nested = screen.drag(3, 170, 235, 315, 270, "08-nested-sweep")
        check_outline(nested, 170, 235, 315, 270)
        time.sleep(1)
    inside = screen.snapshot("08-nested")
    check_frame(inside, 170, 235, 315, 270, True)
    check_frame(inside, 115, 145, 430, 515, False)
    # New was the last selection. Hide is four rows lower. The hidden
    # window then appears one row below Hide on the next invocation.
    screen.drag(3, 940, 110, 0, 64)
    screen.click(3, 315, 351)
    time.sleep(.4)
    hidden = screen.snapshot("09-hidden")
    check_frame(hidden, 115, 145, 430, 515, True)
    # Compare the entire exposed area with the same client before New.
    for y in range(235, 505):
        check(hidden.row(170, y, 315) == shaped.row(170, y, 315), "Stale terminal after Hide")
    screen.move(950, 132)
    screen.button(3, True)
    screen.snapshot("09-restore-menu")
    screen.move(950, 148)
    screen.button(3, False)
    time.sleep(.4)
    visible = screen.snapshot("09-visible")
    check_frame(visible, 170, 235, 315, 270, True)
    check_frame(visible, 115, 145, 430, 515, False)
    # Start a GUI app independently of rio, then verify that rio releases it.
    note = sp.Popen([wine, "notepad"], cwd=cwd, env=env, stdin=sp.DEVNULL)
    time.sleep(1)
    managed = screen.snapshot("10-notepad")
    check(note.poll() is None and managed.data != visible.data, "Notepad failed to appear")
    sp.run([wine, str(rio), "exit"], cwd=cwd, env=env, timeout=10, check=True)
    check(proc.wait(timeout=10) == 0, "rio exit failed")
    time.sleep(.5)
    restored = screen.snapshot("11-restored")
    check(note.poll() is None and restored.data != managed.data, "External window lost on exit")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--acme-chord", action="store_true", help="exercise Acme cut in rio on a private desktop")
    parser.add_argument("prefix", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--font", type=Path, help="use a matching local X11 PCF menu font")
    args = parser.parse_args()
    rio = (args.prefix / "bin" / "rio.exe").resolve()
    if not all((rio.parent / name).is_file() for name in ("rio.exe", "9.exe", "echo.exe")):
        parser.error("Expected installed rio.exe, 9.exe and echo.exe in bin")
    wine = shutil.which("wine") or shutil.which("wine64")
    if not wine or not shutil.which("wineserver"):
        parser.error("Wine is required")
    args.output.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(prefix="p9-rio-") as root:
        env = os.environ
        for var in ("PLAN9_DISPLAY", "PLAN9", "DEVDRAW", "WAYLAND_DISPLAY", "font", "PLAN9_RIO"):
            env.pop(var, None)
        env.update(DISPLAY=f":{5000 + secrets.randbelow(4000)}", XAUTHORITY=root + "/auth",
                   WINEPREFIX=root + "/wine", WINEDEBUG="-all",
                   WINEDLLOVERRIDES="mscoree,mshtml,winemenubuilder.exe,winedbg.exe=")
        Path(env["XAUTHORITY"]).touch()
        sp.run(["xauth", "add", env["DISPLAY"], ".", secrets.token_hex(16)], env=env, check=True)
        server = sp.Popen(["Xvfb", env["DISPLAY"], "-screen", "0", "1280x800x24",
                           "-nolisten", "tcp", "-auth", env["XAUTHORITY"]], env=env)
        host = None
        try:
            lock = Path("/tmp/.X" + env["DISPLAY"][1:] + "-lock")
            for _ in range(50):
                if server.poll() is not None:
                    raise RuntimeError("Private Xvfb failed to start")
                if lock.is_file() and lock.read_text().strip() == str(server.pid) and not sp.run(
                        ["xdpyinfo"], env=env, stdout=sp.DEVNULL, stderr=sp.DEVNULL).returncode:
                    break
                time.sleep(.1)
            else:
                raise RuntimeError("Display not ready")
            ctx = multiprocessing.get_context("spawn")
            ready, sender = ctx.Pipe(duplex=False)
            host = ctx.Process(target=host_windows, args=(env["DISPLAY"], sender))
            host.start()
            sender.close()
            check(ready.poll(10) and ready.recv(), "Private X11 host failed to start")
            ready.close()
            screen = Screen(env, args.output)
            try:
                sp.run([wine, "wineboot", "-i"], env=env, timeout=90, check=True,
                       stdout=sp.DEVNULL, stderr=sp.DEVNULL)
                if args.acme_chord:
                    acme_chord(screen, rio, env, wine)
                else:
                    exercise(screen, rio, env, wine, args.font)
                check(host.is_alive(), "Private X11 host stopped unexpectedly")
            finally:
                screen.x.XCloseDisplay(screen.display)
                sp.run(["wineserver", "-k"], env=env, timeout=15)
                sp.run(["wineserver", "-w"], env=env, timeout=30)
        finally:
            if host is not None and host.pid is not None:
                host.terminate()
                host.join(5)
            server.terminate()
            server.wait(timeout=10)


if __name__ == "__main__":
    main()
