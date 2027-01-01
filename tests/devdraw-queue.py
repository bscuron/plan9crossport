"""Exercise pending read limits and reply ordering on isolated X11 servers."""
import ctypes as C
import os
from pathlib import Path
import runpy
import select
import struct
import subprocess as sp
import time

private_display = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))["private_display"]


def packet(tag, kind, data=b""):
    return struct.pack(">IBB", 6 + len(data), tag, kind) + data


def string(data):
    return struct.pack(">I", len(data)) + data


def check_restore(screen, stream, expect, receive, window, resized):
    x, d = screen.x, screen.display
    x.XGetImage.restype = C.c_void_p
    x.XSetWindowBackground(d, window, 0x456789)

    def wait_pixel(stage, expected):
        deadline = time.monotonic() + 2
        while True:
            image = C.c_void_p(x.XGetImage(d, window, 43, 56, 1, 1, C.c_ulong(-1), 2))
            if not image:
                raise RuntimeError("XGetImage failed")
            pixel = x.XGetPixel(image, 0, 0) & 0xffffff
            x.XDestroyImage(image)
            if pixel == expected:
                return
            if time.monotonic() >= deadline:
                raise AssertionError((stage, hex(pixel), hex(expected)))
            time.sleep(.01)

    def draw(commands):
        stream.write(packet(1, 22, string(commands)))
        expect(1, 23, struct.pack(">I", len(commands)))

    class MapEvent(C.Structure):
        _fields_ = [("type", C.c_int), ("serial", C.c_ulong), ("sent", C.c_int),
                    ("display", C.c_void_p), ("event", C.c_ulong), ("window", C.c_ulong),
                    ("override", C.c_int)]

    class ExposeEvent(C.Structure):
        _fields_ = MapEvent._fields_[:5] + [(name, C.c_int) for name in
                                            ("x", "y", "width", "height", "count")]

    load = b"y" + struct.pack("<5I", 0, 43, 56, 44, 57)
    draw(b"J" + load + struct.pack("<I", 0x123456) + b"v")
    wait_pixel("flush", 0x123456)
    # Clear without generating an Expose. Send MapNotify separately to
    # avoid the implicit Expose that an actual remap would produce.
    for stage in ("focus", "map", "expose"):
        x.XClearArea(d, window, 43, 56, 1, 1, False)
        wait_pixel("damage", 0x456789)
        if stage == "focus":
            x.XSetInputFocus(d, 1, 0, 0)
            x.XSetInputFocus(d, window, 0, 0)
        else:
            buf = (C.c_long * 24)()
            if stage == "map":
                event = MapEvent.from_buffer(buf)
                event.type, event.event, event.window = 19, window.value, window.value
                mask = 1 << 17
            else:
                # The first rectangle in a series is enough to restore
                # the whole image, even outside this rectangle.
                event = ExposeEvent.from_buffer(buf)
                event.type, event.event = 12, window.value
                event.width = event.height = event.count = 1
                mask = 1 << 15
            x.XSendEvent(d, window, False, mask, C.byref(buf))
        x.XSync(d, 0)
        wait_pixel(stage, 0x123456 if stage == "focus" else 0x777777)
        if stage == "focus":
            # A write without v still updates the backing store.
            draw(load + struct.pack("<I", 0x777777))

    def resize(width, height):
        x.XResizeWindow(d, window, width, height)
        x.XSync(d, 0)
        resized((0, 0, width, height))

    def refocus(stage, expected):
        x.XClearArea(d, window, 43, 56, 1, 1, False)
        x.XSetInputFocus(d, 1, 0, 0)
        x.XSetInputFocus(d, window, 0, 0)
        x.XSync(d, 0)
        wait_pixel(stage, expected)

    # A bare v does not switch pixmaps. Writes through the original
    # binding still reach the visible backing store while resizing.
    draw(b"v")
    resize(220, 190)
    draw(b"v")
    refocus("empty flush", 0x777777)
    draw(load + struct.pack("<I", 0x998877))
    refocus("old binding", 0x998877)
    resize(160, 140)
    draw(b"f" + bytes(4) + b"J")
    refocus("reattached", 0x998877)
    draw(load + struct.pack("<I", 0x558899))
    refocus("pending frame", 0x998877)
    draw(b"v")
    wait_pixel("first flush after resize", 0x558899)

    def alias(i):
        label = bytes([ord("a") + i])
        return b"N" + bytes(4) + b"\1\1" + label + b"n" + struct.pack("<I", i) + b"\1" + label

    def alloc(i, color):
        area = (40, 50, 55, 70)
        return b"b" + struct.pack("<IIBIB9I", i, 1, 0, 0x68081828, 0, *area, *area, color)

    def put(i, rgb):
        return b"y" + struct.pack("<6I", i, 43, 56, 44, 57, rgb)

    def readback(i, expected):
        draw(b"r" + struct.pack("<5I", i, 43, 56, 44, 57))
        stream.write(packet(1, 20, struct.pack(">I", 4)))
        tag, kind, body = receive()
        if (tag, kind, body[:4]) != (1, 21, struct.pack(">I", 4)):
            raise AssertionError((tag, kind, body))
        actual = struct.unpack("<I", body[4:])[0] & 0xffffff
        if actual != expected:
            raise AssertionError((i, hex(actual), hex(expected)))

    # Keep a public screen attached to the old image zero through S/F.
    # Its windows still affect that bitmap after f0/J replaces the binding.
    draw(alias(8))
    for old in (8, 9):
        draw(b"A" + struct.pack("<IIIB", 1, 0, 0, 1) +
             b"S" + struct.pack("<II", 1, 0x68081828) + b"F" + struct.pack("<I", 1) +
             alloc(3, 0xff0000ff) + b"v")
        wait_pixel("public screen", 0xff0000)
        resize(190 + old, 180)
        # Write through a named alias so the new frame has known content
        # without a pending flush for image zero itself.
        draw(b"f" + bytes(4) + b"J" + alias(old + 1) + put(old + 1, 0x44cc22))
        draw(put(3, 0x123456) + b"v")
        refocus("old screen window", 0x123456)
        readback(old, 0x123456)
        readback(0, 0x44cc22)
        if old == 8:
            draw(alloc(4, 0x3344ffff) + b"v")
            readback(old, 0x3344ff)
            draw(b"f" + struct.pack("<I", 4))
        else:
            draw(b"o" + struct.pack("<5I", 3, 40, 50, 41, 50) + b"v")
            readback(old, 0xff0000)
        wait_pixel("old window geometry flushed", 0x44cc22)
        draw(b"f" + struct.pack("<I", 3) + b"F" + struct.pack("<I", 1) +
             b"f" + struct.pack("<I", old))
    draw(b"f" + struct.pack("<I", 10))
    draw(b"f" + bytes(4))


def check_bounce(screen, stream, expect):
    class ButtonEvent(C.Structure):
        _fields_ = [
            ("type", C.c_int), ("serial", C.c_ulong), ("sent", C.c_int),
            ("display", C.c_void_p), ("window", C.c_ulong), ("root", C.c_ulong),
            ("child", C.c_ulong), ("time", C.c_ulong), ("x", C.c_int),
            ("y", C.c_int), ("root_x", C.c_int), ("root_y", C.c_int),
            ("state", C.c_uint), ("button", C.c_uint), ("same_screen", C.c_int),
        ]

    # Subscribe in place of the window manager, on a private server only.
    x, d = screen.x, screen.display
    x.XDefaultRootWindow.restype = C.c_ulong
    root = x.XDefaultRootWindow(d)
    x.XSelectInput(d, root, 4)  # ButtonPressMask
    x.XSync(d, 0)
    event = (C.c_long * 24)()
    for mask, button in ((4, 3), (6, 2), (7, 1), (8, 0)):
        stream.write(packet(8, 8, struct.pack(">iiI", -5, 12, mask)))
        expect(8, 9, b"")
        deadline = time.monotonic() + 3
        while not x.XCheckTypedWindowEvent(d, root, 4, C.byref(event)):
            if time.monotonic() >= deadline:
                raise TimeoutError("no bounced ButtonPress on root")
            time.sleep(.01)
        e = ButtonEvent.from_buffer(event)
        actual = (e.sent, e.root, e.child, e.time, e.x, e.y, e.root_x, e.root_y,
                  e.state, e.button, e.same_screen)
        expected = (1, root, 0, 0, 24, 43, 24, 43, 0, button, 1)
        if actual != expected:
            raise AssertionError((mask, actual, expected))


def check_cursors(screen, stream, expect):
    # X11 uses the small cursor even when the large one has different
    # content and hotspot. Compare all pixels, including transparent rows.
    screen.move(80, 80)
    def capture(name, hotspot):
        deadline = time.monotonic() + 2
        while True:
            image = screen.pointer(name)
            if image[:2] == hotspot:
                return image
            if time.monotonic() >= deadline:
                raise AssertionError((name, image[:2], hotspot))
            time.sleep(.01)

    arrow = capture("initial", (1, 1))
    small = struct.pack(">ii", -3, -2) + b"\x40" + bytes(31) + b"\x80" + bytes(30) + b"\x01"
    large = struct.pack(">ii", -8, -9) + bytes(128) + b"\xff" * 128
    for kind, cursor in ((6, small), (28, small + large)):
        stream.write(packet(1, kind, cursor + b"\0"))
        expect(1, kind + 1, b"")
        image = capture(f"custom-{kind}", (3, 2))
        if kind == 6:
            first = image
        elif image != first:
            raise AssertionError("Tcursor and Tcursor2 differ")
        stream.write(packet(1, kind, cursor + b"\1"))
        expect(1, kind + 1, b"")
        if capture(f"reset-{kind}", (1, 1)) != arrow:
            raise AssertionError("cursor reset failed")
    return arrow, first


def exercise(server, plan9, fullscreen=False):
    with private_display(plan9) as (screen, env, cwd):
        screen.move(900, 600)
        if not fullscreen:
            # Install Linefeed, hyphen, a Latin-1 letter and dead keys on this
            # private display before the servers read their keyboard maps.
            symbols = (C.c_ulong * 8)(0xff0a, 0xad, 0xe9, 0xfe50, 0xfe51, 0xfe52, 0xfe53, 0xfe57)
            screen.x.XChangeKeyboardMapping(screen.display, 248, 1, symbols, len(symbols))
            screen.x.XSync(screen.display, 0)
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
            if fullscreen:
                focus = C.c_ulong()
                screen.x.XGetInputFocus(screen.display, C.byref(focus), C.byref(C.c_int()))

                def resized(bounds):
                    proc.stdin.write(packet(1, 2))
                    tag, kind, body = receive()
                    if (tag, kind, body[13]) != (1, 3, 1):
                        raise AssertionError((server, tag, kind, body))
                    windows = sp.check_output(["xshove"], env=env, cwd=cwd, timeout=3, text=True)
                    actual = tuple(map(int, windows.split()[1].split(",")))
                    if actual != bounds:
                        raise AssertionError((server, actual, bounds))

                def toggle(bounds):
                    # F11 is consumed by devdraw, leaving the following key.
                    proc.stdin.write(packet(1, 32))
                    screen.type("\uffc8a")
                    expect(1, 33, struct.pack(">I", ord("a")))
                    resized(bounds)

                check_restore(screen, proc.stdin, expect, receive, focus, resized)
                screen.x.XMoveResizeWindow(screen.display, focus, 57, 63, 260, 190)
                screen.x.XSync(screen.display, 0)
                resized((57, 63, 317, 253))
                # Also remember ConfigureNotify when only the position changes.
                screen.x.XMoveWindow(screen.display, focus, 29, 31)
                screen.x.XSync(screen.display, 0)
                check_bounce(screen, proc.stdin, expect)
                toggle((0, 0, 1280, 800))
                # Changes while fullscreen must leave the saved rectangle intact.
                screen.x.XMoveResizeWindow(screen.display, focus, 9, 11, 503, 401)
                screen.x.XSync(screen.display, 0)
                resized((9, 11, 512, 412))
                toggle((29, 31, 289, 221))
                return check_cursors(screen, proc.stdin, expect)

            def modifier(symbol, down):
                code = screen.x.XKeysymToKeycode(screen.display, C.c_ulong(symbol))
                screen.xt.XTestFakeKeyEvent(screen.display, code, down, C.c_ulong(10))
                screen.x.XSync(screen.display, 0)

            # _xtoplan9kbd ignores F1 through F10 and F12. Linefeed
            # differs from Return, and Control masks the translated rune.
            screen.type("\uffbe\uffc7\uffc9a")
            for code in range(248, 248 + len(symbols)):
                for down in (True, False):
                    screen.xt.XTestFakeKeyEvent(screen.display, code, down, C.c_ulong(10))
            modifier(0xffe3, True)
            screen.type(" c\uff51\uffff")
            for down in (True, False):
                screen.xt.XTestFakeKeyEvent(screen.display, 250, down, C.c_ulong(10))
            modifier(0xffe3, False)
            screen.type("z")
            for i, rune in enumerate("a\r-é`'^~\"\x03\x11\x1f\x89z"):
                proc.stdin.write(packet(i, 32))
                expect(i, 33, struct.pack(">I", ord(rune)))

            # An Alt tap starts Compose. Test a mnemonic, supplementary
            # Unicode, invalid input replay and a second tap cancelling.
            alt = "\uffe9"  # XK_Alt_L
            keys = "↔🚀Xgq"
            proc.stdin.write(b"".join(packet(i, 32) for i in range(len(keys))))
            screen.type(f"{alt}ab{alt}XX1F680{alt}Xg{alt}X{alt}q")
            for i, key in enumerate(keys):
                expect(i, 33, struct.pack(">I", ord(key)))

            # FocusOut discards the incomplete mnemonic without replay.
            screen.type(alt + "a")
            focus, revert = C.c_ulong(), C.c_int()
            screen.x.XGetInputFocus(screen.display, C.byref(focus), C.byref(revert))
            screen.x.XSetInputFocus(screen.display, 1, 0, 0)  # PointerRoot
            screen.x.XSetInputFocus(screen.display, focus, revert, 0)
            screen.type("b")
            proc.stdin.write(packet(0, 32))
            expect(0, 33, struct.pack(">I", ord("b")))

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

            # Mouse reads from tag 2 onward remain queued. Generate one
            # gesture at a time and verify the server's logical button mask.
            def move(x):
                screen.x.XWarpPointer(screen.display, 0, focus, 0, 0, 0, 0, x, 50)
                screen.x.XSync(screen.display, 0)

            ctrl, alt, shift = 0xffe3, 0xffe9, 0xffe1
            move(40)
            modifier(ctrl, True)
            screen.button(1, True)
            move(50)
            modifier(ctrl, False)
            screen.button(1, False)
            modifier(alt, True)
            screen.button(1, True)
            screen.button(1, False)
            modifier(alt, False)
            screen.button(1, True)
            modifier(shift, True)
            modifier(ctrl, True)
            modifier(shift, False)
            modifier(ctrl, False)
            screen.button(1, False)
            modifier(shift, True)
            screen.button(3, True)
            screen.button(3, False)
            modifier(shift, False)
            for i, buttons in enumerate((0, 2, 2, 2, 0, 4, 0, 1, 32, 96, 3, 1, 0, 128, 0), start=2):
                tag, kind, body = receive()
                actual = struct.unpack_from(">I", body, 8)[0]
                if (tag, kind, actual) != (i, 3, buttons):
                    raise AssertionError((server, tag, kind, actual, i, buttons))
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
        cursors = exercise(server, plan9, fullscreen=True)
        if server == plan9 / "bin/devdraw":
            reference = cursors
        elif cursors != reference:
            raise AssertionError("cursor pixels differ from plan9port")
        exercise(server, plan9)
        print(server, "passed")
