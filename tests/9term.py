"""Check 9term editing, selection and wheel scrolling on private Xvfb displays."""
import ctypes as C
import os
from pathlib import Path
import runpy
import select
import shutil
import subprocess as sp
import time

fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))
private_display = fixture["private_display"]
check = fixture["check"]


# Let the shell exit normally so the reference 9term can remove its
# text9term socket. Its listener can run under a different process ID.
record_listener = 'echo "$text9term" >listener; '
wait_for_done = "; while [ ! -f done ]; do /bin/sleep .1; done"


def wait_for_exit(proc, cwd):
    check(proc.wait(timeout=5) == 0, "9term exited unsuccessfully")
    address = (cwd / "listener").read_text().strip()
    check(address.startswith("unix!"), "No private 9term listener")
    listener = Path(address[5:])
    for _ in range(50):
        if not listener.is_socket():
            return
        time.sleep(.1)
    raise RuntimeError(f"9term left its listener behind at {listener}")


def finish(proc, cwd):
    (cwd / "done").touch()
    try:
        wait_for_exit(proc, cwd)
    finally:
        if proc.poll() is None:
            proc.terminate()
            proc.wait(timeout=5)


def defaults(prefix):
    with private_display(prefix) as (screen, env, cwd):
        proc = sp.Popen([prefix / "bin/9term", "-c", "/bin/sh", "-c",
                         record_listener + "stty size >size; echo hello" + wait_for_done],
                        cwd=cwd, env=env, stdin=sp.DEVNULL)
        try:
            size = cwd / "size"
            for _ in range(60):
                if size.exists() and size.read_bytes():
                    break
                time.sleep(.1)
            check(size.read_text().split() == ["40", "98"], "Unexpected initial PTY dimensions")
            listing = sp.check_output([prefix / "bin/xshove"], env=env, cwd=cwd, timeout=5)
            check(listing.split()[1] == b"0,0,900,600", "Unexpected default window dimensions")
            time.sleep(.3)
            im = screen.snapshot("default")
            check(im.color(250, 170) == "ffffff" and im.color(12, 10) == "999999",
                  "Unexpected default paper or scrollbar")
        finally:
            finish(proc, cwd)


def transcript(prefix):
    with private_display(prefix) as (screen, env, cwd):
        lines = b"% echo one\nuser$ echo two\n; echo one\n"
        lines += b"".join(b"line %03d\n" % i for i in range(72)) + b"%  \n"
        controls = b"HELLO\x1b[32mword\x1b[m\nabc\b!\nX\n\bY\n"
        (cwd / "lines").write_bytes(lines + controls + b"\x1b];work/-host\x07")
        script = ("quote1 >empty && cat lines && sleep 1 && wintext >seen && quote1 >last && "
                  "quote1 echo >commands && quote2 echo >result 2>command && "
                  "stty -opost && printf 'first\\r' && sleep .4 && "
                  "printf 'second\\r\\r\\nthird\\rX\\n' && sleep .4 && wintext >returns && touch ready")
        proc = sp.Popen([prefix / "bin/9term", "-cs", "-W", "740x440", "/bin/sh", "-c",
                         record_listener + script + wait_for_done],
                        cwd=cwd, env=env, stdin=sp.DEVNULL)
        try:
            for _ in range(80):
                if (cwd / "ready").exists():
                    break
                time.sleep(.1)
            check((cwd / "ready").exists(), "Transcript or history command failed")
            check((cwd / "empty").read_bytes() == b"", "Expected an empty initial history")
            check((cwd / "last").read_bytes() == b"\t \n", "Unexpected last prompt")
            check((cwd / "commands").read_bytes() == b"\techo two\n\techo one\n",
                  "History order or duplicate suppression changed")
            check((cwd / "result").read_bytes() == b"one\n", "quote2 did not repeat the last echo")
            check((cwd / "command").read_bytes() == b"\t echo one\n", "Unexpected quote2 diagnostic")
            expected = lines + b"HELLO\x1b[32mword\x1b[m\nab!\nXY\n"
            check((cwd / "seen").read_bytes() == expected, "wintext changed scrollback or control bytes")
            check((cwd / "returns").read_bytes() == expected + b"first\nsecond\nX\n",
                  "Carriage returns changed across or within PTY writes")
            listing = sp.check_output([prefix / "bin/xshove"], env=env, cwd=cwd, timeout=5)
            window = C.c_ulong(int(listing.split()[0], 16))
            check(listing.split()[2:4] == [b"9term", b"9term"], "WM_CLASS changed with the label")
            for get_title in (screen.x.XFetchName, screen.x.XGetIconName):
                title = C.c_char_p()
                check(get_title(screen.display, window, C.byref(title)), "Missing title")
                try:
                    check(title.value == b"work/-host", f"Unexpected 9term title {title.value!r}")
                finally:
                    screen.x.XFree(title)
            argv = C.POINTER(C.c_char_p)()
            argc = C.c_int()
            check(screen.x.XGetCommand(screen.display, window, C.byref(argv), C.byref(argc)),
                  "Missing WM_COMMAND")
            try:
                check(argv[:argc.value] == [b"9term"], "WM_COMMAND changed with the label")
            finally:
                screen.x.XFreeStringList(argv)
        finally:
            finish(proc, cwd)


def snarf(prefix):
    with private_display(prefix) as (screen, env, cwd):
        proc = sp.Popen([prefix / "bin/9term", "-cs", "-W", "740x440", "/bin/sh", "-c",
                         record_listener + "echo start" + wait_for_done],
                        cwd=cwd, env=env, stdin=sp.DEVNULL)
        owners = []

        def own(name, data):
            owner = sp.Popen(["xclip", "-selection", name, "-quiet", "-in"], cwd=cwd, env=env,
                             stdin=sp.PIPE, stderr=sp.DEVNULL)
            owners.append(owner)
            owner.stdin.write(data)
            owner.stdin.close()
            time.sleep(.2)
            return owner

        def menu(offset):
            screen.move(300, 130)
            screen.button(2, True)
            if offset:
                screen.move(300, 130 + offset)
            screen.button(2, False)
            time.sleep(.2)

        def snapshot():
            return sp.check_output([prefix / "bin/wintext"], env=env, cwd=cwd, timeout=5)

        try:
            for _ in range(60):
                if (cwd / "listener").exists() and (cwd / "listener").read_bytes():
                    break
                time.sleep(.1)
            env["text9term"] = (cwd / "listener").read_text().strip()
            own("clipboard", b"fallback")
            primary = own("primary", b"first\0suffix")
            menu(17)  # Paste
            check(snapshot() == b"start\nfirst", "Paste should read PRIMARY through its first NUL")
            primary.terminate()
            primary.wait(timeout=3)
            menu(0)  # Paste replaces the selection when PRIMARY is unowned.
            check(snapshot() == b"start\nfallback", "Paste did not fall back to CLIPBOARD")
            menu(17)  # Snarf
            for name in ("primary", "clipboard"):
                data = sp.check_output(["xclip", "-selection", name, "-out"], cwd=cwd, env=env, timeout=3)
                check(data == b"fallback", f"Snarf did not publish to {name}")
        finally:
            for owner in owners:
                if owner.poll() is None:
                    owner.terminate()
                owner.wait(timeout=3)
            finish(proc, cwd)


def plumbing(prefix):
    with private_display(prefix) as (screen, env, cwd):
        children = []

        def start(tool, *args):
            child = sp.Popen([prefix / "bin" / tool, *args], cwd=cwd, env=env,
                             stdin=sp.DEVNULL, stdout=sp.PIPE)
            children.append(child)
            return child

        def plumb(offset, expected):
            screen.move(300, 130)
            screen.button(2, True)
            if offset:
                screen.move(300, 130 + offset)
            screen.button(2, False)
            check(select.select([reader.stdout], [], [], 4)[0], "No message from 9term")
            message = reader.stdout.read1(512)
            check(message == expected.encode(), f"Unexpected plumb message {message!r}")

        try:
            (cwd / "rules").write_text("type is text\nplumb to messages\n")
            start("plumber", "-f", "-p", "rules")
            for _ in range(60):
                if (cwd / "ns/plumb").is_socket():
                    break
                time.sleep(.1)
            check((cwd / "ns/plumb").is_socket(), "Private plumber did not start")
            reader = start("9p", "read", "plumb/messages")
            term = start("9term", "-c", "-W", "740x440", "/bin/sh", "-c",
                         record_listener + "echo 'one éclair xyz'" + wait_for_done)
            time.sleep(1)
            # A point reports a rune offset in the expanded word. A selection
            # sends its literal text without a click attribute.
            screen.click(1, 80, 7)
            plumb(51, "rio\nmessages\n.\ntext\nclick=3\n7\néclair")
            screen.move(17, 7)
            screen.button(1, True)
            screen.move(44, 7)
            screen.button(1, False)
            plumb(0, "rio\nmessages\n.\ntext\n\n3\none")
            finish(term, cwd)
        finally:
            for child in reversed(children):
                if child.poll() is None:
                    child.terminate()
                child.wait(timeout=5)
                child.stdout.close()


def control(screen, letter):
    for symbol, down in ((0xffe3, 1), (ord(letter), 1), (ord(letter), 0), (0xffe3, 0)):
        key = screen.x.XKeysymToKeycode(screen.display, C.c_ulong(symbol))
        screen.xt.XTestFakeKeyEvent(screen.display, key, down, C.c_ulong(20))
    screen.x.XSync(screen.display, 0)


def raw_input(prefix, custom_interrupt=False):
    with private_display(prefix) as (screen, env, cwd):
        tty, count = ("raw echo intr '^X'", 3) if custom_interrupt else ("raw -echo", 7)
        script = f"stty {tty} && exec /bin/dd bs=1 count={count} of=typed 2>/dev/null"
        proc = sp.Popen([prefix / "bin/9term", "-W", "740x440", "/bin/sh", "-c",
                         record_listener + script],
                        cwd=cwd, env=env, stdin=sp.DEVNULL)
        typed = cwd / "typed"

        def expect(data):
            for _ in range(60):
                if typed.exists() and typed.read_bytes() == data:
                    return
                time.sleep(.05)
            raise RuntimeError(f"Expected {data!r} on raw PTY, got {typed.read_bytes()!r}")

        try:
            expect(b"")
            listing = sp.check_output([prefix / "bin/xshove"], env=env, cwd=cwd, timeout=5)
            window = C.c_ulong(int(listing.split()[0], 16))
            screen.x.XSetInputFocus(screen.display, window, 1, 0)
            screen.x.XSync(screen.display, 0)
            if custom_interrupt:
                # Raw tty settings suppress signals so the child can
                # verify the byte sent by DEL. Echo enables local editing.
                key = screen.x.XKeysymToKeycode(screen.display, C.c_ulong(0xffff))
                for down in (1, 0):
                    screen.xt.XTestFakeKeyEvent(screen.display, key, down, C.c_ulong(20))
                screen.x.XSync(screen.display, 0)
                expect(b"\x18")
                control(screen, "c")
                time.sleep(.2)
                check(typed.read_bytes() == b"\x18", "Ctrl-C must wait for Enter")
                screen.type("\n")
                wait_for_exit(proc, cwd)
                expect(b"\x18\x03\n")
                return
            # Individual characters reach the PTY immediately. Cursor keys
            # and Ctrl-A/E stay local even while the child has disabled echo.
            screen.type("a")
            expect(b"a")
            control(screen, "a")
            control(screen, "e")
            for symbol in (0xff51, 0xff53, 0xff52, 0xff54):
                key = screen.x.XKeysymToKeycode(screen.display, C.c_ulong(symbol))
                for down in (1, 0):
                    screen.xt.XTestFakeKeyEvent(screen.display, key, down, C.c_ulong(20))
            screen.x.XSync(screen.display, 0)
            screen.type("b\n")
            expect(b"ab\n")
            screen.escape()
            screen.type("cd\n")
            time.sleep(.2)
            check(typed.read_bytes() == b"ab\n", "Raw input escaped hold")
            screen.escape()
            expect(b"ab\ncd\n")
            screen.type("!")
            wait_for_exit(proc, cwd)
        finally:
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=5)


def held_input(prefix, raw_send=False):
    with private_display(prefix) as (screen, env, cwd):
        controls = b"\x02\x0c\x16\x1a\x18\x12\x14\x10"
        script = f"stty raw -echo; /bin/dd bs=1 count={len(controls)+5} of=typed 2>/dev/null; wintext >seen"
        if raw_send:
            script = "stty raw -echo; echo run; /bin/dd bs=1 count=12 of=typed 2>/dev/null; wintext >seen"
        proc = sp.Popen([prefix / "bin/9term", "-s" if raw_send else "-cs", "-W", "740x440", "/bin/sh", "-c",
                         record_listener + script + wait_for_done],
                        cwd=cwd, env=env, stdin=sp.DEVNULL)
        try:
            typed = cwd / "typed"
            for _ in range(60):
                if typed.exists():
                    break
                time.sleep(.1)
            listing = sp.check_output([prefix / "bin/xshove"], env=env, cwd=cwd, timeout=5)
            window = C.c_ulong(int(listing.split()[0], 16))
            screen.x.XSetInputFocus(screen.display, window, 1, 0)
            screen.x.XSync(screen.display, 0)

            def send_run(first):
                screen.move(17, 7)
                screen.button(1, True)
                screen.move(44, 7)
                screen.button(1, False)
                screen.move(300, 130)
                screen.button(2, True)
                if first:
                    screen.move(300, 215)  # Send, remembered on the next menu.
                screen.button(2, False)

            if raw_send:
                # wkeyctl samples the child's echo mode on each keystroke.
                # Before the first one, Send still echoes in the transcript.
                send_run(True)
            screen.escape()
            if raw_send:
                screen.type("ab\nc")
                send_run(False)
            else:
                # These Ctrl combinations have no 9term editing function.
                for key in "blvzxrtp":
                    control(screen, key)
                screen.type("ab")
                control(screen, "d")
                screen.type("c")
            time.sleep(.3)
            check(typed.read_bytes() == (b"run\n" if raw_send else b""), "Input bypassed hold")
            screen.escape()
            if not raw_send:
                time.sleep(.3)
                check(typed.read_bytes() == controls + b"ab\x04", "Release should send only through Ctrl-D")
                screen.type("\n")
            for _ in range(50):
                if (cwd / "seen").exists() and (cwd / "seen").read_bytes():
                    break
                time.sleep(.1)
            if raw_send:
                check(typed.read_bytes() == b"run\nab\ncrun\n", "Raw Send preceded editable input")
                check((cwd / "seen").read_bytes() == b"run\nrun\nab\nc", "Wrong Send echo before or after the first key")
            else:
                check(typed.read_bytes() == controls + b"ab\x04c\n", "Wrong input after Ctrl-D")
                check((cwd / "seen").read_bytes() == typed.read_bytes(), "Ctrl-D lost from wintext")
        finally:
            if not (cwd / "seen").exists() and proc.poll() is None:
                # Finish dd even on a failed check so the listener can close.
                screen.type("1234567890123\n")
                screen.escape()
                screen.type("1234567890123\n")
            finish(proc, cwd)


def cooked_input(prefix):
    with private_display(prefix) as (screen, env, cwd):
        lines = b"".join(b"line %03d\n" % i for i in range(80))
        (cwd / "lines").write_bytes(lines)
        script = ("cat lines; read x; cat lines; sleep 1; stty -echo; wintext >first; "
                  "read x; echo ok; sleep 1; wintext >second")
        proc = sp.Popen([prefix / "bin/9term", "-cs", "-W", "740x440", "/bin/sh", "-c",
                         record_listener + script + wait_for_done],
                        cwd=cwd, env=env, stdin=sp.DEVNULL)

        def expect(name, data):
            path = cwd / name
            for _ in range(80):
                if path.exists() and path.read_bytes() == data:
                    return
                time.sleep(.1)
            raise RuntimeError(f"Incorrect cooked input transcript in {name}")

        try:
            time.sleep(.8)
            listing = sp.check_output([prefix / "bin/xshove"], env=env, cwd=cwd, timeout=5)
            window = C.c_ulong(int(listing.split()[0], 16))
            screen.x.XSetInputFocus(screen.display, window, 1, 0)
            screen.x.XSync(screen.display, 0)
            screen.type("abcd\n")
            first = lines + b"abcd\n" + lines
            expect("first", first)
            # Home and End stop at the last typed line before jumping
            # to the corresponding edge of the transcript.
            for step, (symbol, top) in enumerate(((0xff50, 219), (0xff50, 1),
                                                  (0xff57, 219), (0xff57, 376))):
                key = screen.x.XKeysymToKeycode(screen.display, C.c_ulong(symbol))
                for down in (1, 0):
                    screen.xt.XTestFakeKeyEvent(screen.display, key, down, C.c_ulong(20))
                screen.x.XSync(screen.display, 0)
                time.sleep(.2)
                got = thumb_top(screen.snapshot(f"jump-{step}"))
                check(got == top, f"Expected scrollbar at {top}, got {got}")
            screen.type("testline\n")
            expect("second", first + b"testline\nok\n")
        finally:
            finish(proc, cwd)


def thumb_top(im):
    return next(y for y in range(1, 439) if im.color(5, y) == "ffffff")


def erase(prefix):
    with private_display(prefix) as (screen, env, cwd):
        script = ("stty -echo; while [ ! -f trigger ]; do sleep .1; done; "
                  "wintext >seen")
        proc = sp.Popen([prefix / "bin/9term", "-cs", "-W", "108x47", "/bin/sh", "-c",
                         record_listener + script + wait_for_done], cwd=cwd, env=env,
                        stdin=sp.DEVNULL)
        try:
            time.sleep(.8)
            listing = sp.check_output([prefix / "bin/xshove"], env=env, cwd=cwd, timeout=5)
            window = C.c_ulong(int(listing.split()[0], 16))
            screen.x.XSetInputFocus(screen.display, window, 1, 0)
            screen.x.XSync(screen.display, 0)

            def thumb(stage, expected):
                time.sleep(.2)
                top = thumb_top(screen.snapshot("erase-" + stage))
                check(top == expected, f"Unexpected scrollbar after {stage}, got {top}")

            screen.type("abcdefghij" * 3 + "abcdefg")
            thumb("wrapped", 38)
            control(screen, "h")
            thumb("backspace", 38)
            control(screen, "u")
            thumb("line", 38)
            screen.escape()
            thumb("hold", 38)
            (cwd / "trigger").touch()
            for _ in range(50):
                if (cwd / "seen").exists() and (cwd / "seen").read_bytes():
                    break
                time.sleep(.1)
            check((cwd / "seen").read_bytes() == b"abcdefghij" * 3 + b"a", "Ctrl-U crossed the frame origin")
            control(screen, "e")
            thumb("motion", 44)
            screen.type("xy")
            thumb("typed", 43)
            control(screen, "w")
            thumb("word", 43)
            screen.type("z")
            thumb("again", 44)
        finally:
            (cwd / "trigger").touch()
            finish(proc, cwd)


def scrollbar(screen):
    def thumb(label):
        return thumb_top(screen.snapshot(label))

    screen.move(3, 150)
    screen.button(2, True)
    try:
        check(screen.pointer_state()[:2] == (7, 150), "Scrollbar did not center the pointer")
        check(thumb("absolute") == 149, "Incorrect absolute scrollbar position")
        screen.move(150, 320)
        check(thumb("outside") == 149, "Scrolling continued outside the track")
        screen.move(8, 230)
        check(thumb("resume") == 231, "Scrollbar did not resume on reentry")
        screen.move(7, 436)
        check(thumb("bottom") == 437, "Last page could not scroll beyond a full frame")
        screen.move(7, 230)
    finally:
        screen.button(2, False)

    for button in (1, 3):
        screen.move(3, 92)
        screen.button(button, True)
        try:
            start = thumb("press")
            time.sleep(.45)
            end = thumb("hold")
            check(end < start if button == 1 else end > start, "Scrollbar did not repeat")
        finally:
            screen.button(button, False)
        stop = thumb("stop")
        time.sleep(.2)
        check(thumb("after-release") == stop, "Scrollbar kept repeating after release")


def drag_scroll(screen):
    screen.click(2, 7, 180)
    screen.move(24, 178)
    screen.button(1, True)
    try:
        # Both endpoints are in the right half of a glyph.
        screen.move(50, 178)
        im = screen.snapshot("glyphs")
        check([x for x in range(17, 70) if im.color(x, 166) == "cccccc"] == list(range(17, 44)),
              "Selection endpoints should use the glyph under the pointer")
        screen.move(100, 466)
        time.sleep(.5)
        # Return inside while the snapshot is encoded. Otherwise the
        # frame may scroll down several more rows before we reverse.
        screen.move(100, 420)
        time.sleep(.2)
        below = thumb_top(screen.snapshot("below"))
        check(below > thumb_top(im), "Dragging below the frame did not scroll down")
        screen.move(100, 0)
        time.sleep(.7)
        check(thumb_top(screen.snapshot("above")) < below, "Dragging above the frame did not scroll up")
    finally:
        screen.button(1, False)
    time.sleep(.2)
    stop = thumb_top(screen.snapshot("drag-stop"))
    time.sleep(.3)
    check(thumb_top(screen.snapshot("drag-release")) == stop, "Scrolling continued after selection")
    screen.click(2, 7, 436)
    screen.click(1, 90, 400)


def menu(screen):
    # Remember Snarf, then reopen at the bottom right. The item under
    # the pointer should remain Snarf as the whole menu moves inward.
    for label, x, y, left, top, cursor in (
            ("first", 340, 190, 300, 179, (340, 191)),
            ("again", 340, 190, 300, 145, (340, 191)),
            ("edge", 730, 432, 660, 296, (700, 342))):
        screen.move(x, y)
        screen.button(2, True)
        try:
            im = screen.snapshot("menu-" + label)
            check(screen.pointer_state()[:2] == cursor, "Incorrect menu pointer " + label)
            check(im.color(left, top) == im.color(left+79, top+143) == "88cc88",
                  "Incorrect menu outline " + label)
            check(im.color(left+2, cursor[1]-10) == im.color(left+77, cursor[1]+10) == "448844",
                  "Incorrect menu highlight " + label)
            check(im.color(left+2, cursor[1]+11) == "eaffea", "Incorrect menu fill " + label)
            if label == "first":
                # menuhit keeps tracking through wheel and extra buttons.
                # Releasing B2 first must still remember Snarf.
                screen.button(5, True)
                screen.button(5, False)
                screen.button(3, True)
                screen.move(x, y+34)
                im = screen.snapshot("menu-chord")
                check(im.color(left+2, y+34) == "448844",
                      "Menu stopped tracking while middle was still down")
        finally:
            screen.button(2, False)
            if label == "first":
                screen.button(3, False)


def chords(screen, cwd):
    # wselect compares a second click with the caret after Right.
    right = screen.x.XKeysymToKeycode(screen.display, C.c_ulong(0xff53))
    for offset in (0, 9):
        screen.move(80, 7)
        for down in (1, 0):
            screen.xt.XTestFakeButtonEvent(screen.display, 1, down, C.c_ulong(35))
        for down in (1, 0):
            screen.xt.XTestFakeKeyEvent(screen.display, right, down, C.c_ulong(50))
        screen.xt.XTestFakeMotionEvent(screen.display, 0, 80 + offset, 7, C.c_ulong(40))
        for down in (1, 0):
            screen.xt.XTestFakeButtonEvent(screen.display, 1, down, C.c_ulong(40))
        screen.x.XSync(screen.display, 0)
        time.sleep(.3)
        im = screen.snapshot(f"caret-{offset}")
        selected = [x for x in range(17, 220) if im.color(x, 1) == "cccccc"]
        check(selected == (list(range(53, 143)) if offset else []), "Double click ignored caret motion")
        time.sleep(.3)
    # The first motion starts frselect at the press point. If released
    # immediately, only a click on the word's first rune retries expansion.
    for x, delay, expected in ((80, 40, []), (53, 40, list(range(53, 143))), (53, 650, [])):
        screen.move(x, 7)
        for down in (1, 0, 1):
            screen.xt.XTestFakeButtonEvent(screen.display, 1, down, C.c_ulong(40))
        screen.xt.XTestFakeMotionEvent(screen.display, 0, 125, 7, C.c_ulong(40))
        screen.xt.XTestFakeButtonEvent(screen.display, 1, 0, C.c_ulong(delay))
        screen.x.XSync(screen.display, 0)
        time.sleep(.2)
        im = screen.snapshot(f"drag-start-{x}-{delay}")
        check([i for i in range(17, 220) if im.color(i, 1) == "cccccc"] == expected,
              "Double-click drag began at the threshold motion")
        time.sleep(.4)
    # Drag after double-clicking the middle of "watermelon".
    screen.move(80, 7)
    for down in (1, 0, 1):
        screen.xt.XTestFakeButtonEvent(screen.display, 1, down, C.c_ulong(40))
    screen.x.XSync(screen.display, 0)
    screen.move(125, 7)
    screen.move(152, 7)
    screen.button(1, False)
    im = screen.snapshot("drag")
    check([x for x in range(17, 220) if im.color(x, 1) == "cccccc"] == list(range(80, 152)),
          "Drag did not start inside the word")
    # Cut "one" out of the transcript, then paste it twice in the input.
    # wselect keeps the chord even when the drag reaches the scrollbar.
    screen.move(44, 7)
    screen.button(1, True)
    screen.move(7, 7)
    # A wheel tick locks the range but still permits cut and paste.
    screen.button(5, True)
    screen.button(5, False)
    screen.move(125, 7)
    im = screen.snapshot("wheel-held")
    check([x for x in range(17, 220) if im.color(x, 1) == "cccccc"] == list(range(17, 44)),
          "Wheel during selection did not freeze the range")
    screen.move(7, 7)
    screen.button(2, True)
    screen.button(2, False)
    screen.button(1, False)
    screen.move(17, 22)
    screen.button(1, True)
    for i in range(2):
        screen.move(7 if i == 0 else 17, 22)
        screen.button(3, True)
        screen.button(3, False)
        im = screen.snapshot(f"paste-{i}")
        check([x for x in range(17, 100) if im.color(x, 16) == "cccccc"] == list(range(17, 44)),
              "Repeated paste should leave a single selected copy")
    # While B1 stays down, B2 wins over B3 in either order. Releasing
    # B2 exposes the still-held paste button without another press.
    for first, second in ((2, 3), (3, 2)):
        screen.button(first, True)
        screen.button(second, True)
        im = screen.snapshot(f"chord-cut-{first}")
        check(all(im.color(x, 16) != "cccccc" for x in range(17, 100)),
              "Middle button did not take priority over paste")
        screen.button(2, False)
        im = screen.snapshot(f"chord-paste-{first}")
        check([x for x in range(17, 100) if im.color(x, 16) == "cccccc"] == list(range(17, 44)),
              "Releasing middle with right held did not paste")
        screen.button(3, False)
    screen.button(1, False)
    # Neither Right at the end nor Ctrl-A at the input boundary can
    # move the caret. The pasted text should still be selected.
    for down in (1, 0):
        screen.xt.XTestFakeKeyEvent(screen.display, right, down, C.c_ulong(20))
    control(screen, "a")
    screen.type("z")
    control(screen, "e")
    # Select the suffix in "z onebogus". Ctrl-F completes the remaining
    # prefix and puts the suffix in the snarf buffer for the next paste.
    (cwd / "onefile").touch()
    screen.type(" onebogus")
    screen.move(62, 22)
    screen.button(1, True)
    screen.move(107, 22)
    screen.button(1, False)
    control(screen, "f")
    screen.type("z\n")
    for _ in range(50):
        if (cwd / "typed").exists() and (cwd / "typed").read_bytes() == b"z onefile z\n":
            return
        time.sleep(.05)
    raise RuntimeError("Typing or completing did not replace the selection")


def edit(screen, cwd):
    # Double click just after the opening guillemet, then nudge the mouse
    # before releasing. The outer delimiters must not be highlighted.
    screen.move(44, 7)
    for down in (1, 0, 1):
        screen.xt.XTestFakeButtonEvent(screen.display, 1, down, C.c_ulong(40))
    screen.x.XSync(screen.display, 0)
    screen.move(45, 8)
    screen.button(1, False)
    selection = screen.snapshot("selection")
    selected = [x for x in range(17, 190) if selection.color(x, 1) == "cccccc"]
    check(selected == list(range(44, 107)), f"Unexpected selection {selected}")
    # Replacing selected output stays in the transcript. The caret now
    # follows "p «xx", and the shell must never receive those x characters.
    screen.type("xx")
    changed = screen.snapshot("transcript")
    check(changed.color(62, 1) == "000000", "Caret left the edited transcript")
    screen.click(1, 18, 22)
    screen.type("ab")
    control(screen, "a")
    screen.type("x")
    control(screen, "e")
    screen.type("z\n")
    screen.escape()
    screen.type("foo\nbar")
    control(screen, "a")
    control(screen, "u")
    control(screen, "e")
    screen.type("!\n")
    check(not (cwd / "typed").exists(), "Input escaped hold mode")
    screen.escape()
    for _ in range(50):
        if (cwd / "typed").exists() and (cwd / "typed").read_bytes() == b"xabz\nfoobar!\n":
            return
        time.sleep(.05)
    raise RuntimeError("Incorrect cooked input after Ctrl-A, Ctrl-E and Ctrl-U")


def exercise(prefix, setting, expected):
    with private_display(prefix) as (screen, env, cwd):
        if setting:
            env["mousescrollsize"] = setting
        suffix = "x" * 50 if setting == "4" else ""
        (cwd / "lines").write_text("".join(f"line {i:04d}{suffix}\n" for i in range(150)))
        script = ""
        if not setting:
            script = ('echo "p «a «b» c» xx"; read a; read b; '
                      'printf "%s\\n" "$a" "$b" >typed; ')
        elif setting == "50%":
            script = 'echo "one watermelon xyz"; read a; printf "%s\\n" "$a" >typed; '
        script += "/bin/cat lines; read done"
        proc = sp.Popen([prefix / "bin/9term", "-cs" if setting == "4" else "-cws", "-W", "740x440", "/bin/sh", "-c", record_listener + script],
                        cwd=cwd, env=env, stdin=sp.DEVNULL)
        try:
            for _ in range(60):
                listing = sp.check_output([prefix / "bin/xshove"], env=env, cwd=cwd, timeout=5)
                if listing:
                    break
                time.sleep(.1)
            check(listing, "9term failed to open")
            window = C.c_ulong(int(listing.split()[0], 16))
            screen.x.XSetInputFocus(screen.display, window, 1, 0)
            screen.x.XSync(screen.display, 0)
            time.sleep(.5)
            if not setting:
                edit(screen, cwd)
                time.sleep(.4)
            elif setting == "50%":
                chords(screen, cwd)
                time.sleep(.4)
            # The 15-pixel default font fits 29 rows. Track two numbered rows
            # through a wheel step, then verify the opposite step undoes it.
            screen.move(160, 170)
            before = screen.snapshot("before")
            screen.click(4, 160, 170)
            after = screen.snapshot("after")
            screen.click(5, 160, 170)
            back = screen.snapshot("back")

            def sample(image, row, height=30):
                return b"".join(image.row(17, 1 + row * 15 + dy, 100) for dy in range(height))

            start = sample(before, 0)
            check(start != sample(after, 0), "Wheel failed to scroll")
            check(start == sample(after, expected), f"Expected {expected} rows with {setting or 'default'}")
            check(start == sample(back, 0), "Wheel failed to return to starting row")
            if not setting:
                menu(screen)
            if setting == "4":
                scrollbar(screen)
                drag_scroll(screen)
                # Narrow to 41 columns. Rewrapping the earlier lines must
                # leave the same numbered line at the top of the window.
                screen.click(2, 7, 180)
                wide = screen.snapshot("wide")
                screen.x.XResizeWindow(screen.display, window, 390, 440)
                screen.x.XSync(screen.display, 0)
                time.sleep(.3)
                narrow = screen.snapshot("narrow")
                check(thumb_top(wide) == thumb_top(narrow), "Scrollbar jumped while rewrapping")
                check(sample(wide, 0, 15) == sample(narrow, 0, 15), "First visible line changed after resize")
            screen.type("done\n")
            wait_for_exit(proc, cwd)
            print(f"{prefix} wheel {setting or 'default'} passed")
        finally:
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=5)


if __name__ == "__main__":
    prefixes = [Path(os.environ.get("NINE", "zig-out/bin/9")).resolve().parent.parent]
    if os.environ.get("PLAN9"):
        prefixes.append(Path(os.environ["PLAN9"]).resolve())
    for root in prefixes:
        defaults(root)
        transcript(root)
        held_input(root)
        held_input(root, raw_send=True)
        cooked_input(root)
        erase(root)
        plumbing(root)
        if shutil.which("xclip"):
            snarf(root)
        raw_input(root)
        raw_input(root, custom_interrupt=True)
        for size, step in ((None, 1), ("4", 4), ("50%", 14)):
            exercise(root, size, step)
