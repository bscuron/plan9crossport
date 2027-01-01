"""Run the Zig client's interleaved input test against both X11 servers."""
import os
from pathlib import Path
import runpy
import select
import subprocess as sp
import tempfile

private_display = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))["private_display"]
plan9 = Path(os.environ["PLAN9"]).resolve()
ported = Path(os.environ.get("NINE", "zig-out/bin/9")).resolve().with_name("devdraw")
with tempfile.TemporaryDirectory() as tmp:
    client = Path(tmp) / "client"
    sp.run(["zig", "test", "src/drawclient_test.zig", "-lc", "--test-filter",
            "input multiplexing on isolated X11", "--test-no-exec",
            f"-femit-bin={client}"], check=True)
    for server in (plan9 / "bin/devdraw", ported):
        with private_display(plan9) as (screen, env, cwd):
            screen.move(900, 600)
            env.update(PLAN9_DISPLAY="x11", P9_TEST_INPUT_SERVER=str(server))
            with sp.Popen([client], stdout=sp.PIPE, cwd=cwd, env=env) as proc:
                try:
                    if not select.select([proc.stdout], [], [], 10)[0] or proc.stdout.readline() != b"ready\n":
                        raise RuntimeError(f"{server} did not finish initial resize")
                    screen.type("\uffe9XX1F680z")  # Alt, Unicode compose, trailing key
                    if proc.wait(timeout=10):
                        raise RuntimeError(f"{server} failed input test")
                finally:
                    if proc.poll() is None:
                        proc.kill()
