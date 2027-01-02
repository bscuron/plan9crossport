"""Compare mk regular expression rules, recipe bindings and file effects."""
import os
from pathlib import Path
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/mk"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(source, *args):
    def run(*cmd):
        (root / "result").unlink(missing_ok=True)
        result = subprocess.run([*cmd, *args], cwd=root, input=b"", capture_output=True, timeout=10)
        output = root / "result"
        return result.returncode, result.stdout, result.stderr, output.read_bytes() if output.exists() else None

    (root / "mkfile").write_text(source)
    expected = run(reference)
    for cmd in ((nine, "mk"), (nine.with_name("mk"),)):
        got = run(*cmd)
        assert got == expected, (source, args, cmd, expected, got)


with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    for name in ("alpha.c", "β.c", "abc.in", "test.o.in", "a.in", "nine.in", "%.c"):
        (root / name).touch()
    ordinary = """O = one.o two.o
all:V: ${O:%.o=%.p9obj}
	echo build $target $prereq $newprereq
%.p9obj:Q:
	echo making $stem $target
"""
    check(ordinary, "-n")
    check(ordinary, "O=three.o", "all")
    rule = r"""'^(.*)\.o$':R: '\1.c'
	echo $target $alltarget $prereq $newprereq [$stem] [$stem0] [$stem1] [$stem2]
"""
    check(rule, "-n", "alpha.o")
    check(rule, "β.o")
    check(rule, "-n", "missing.o")
    check(rule)
    check(rule + "all:V: alpha.o β.o\n\techo $target $prereq [$stem0] [$stem1]\n", "-n")
    check(rule + "alpha.o:V:\n\techo explicit\n", "-n", "alpha.o")
    check(rule + r"""'^(.*)\.exe$':R: '\1.o'
	echo $stem1 $prereq $target
""", "-n", "alpha.exe")
    check(r"""'(test)\.o':R: &.in
	echo $target $alltarget $stem0 $stem1 $prereq
""", "-n", "prefix-test.o-tail")
    check(r"""'^(a)(bc)?\.out$':R: '\1\2.in'
	echo [$stem1] [$stem2] $prereq
""", "-n", "a.out")
    check(r"""'^(a)(bc)?\.out$':R: '\1\2.in'
	echo [$stem1] [$stem2] $prereq
""", "-n", "abc.out")
    check(r"""'^(1)(2)(3)(4)(5)(6)(7)(8)(nine)$':RV: '\9.in'
	echo $stem0 $stem1 $stem8 $stem9 $prereq >result
""", "12345678nine")
    check(r"""'^(%)\.o$':R: %.c
	echo $stem0 $stem1 $prereq
""", "-n", "%.o")
    check(r"""'^(.*)\.x$' '^(.*)\.y$':R: '\1.c'
	echo $alltarget $target $stem1
""", "-n", "alpha.y")
    check(r"""'^(.*)\.o$':R: '\1.absent'
	echo missing
""" + rule, "-n", "alpha.o")
    # Outside quotes mk treats a bare dollar as a variable with no name,
    # emits a warning and drops the anchor before compiling the pattern.
    check("(ab)$:RV:\n\techo $target $stem0 $stem1\n", "-n", "abcd")
    check("all:V:\n\techo first\n[abc:R:\n", "-n")
    (root / "other").write_text("# header\n[:R:\n")
    check("<other\n", "-n")
