"""Compare Venti usage and failure paths without touching real partitions."""
import os
import re
from pathlib import Path
import subprocess as sp
import tempfile

ref = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/venti"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()
checks = 0


def check(cmd, *args):
    global checks
    def run(program, *prefix):
        r = sp.run([program, *prefix, *args], cwd=root, input=b"",
                   capture_output=True, timeout=10)
        name = prefix[0] if prefix else program
        err = re.sub(rb"(?m)^\d{4}/\d{4} \d\d:\d\d:\d\d (err [24]: )", rb"TIME \1", r.stderr)
        return r.returncode, r.stdout, err.replace(os.fsencode(name) + b": ", b"cmd: ")

    expected = run(ref / cmd)
    for invocation in [(nine, "venti/" + cmd), (nine.parent / "venti" / cmd,)]:
        actual = run(*invocation)
        assert actual == expected, (cmd, args, actual, expected)
        assert (root / "disk").read_bytes() == original, (cmd, args)
        checks += 1


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    original = b"x" * (2 * 1024 * 1024)
    (root / "disk").write_bytes(original)
    (root / "empty").touch()
    (root / "small").write_bytes(bytes(4096))
    (root / "noindex").write_bytes(b"mem 1M\n")
    for cmd in ("fmtarenas", "fmtisect", "fmtbloom", "fmtindex"):
        check(cmd)
        check(cmd, "-?")
        check(cmd, "--")
        operands = ["sec"] if cmd in ("fmtarenas", "fmtisect") else []
        for name in ("missing", "empty", "disk:badname", "disk:0-4M", "disk:0-1q"):
            check(cmd, "--", *operands, name)
        if operands:
            for option in ("-b", "-b128k", "-b08", "-b1_024", "-b33T", "-b0b100"):
                check(cmd, option)
            check(cmd, "-b3000", "sec", "disk")
    check("fmtarenas", "-Dx", "-a010M", "sec", "missing")
    check("fmtarenas", "-4Da", "-b0x2k", "sec", "empty")
    check("fmtarenas", "-a1T", "sec", "disk")
    check("fmtindex", "-aa", "--", "noindex")
    check("fmtindex", "-a", "-a", "missing")
    for line in (b"   unknown key # comment", b"queuewrites extra", b"mem bogus",
                 b"icmem 12\nicmem 12", b"bcmem 0\nbcmem 4K\nbcmem 0", b"mem 0\nmem 0",
                 b"index a\nindex b", b"addr a\naddr b", b"webroot one\nwebroot two",
                 b"httpaddr a\nhttpaddr b", b"index " + b"x" * 65):
        (root / "badconfig").write_bytes(line + b"\n")
        check("fmtindex", "badconfig")
    check("fmtbloom", "small")
    for args in (["-N33"], ["-N2", "-N8"], ["-n1M", "-N8"], ["-N3", "-n4"],
                 ["-s1T"], ["-s08"], ["-Nbad"]):
        check("fmtbloom", *args, "disk")
print(f"{checks} Venti formatter checks matched")
