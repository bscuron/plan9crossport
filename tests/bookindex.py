"""Compare index stages, diagnostics and all make.index intermediate files."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

plan9 = Path(os.getenv("PLAN9", "../plan9port")).resolve()
original = plan9 / "src/cmd/index"
nine = Path(os.getenv("NINE", "zig-out/bin/9")).absolute()
steps = ["doclean", "deroman", "range.prep", "rotate", "range.sort",
         "range.collapse", "reroman", "num.collapse", "gen.key"]
files = ["foo" + str(n) for n in range(1, 10)] + ["foo.see", "foo.regular", "foo.hier", "foo.all"]


def run(argv, cwd, data=b"", env=None):
    result = subprocess.run(argv, cwd=cwd, env=env, input=data, capture_output=True, timeout=30)
    return result.returncode, result.stdout, result.stderr


def check(data, see, operands=()):
    with tempfile.TemporaryDirectory() as root:
        work = Path(root)
        if see is not None:
            (work / "see.terms").write_bytes(see)
        if operands:
            (work / operands[0]).write_bytes(data)
        expected = run(["sh", original / "make.index", *operands], work, data, env)
        stages = {path: (work / path).read_bytes() for path in files}
        assert stages["foo.all"] == expected[1]
        for command in ([nine, "make.index"], [nine.with_name("make.index")]):
            for name in files:
                (work / name).write_bytes(b"old output\n")
            actual = run([*command, *operands], work, data)
            for name, want in stages.items():
                got = (work / name).read_bytes()
                assert want == got, (command, name, want[:300], got[:300])
            assert actual == expected, (command, expected[2], actual[2])
        if see is None:
            return
        for name, source in zip(steps + ["see.prep", "final.sort", "hierarchy", "format"],
                                [data] + [stages[f] for f in files[:8]] +
                                [see, stages["foo9"] + stages["foo.see"], stages["foo.regular"], stages["foo.hier"]]):
            want = run(["sh", original / name], work, source, env)
            for command in ([nine, name], [nine.with_name(name)]):
                got = run(command, work, source)
                assert got == want, (name, want[2], got[2])


with tempfile.TemporaryDirectory() as scripts:
    # The reference scripts are distributed without executable bits.
    for name in steps + ["see.prep", "final.sort", "hierarchy", "format"]:
        dest = Path(scripts) / name
        shutil.copyfile(original / name, dest)
        dest.chmod(0o755)
    env = dict(os.environ, PLAN9=str(plan9), PATH=scripts + os.pathsep +
               str(plan9 / "bin") + os.pathsep + os.environ["PATH"])
    check(b"1\tIX red apple\n2\tIX red apple\n3\tIX %begin red pear\n"
          b"7\tIX %end red pear\nii\tIX [hello]~world\n", b"apple\tfruit\t%also\n", ("input",))
    check(b"noise\n2\tTL book\n1\tIX %begin start\n4\tIX %end stop\n"
          b"xxxi\tIX bad roman\n", b"")
    check(b"1\tIX topic\n", None)
    check(b"2\tIX {test} key %key Test\n5\tIX [a_b] {other} #123 -\n"
          b"5\tIX [a_b] {other}\n6\tIX [%~] tilde\n", (original / "see.terms").read_bytes())
