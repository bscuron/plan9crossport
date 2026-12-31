"""Sweep nested Edit commands on a private Acme display."""
from pathlib import Path
import runpy
import subprocess as sp
import sys
import time

fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))
root = Path(sys.argv[1]).resolve()
bin_dir = root / "bin"
reference = "--reference" in sys.argv[2:]
font = str(root / "font/lucm/unicode.9.font") if reference else "/mnt/font/Fixed/15/font"
height = 17 if reference else 15

with fixture["private_display"](root) as (screen, env, cwd):
    env["PLAN9_DISPLAY"] = "x11"
    commands = ["Edit 1,3x/one/|tr a-z A-Z", "Edit 1,3g/two/ 2w export",
                "Edit 1,3x/ONE/r export"]
    (cwd / "file").write_text("one\ntwo\none\n" + "\n".join(commands) + "\n")
    export = cwd / "export"
    export.write_text("old\n")
    editor = sp.Popen([bin_dir / "acme", "-c1", "-W", "800x600", "-f",
                       font, "file"], env=env, cwd=cwd)

    def body():
        return sp.check_output([bin_dir / "9p", "read", "acme/1/body"],
                               cwd=cwd, env=env, timeout=4)

    def wait_for(condition, description):
        for _ in range(100):
            if condition():
                return
            time.sleep(.05)
        raise RuntimeError((description, body()))

    try:
        wait_for((Path(env["NAMESPACE"]) / "acme").is_socket, "startup")
        time.sleep(.4)
        for i, command in enumerate(commands):
            if i == 0:
                image = screen.snapshot("edit-0")
                top = next(y for y in range(580) if image.color(400, y) == "ffffea")
            y = top + height*(3+i) + 6
            screen.move(16, y)
            screen.button(2, True)
            screen.move(16+9*len(command), y)
            screen.button(2, False)
            if i == 0:
                wait_for(lambda: body().startswith(b"ONE\ntwo\nONE\n"), command)
            elif i == 1:
                wait_for(lambda: export.read_bytes() == b"two\n", command)
            else:
                wait_for(lambda: body().startswith(b"two\n\ntwo\ntwo\n\n"), command)
        print("Acme B2 nested filters, writes and reads passed")
    finally:
        editor.terminate()
        editor.wait(timeout=5)


def multi_file(command, first, second):
    with fixture["private_display"](root) as (screen, env, cwd):
        env["PLAN9_DISPLAY"] = "x11"
        (cwd / "file").write_text(f"one\n{command}\nUndo\nRedo\n")
        (cwd / "second").write_bytes(b"two\n")
        (cwd / "source").write_bytes(b"xx\n")
        editor = sp.Popen([bin_dir / "acme", "-c1", "-W", "800x600",
                           "-f", font, "file", "second"], env=env, cwd=cwd)

        def line(number):
            data = sp.check_output([bin_dir / "9p", "read", f"acme/{number}/body"],
                                   cwd=cwd, env=env, timeout=4)
            return data.split(b"\n", 1)[0]

        try:
            for _ in range(100):
                if (Path(env["NAMESPACE"]) / "acme").is_socket():
                    break
                time.sleep(.05)
            else:
                raise RuntimeError("No Acme service")
            time.sleep(.5)
            # Take the origin before the selection changes the body color.
            shot = screen.snapshot("two-files")
            top = next(y for y in range(580) if shot.color(400, y) == "ffffea")
            changed = first, second
            for i, expected in enumerate((changed, (b"one", b"two"), changed)):
                y = top + height * (i + 1 + command.count("\n")) + 6
                if not i:
                    screen.move(16, top + height + 6)
                    screen.button(2, True)
                    screen.move(400, y)
                    screen.button(2, False)
                else:
                    # A read may leave the body selected. Collapse it before
                    # executing Undo or Redo inside that selection.
                    screen.click(1, 43, top + 6)
                    screen.click(2, 32, y)
                for _ in range(80):
                    actual = line(1), line(2)
                    if actual == expected:
                        break
                    time.sleep(.05)
                else:
                    raise RuntimeError((command, i, actual))
            print("Two-file Edit, Undo and Redo passed", command)
        finally:
            editor.terminate()
            editor.wait(timeout=5)


multi_file("Edit X/file|second/ 1r source", b"xx", b"xx")
multi_file("Edit X/file|second/ 1|tr a-z A-Z", b"ONE", b"TWO")
multi_file("Edit X/file|second/ ,{\n1>cat\n1|tr a-z A-Z\n1>cat\n}", b"ONE", b"TWO")
multi_file("Edit X/file|second/ ,{\n1w saved\n1<tr a-z A-Z < saved\n}", b"ONE", b"TWO")
multi_file("Edit X/file|second/ ,{\n1>tr a-z A-Z > source\n1r source\n}", b"ONE", b"TWO")
multi_file("Edit X/file|second/ ,{\n1s/o/O/g\n1w saved\n}", b"One", b"twO")
multi_file("Edit X/file|second/ ,{\n1>cat > saved\n1s/o/O/g\n}", b"One", b"twO")
multi_file("Edit X/file|second/ ,{\n1r source\n1|tr a-z A-Z\n}", b"xx", b"xx")
