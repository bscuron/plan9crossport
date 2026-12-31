"""Observe Acme wrsel before the filter exits, then undo its failed output."""
from pathlib import Path
import runpy
import subprocess as sp
import sys
import time

fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))
root = Path(sys.argv[1]).resolve()
b = root / "bin"
with fixture["private_display"](root) as (screen, env, cwd):
    env.update(PLAN9_DISPLAY="x11", acmeshell="/bin/sh")
    env.pop("PLAN9PORT_EXTENSIONS", None)
    (cwd / "file").write_bytes(b"initial\n|./filter\nUndo\n")
    helper = cwd / "filter"
    helper.write_text("""#!/bin/sh
printf first
i=0
while [ ! -f resume ]; do
    i=$((i+1))
    [ "$i" -lt 150 ] || exit 5
    sleep .1
done
printf second
exit 4
""")
    helper.chmod(0o700)
    p = sp.Popen([b / "acme", "-c1", "-W", "800x600", "file"], cwd=cwd, env=env)

    def expect(prefix):
        for _ in range(80):
            body = sp.check_output([b / "9p", "read", "acme/1/body"], cwd=cwd, env=env, timeout=4)
            if body.startswith(prefix):
                return
            time.sleep(.05)
        raise RuntimeError((prefix, body))

    try:
        for _ in range(100):
            if (Path(env["NAMESPACE"]) / "acme").is_socket():
                break
            time.sleep(.05)
        time.sleep(.4)
        screen.move(16, 56)
        screen.button(1, True)
        screen.move(100, 56)
        screen.button(1, False)
        screen.move(16, 71)
        screen.button(2, True)
        screen.move(140, 71)
        screen.button(2, False)
        expect(b"first\n")
        (cwd / "resume").touch()
        expect(b"firstsecond\n")
        time.sleep(.3)
        screen.click(2, 30, 86)
        expect(b"initial\n")
        print("Acme streamed the failed filter and undid it in one step")
    finally:
        (cwd / "resume").touch()
        p.terminate()
        p.wait(timeout=5)
