"""Compare pic file transitions, nested includes and diagnostic context."""
from pathlib import Path
import os
import subprocess
import tempfile

reference = Path(os.environ["PLAN9"]).resolve() / "bin"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()
documents = [
    'before\n.PS <outer trailing fields\nafter\n',
    '.PS\nprint pid\n.PE\n',
    '.PS\ncopy "missing"\n.PE\n',
    '.lf 78 book\n.PS\nprint 1\ninclude "missing"\nprint 2\n.PE\n',
    '.PS\ncopy "missing"; print "after"\n.PE\n',
    '.PS\ncopy "missing" thru {print $1}\n.PE\n',
    '.PS\ncopy "missing" thru @print $1@\n.PE\n',
    '.PS\nprint 1\n  copy "good"\nprint 3\n.PE\n',
    '.PS\nprint 3; copy "good"; print 1\n.PE\n',
    '.PS\ncopy "good"\ncopy "missing"\n.PE\n',
    '.PS\ncopy "nested"\n.PE\n',
    '.PS\ncopy "nested_eof"\n.PE\n',
    '.PS\ncopy "good"\n',
    '.PS\n',
    '.PS\nbox',
    '.PS\nbox\n',
    '.PS\nbox\n.PE',
    '.PS\nprint 2\n.PE\n.PS\nprint 3\n',
]


def run(command, source, *args):
    with subprocess.Popen([*command, *args], cwd=tmp, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True) as proc:
        try:
            out, err = proc.communicate(source, timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            raise
    err = err.replace(f"{command[-1]}:", "pic:").replace(f"/{proc.pid}/", "/PID/")
    if source == '.PS\nprint pid\n.PE\n':
        assert f"{proc.pid:g}\n" in out, out
        out = out.replace(f"{proc.pid:g}\n", "PID\n", 1)
    return proc.returncode, out, err


with tempfile.TemporaryDirectory() as tmp:
    Path(tmp, "outer").write_text("before outer\n.PS <inner\nafter outer\n")
    Path(tmp, "inner").write_text("before inner\n.PS\nprint 10\n.PE\nafter inner\n")
    Path(tmp, "good").write_text("print 4\n")
    Path(tmp, "bad").write_text('print 5\ncopy "missing"\nprint 6\n')
    Path(tmp, "nested").write_text('copy "bad"\nprint 7\n')
    Path(tmp, "bad_eof").write_text('copy "missing"\n')
    Path(tmp, "nested_eof").write_text('print 2\ncopy "bad_eof"\n')
    for name in ("pic", "svgpic", "tpic"):
        for source in [*documents, None]:
            args = ("missing",) if source is None else ()
            expected = run((reference / name,), source, *args)
            for command in ((nine, name), (nine.with_name(name),)):
                actual = run(command, source, *args)
                assert actual == expected, (command, source, expected, actual)
        # The C implementation dereferences a failed fopen while reporting
        # this diagnostic. Exercise the bounded failure only in the port.
        for command in ((nine, name), (nine.with_name(name),)):
            status, _, diagnostic = run(command, ".PS <missing\n")
            assert status == 1 and diagnostic.startswith("pic: can't open missing"), diagnostic
