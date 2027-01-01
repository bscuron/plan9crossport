"""Compare devdraw's X11 properties before and after a Tlabel request."""
import os
from pathlib import Path
import runpy
import select
import subprocess as sp

wire = runpy.run_path(str(Path(__file__).with_name("devdraw-queue.py")))
packet, string = wire["packet"], wire["string"]


def exercise(server, env, cwd):
    proc = sp.Popen([server], stdin=sp.PIPE, stdout=sp.PIPE, cwd=cwd, env=env)

    def check(kind, title):
        body = string(title.encode())
        if kind == 14:
            body = string(b"210x150") + body
        proc.stdin.write(packet(1, kind, body))
        proc.stdin.flush()
        if not select.select([proc.stdout], [], [], 5)[0]:
            raise TimeoutError(server)
        if proc.stdout.read(6) != packet(1, kind + 1):
            raise AssertionError((server, kind))
        props = sp.check_output(["xprop", "-name", title,
                                 "-f", "WM_HINTS", "32c", r" = $0+\n",
                                 "-f", "WM_PROTOCOLS", "32a", r" = $0+\n",
                                 "WM_HINTS", "WM_PROTOCOLS", "WM_NAME", "WM_ICON_NAME",
                                 "WM_CLASS", "WM_COMMAND"], env=env, cwd=cwd, timeout=5, text=True)
        expected = [
            "WM_HINTS(WM_HINTS) = 3, 1, 1, 0, 0, 0, 0, 0, 0",
            "WM_PROTOCOLS(ATOM) = WM_TAKE_FOCUS, _9WM_LOSE_FOCUS",
            f'WM_NAME(STRING) = "{title}"',
            f'WM_ICON_NAME(STRING) = "{title}"',
            'WM_CLASS(STRING) = "hintprobe", "hintprobe"',
            'WM_COMMAND(STRING) = { "hintprobe" }',
        ]
        if props.splitlines() != expected:
            raise AssertionError((server, title, props))

    try:
        check(14, "hintprobe")
        check(12, "renamed")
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
        with wire["private_display"](plan9) as (screen, env, cwd):
            env["PLAN9_DISPLAY"] = "x11"
            exercise(server, env, cwd)
            print(server, "passed")
