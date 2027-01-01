"""Differential tests for the lexical rules of Plan 9 delatex."""
import os
from pathlib import Path
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/delatex"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(data, *files):
    def run(*cmd):
        r = subprocess.run([*cmd, *files], cwd=tmp, input=data,
                           capture_output=True, timeout=10)
        return r.returncode, r.stdout, r.stderr

    expected = run(reference)
    for command in ((nine, "delatex"), (nine.with_name("delatex"),)):
        actual = run(*command)
        if expected != actual:
            raise AssertionError((files, data[:80], repr(expected)[:256],
                                  repr(actual)[:256]))


with tempfile.TemporaryDirectory() as tmp:
    check(b"ABC A'B O'Neil aa'b'c foo''bar a'''B 'lead' tail' x y\n")
    check(b"one@host abc.abc@domain.tld _foo22@foo-xyz abc@. x@ a1_b@x\n")
    check(b"foo\0bar\nnext\n")
    check("café naïve 中文 résumé Δelta Чтение".encode())
    check(b"foo\x80bar one\xffnext\n")
    for ending in (b"lower", b"UPPER", b"Ab", b"x", b"y'z", b"foo@example",
                   b"123abc", b"_abc", b" abc", b"\nabc", b"'abc", b"\\-abc",
                   b"\\textbf{word}", b"% text\nnext", b"foo\\-bar"):
        check(b"pre\\-" + ending + b" end\n")
    check(b"don't\\-know isn't\\-here a'b\\-word abc\\-def'xx\\-gh\n")
    check(b"pre \\( math \\\\) still \\) after \\[ more \\\\] still \\] final\n")
    check(b"pre \\( math\nmore \\) after \\[ hide\nmore \\] final\n")
    check(b"plain $words$ and $$more$$ \\%not comment % ignored\nshown")
    check(b"\\documentclass[opt][another]{article}visible\n"
          b"\\usepackage[multi\nline][more]{hidden}after\n"
          b"\\usepackage[opt] {shown} \\verb+hidden\ninside+visible\n")
    for tag in (b"begin", b"bibitem", b"bibliography", b"bibstyle", b"cite",
                b"end", b"include", b"includeonly", b"input", b"label",
                b"pageref", b"ref", b"documentclass", b"usepackage", b"textbf"):
        check(b"before \\" + tag + b"{first\nsecond} after\n")
    check(b"word " * 4000 + b"hy\\-phen\n")
    Path(tmp, "first").write_bytes(b"first \\[unclosed\n")
    Path(tmp, "second").write_bytes(b"second\n")
    check(b"", "first", "second")
    check(b"", "second", "missing", "second")
    check(b"", ".", "second")
    check(b"stdin", "-")
