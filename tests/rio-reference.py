"""Record original plan9port rio on a private Xvfb using the Windows test gestures."""
import argparse
from contextlib import contextmanager
import ctypes as C
import json
import os
from pathlib import Path
import runpy
import secrets
import subprocess as sp
import tempfile
import time

visual = runpy.run_path(str(Path(__file__).with_name("rio-visual.py")))
Screen = visual["Screen"]
check = visual["check"]
check_outline = visual["check_outline"]
check_frame = visual["check_frame"]


def exercise(screen, env, cwd, manager, clients):
    original = Path(env["PLAN9"]) / "bin/rio"
    rio = manager.resolve() if manager else original
    # Original rio grabs the server while tracking the red sweep outline.
    # Keep this private display's XTest client responsive during the grab.
    screen.xt.XTestGrabControl(screen.display, 1)
    screen.x.XSync(screen.display, 0)
    measurements = {}

    def capture(name, *frames):
        time.sleep(.1)
        shot = screen.snapshot(name)
        geometry = sp.check_output([original.with_name("xshove")], env=env, cwd=cwd, timeout=5, text=True)
        measurements[name] = geometry.splitlines()
        print(geometry, end="", flush=True)
        (screen.output / "geometry.json").write_text(json.dumps(measurements, indent=2) + "\n")
        if frames:
            rows = [row.split() for row in measurements[name]]
            actual = sorted(tuple(map(int, row[1].split(","))) for row in rows)
            expected = sorted((x + 4, y + 4, x + w - 4, y + h - 4) for x, y, w, h in frames)
            check(actual == expected and len({row[0] for row in rows}) == len(frames),
                  f"{name}: expected {expected}, got {actual}")
            for i, frame in enumerate(frames):
                check_frame(shot, *frame, i == len(frames) - 1)
        return shot

    options = ["-grey"] if os.environ.get("RIO_TEST_GREY") == "1" else []
    launch = env.copy()
    if clients:
        # Exercise rio's built-in New command. A PTY makes rc interactive.
        launch.update(PLAN9=str(rio.parent.parent), SHELL=str(rio.with_name("rc")), prompt="% ")
    else:
        options.extend(["-term", "9term -w rc -i"])
    proc = sp.Popen([rio, *options, "-virtuals", "2"], cwd=cwd, env=launch, stdin=sp.DEVNULL)
    try:
        time.sleep(1)
        check(proc.poll() is None, "X11 rio failed to start")
        screen.move(630, 110)
        screen.pointer("desktop")
        background = capture("01-desktop")
        first = (40, 90, 570, 410)
        second = (655, 215, 570, 410)
        for i, (x, y, label) in enumerate(((40, 90, "first"), (655, 215, "second"))):
            # Upstream 9term consumes button three over its text, so
            # always request New on the desktop. The sweeps are identical.
            screen.move(620, 110)
            screen.button(3, True)
            if not i:
                screen.snapshot("02-menu")
            screen.button(3, False)
            # The original launches 9term before asking for its rectangle.
            time.sleep(.6)
            check_outline(screen.drag(3, x, y, 570, 410, "02-sweep-" + label), x, y, 570, 410)
            time.sleep(.8)
            screen.move(x + 200, y + 180)
            screen.pointer(label)
            screen.click(1, x + 200, y + 180)
            screen.type(f"x=(rio {label}); echo $x>{label}.txt; echo $x\n")
            output = cwd / (label + ".txt")
            for _ in range(30):
                expanded = output.is_file() and output.read_bytes() == f"rio {label}\n".encode()
                if expanded:
                    break
                time.sleep(.1)
            if i:
                capture("04-pair", first, second)
            else:
                visual["desktops"](screen, capture("03-first", first), background)
                screen.escape()
                screen.move(x + 210, y + 180)
                screen.pointer("held")
                screen.escape()
                screen.move(x + 200, y + 180)
                screen.pointer("released")
                visual["border_cursors"](screen, *first)
            check(expanded, "rc list expansion failed in " + label + " terminal")
        screen.move(245, 280)
        screen.pointer("inactive")
        screen.move(632, 340)
        screen.button(3, True)
        screen.snapshot("04-menu-over-terminals")
        screen.move(640, 510)
        screen.button(3, False)
        first = (60, 200, 570, 410)
        check_outline(screen.drag(3, 330, 92, 20, 110, "05-moving"), *first)
        capture("05-moved", second, first)
        # The pointer starts two pixels inside the edge. Upstream rio
        # sets the right edge to the final pointer coordinate, 1158.
        second = (655, 215, 503, 410)
        check_outline(screen.drag(1, 1223, 434, -65, 0, "06-resizing"), *second)
        capture("06-resized", first, second)
        screen.drag(3, 950, 100, 0, 32)
        first = (40, 160, 570, 410)
        check_outline(screen.drag(3, 310, 370, -20, -40, "06-menu-moving"), *first)
        capture("06-menu-moved", second, first)
        first = (40, 160, 570, 328)
        check_outline(screen.drag(2, 370, 568, 0, -80, "06-middle-resizing"), *first)
        capture("06-middle-resized", second, first)
        screen.drag(3, 950, 100, 0, -16)
        screen.pointer("target")
        visual["reshape_checks"](screen)
        screen.click(3, 320, 310)
        first = (115, 145, 430, 515)
        check_outline(screen.drag(3, *first, "07-reshaping"), *first)
        shaped = capture("07-reshaped", second, first)
        screen.terminal_button_three(shaped)
        screen.drag(3, 950, 100, 0, -16)
        time.sleep(.6)
        third = (170, 235, 315, 270)
        check_outline(screen.drag(3, *third, "08-nested-sweep"), *third)
        time.sleep(.8)
        capture("08-nested", second, first, third)
        # Upstream uses the icon label for its hidden entry. Give the
        # new window the same title as Windows instead of a temporary
        # working directory and the local hostname.
        old = {line.split()[0] for line in measurements["07-reshaped"]}
        new = {line.split()[0] for line in measurements["08-nested"]}
        check(old < new, "Expected a third terminal")
        window = C.c_ulong(int((new - old).pop(), 16))
        check(screen.x.XSetIconName(screen.display, window, b"9term"), "Failed to set the test label")
        screen.x.XSync(screen.display, 0)
        screen.drag(3, 940, 110, 0, 64)
        screen.click(3, 315, 351)
        time.sleep(.4)
        hidden = capture("09-hidden", second, first)
        for y in range(235, 505):
            check(hidden.row(170, y, 315) == shaped.row(170, y, 315), "Stale terminal after Hide")
        screen.move(950, 132)
        screen.button(3, True)
        screen.snapshot("09-restore-menu")
        screen.move(950, 148)
        screen.button(3, False)
        time.sleep(.4)
        capture("09-visible", second, first, third)
        sp.run([rio, "exit"], env=env, cwd=cwd, timeout=5, check=True)
        check(proc.wait(timeout=5) == 0, "X11 rio exit failed")
        capture("reference-restored")
        if clients:
            # The manager must leave all three terminals usable. Quit their
            # shells normally before shutting down our private display.
            remaining = measurements["reference-restored"]
            check(len(remaining) == 3, "rio exit lost a terminal")
            for line in remaining:
                window = C.c_ulong(int(line.split()[0], 16))
                screen.x.XSetInputFocus(screen.display, window, 1, 0)
                screen.x.XSync(screen.display, 0)
                screen.type("exit\n")
            for _ in range(50):
                if not sp.check_output([original.with_name("xshove")], env=env, cwd=cwd, timeout=5):
                    break
                time.sleep(.1)
            else:
                raise RuntimeError("A terminal did not exit after rio released it")
    finally:
        if proc.poll() is None:
            proc.terminate()
            proc.wait(timeout=5)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--plan9", type=Path, default=os.environ.get("PLAN9"))
    parser.add_argument("--clients", action="store_true", help="use the manager’s installed 9term and rc")
    parser.add_argument("--manager", type=Path, help="test another X11 rio with the same reference clients")
    args = parser.parse_args()
    if args.clients and (not args.manager or not all(args.manager.with_name(name).is_file() for name in ("rc", "9term"))):
        parser.error("--clients requires --manager and its companion rc and 9term")
    if not args.plan9 or not all((args.plan9 / "bin" / name).is_file() for name in
                                 ("rio", "9term", "devdraw", "rc", "xshove")):
        parser.error("Set PLAN9 or --plan9 to the original plan9port installation")
    args.output.mkdir(exist_ok=True, parents=True)
    with private_display(args.plan9, args.output) as (screen, env, cwd):
        exercise(screen, env, cwd, args.manager, args.clients)


@contextmanager
def private_display(plan9, output=None, second=False, size="1280x800"):
    """Provide a private screen, minimal environment and temporary home."""
    with tempfile.TemporaryDirectory(prefix="rio-ref-") as root:
        cwd = Path(root)
        auth = cwd / "auth"
        auth.touch(mode=0o600)
        (cwd / "ns").mkdir(mode=0o700)
        # Multiple worktrees may run their GUI checks concurrently.
        # Skip existing displays and still verify the server PID below.
        for _ in range(50):
            number = 9000 + secrets.randbelow(2500)
            if not Path(f"/tmp/.X{number}-lock").exists() and not Path(f"/tmp/.X11-unix/X{number}").exists():
                break
        else:
            raise RuntimeError("No free Xvfb display")
        env = dict(DISPLAY=f":{number}", XAUTHORITY=str(auth),
                   PLAN9=str(plan9.resolve()), NAMESPACE=str(cwd / "ns"),
                   PATH=str(plan9.resolve() / "bin") + os.pathsep + os.environ["PATH"],
                   HOME=root, home=root, SHELL="/bin/sh", USER="rio", user="rio")
        sp.run(["xauth", "add", env["DISPLAY"], ".", secrets.token_hex(16)], env=env, check=True)
        server = sp.Popen(["Xvfb", env["DISPLAY"], "-screen", "0", size + "x24",
                           *(["-screen", "1", "800x600x24"] if second else []),
                           "-nolisten", "tcp", "-auth", auth], env=env)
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
                raise RuntimeError("Private display not ready")
            # Xlib also reads XAUTHORITY in the Python process itself.
            previous = os.environ.get("XAUTHORITY")
            os.environ["XAUTHORITY"] = str(auth)
            try:
                screen = Screen(env, output or cwd)
                try:
                    yield screen, env, cwd
                finally:
                    screen.x.XCloseDisplay(screen.display)
            finally:
                if previous is None:
                    del os.environ["XAUTHORITY"]
                else:
                    os.environ["XAUTHORITY"] = previous
        finally:
            server.terminate()
            server.wait(timeout=10)


if __name__ == "__main__":
    main()
