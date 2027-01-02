"""Check the Acme index against the complete tag on a private display."""
from pathlib import Path
import runpy
import subprocess as sp
import sys
import time

fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))
root = Path(sys.argv[1]).resolve()
bin_dir = root / "bin"
font = str(root / "font/lucm/unicode.9.font") if "--reference" in sys.argv else "/mnt/font/Fixed/15/font"

with fixture["private_display"](root) as (_, env, cwd):
    env["PLAN9_DISPLAY"] = "x11"
    (cwd / "file").write_text("hello\n")
    editor = sp.Popen([bin_dir / "acme", "-c1", "-W", "800x600", "-f", font, "file"], env=env, cwd=cwd)

    def access(path, data=None):
        return sp.check_output([bin_dir / "9p", "read" if data is None else "write", "acme/" + path],
                               input=data, cwd=cwd, env=env, timeout=5)

    try:
        for _ in range(100):
            if (Path(env["NAMESPACE"]) / "acme").is_socket():
                break
            time.sleep(.05)
        else:
            raise RuntimeError("No Acme service")
        for window, text in [("1", "λ" * 8208 + "\nmore"), ("new", "abc\nsecond")]:
            if window == "new":
                window = access("new/ctl").split()[0].decode()
            access(window + "/tag", text.encode())
            tag = access(window + "/tag").decode()
            assert tag.endswith(text)
            line, = [line for line in access("index").decode().splitlines() if line[:11].strip() == window]
            assert int(line[12:23]) == len(tag)
            assert line[60:] == tag.split("\n")[0][:8198], (len(tag), len(line[60:]))
        print("Acme index keeps the full rune count and limits the displayed tag to 8198 runes")
    finally:
        editor.terminate()
        editor.wait(timeout=5)
