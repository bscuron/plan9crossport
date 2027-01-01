"""Exercise the three Venti inspection commands against a private C build."""
import os
from pathlib import Path
import shutil
import subprocess as sp
import tempfile

plan9 = Path(os.environ["PLAN9"]).resolve()
src = plan9 / "src/cmd/venti/srv"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).resolve()
env = dict(os.environ, PATH=str(plan9 / "bin") + os.pathsep + os.environ["PATH"])

with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    for path in [src / "mkfile", *src.glob("*.[ch]")]:
        shutil.copy(path, root)
    # The original printindex.c only registers %H. Register %V too so
    # the varargs after the score are consumed with their proper types.
    source = root / "printindex.c"
    source.write_text(source.read_text().replace("fmtinstall('H', encodefmt);", "ventifmtinstall();"))
    sp.run(["mk", "libvs.a"], cwd=root, env=env, check=True)
    for cmd in ("printmap", "printindex", "printarenas"):
        sp.run(["9c", cmd + ".c"], cwd=root, env=env, check=True)
        sp.run(["9l", "-o", cmd, cmd + ".o", "libvs.a", "-lventi", "-lthread", "-l9", "-lpthread"],
               cwd=root, env=env, check=True)
    # Keep the regular system utilities first when running the integration script.
    sp.run(["sh", "tests/venti.sh"], env=dict(os.environ, NINE=str(nine), REF_INSPECT=tmp), check=True)
    for status in ([], ["0 used mirrored"] * 3,
                   ["a" * 40 + " sealed mirrored", "1,230 used mirrored", "unexpected"]):
        data = "".join(f"2026/0101 00:00:00 A{i} (0-1)\n2026/0101 00:00:01 A{i}: {s}\n"
                       for i, s in enumerate(status)).encode()
        expected = sp.check_output([plan9 / "bin/awk", "-f", src / "mirror-log.awk"], input=data)
        assert sp.check_output([nine, "awk", "-f", nine.parent.parent / "lib/mirror-log.awk"], input=data) == expected
