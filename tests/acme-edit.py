"""Sweep nested Edit commands on a private Acme display."""
from pathlib import Path
import runpy
import subprocess as sp
import sys
import time

fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))
root = Path(sys.argv[1]).resolve()
bin_dir = root / "bin"

with fixture["private_display"](root) as (screen, env, cwd):
    env["PLAN9_DISPLAY"] = "x11"
    commands = ["Edit 1,3x/one/|tr a-z A-Z", "Edit 1,3g/two/ 2w export",
                "Edit 1,3x/ONE/r export"]
    (cwd / "file").write_text("one\ntwo\none\n" + "\n".join(commands) + "\n")
    export = cwd / "export"
    export.write_text("old\n")
    editor = sp.Popen([bin_dir / "acme", "-c1", "-W", "800x600", "-f",
                       "/mnt/font/Fixed/15/font", "file"], env=env, cwd=cwd)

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
            image = screen.snapshot(f"edit-{i}")
            top = next(y for y in range(580) if image.color(400, y) == "ffffea")
            y = top + 15*(3+i) + 6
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
