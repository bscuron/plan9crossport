"""Exercise the Venti inspection commands against a private C build."""
import hashlib
import os
import re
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
    # HeadSize is unsigned on OpenBSD. Negating it before promotion
    # skips 4 GiB instead of rewinding by the size of the header.
    source = root / "cmparenas.c"
    source.write_text(source.read_text().replace("-HeadSize, 1", "-(vlong)HeadSize, 1"))
    for cmd in ("printmap", "printindex", "printarenas", "cmparenas", "reseal", "readifile", "rdarena", "verifyarena", "printarenapart"):
        sp.run(["9c", cmd + ".c"], cwd=root, env=env, check=True)
        sp.run(["9l", "-o", cmd, cmd + ".o", "libvs.a", "-lventi", "-lthread", "-l9", "-lpthread"],
               cwd=root, env=env, check=True)
    def compare_config(*args):
        expected = sp.run(["./readifile", *args], cwd=root, capture_output=True)
        result = sp.run([nine, "venti/readifile", *args], cwd=root, capture_output=True)
        assert result.returncode == expected.returncode, (args, result, expected)
        assert result.stdout == expected.stdout, args
        assert result.stderr == expected.stderr.replace(b"./readifile:", b"venti/readifile:"), (args, result, expected)

    compare_config()
    compare_config("-x")
    compare_config("missing")
    for n in (0, 1, 8192, 8193, 262144, 262145):
        (root / "cfg").write_bytes((b"A\0B\n" * (n // 4 + 1))[:n])
        compare_config("cfg")
    data = bytearray(512 * 1024)
    data[248*1024:256*1024] = (b"venti config\naddr test\n\0ignored").ljust(8192, b"x")
    (root / "cfg").write_bytes(data)
    compare_config("--", "cfg")
    for spec in ("-8k", "0x1000-12K", "010000-020000", "504k-", "0-1M", "4k-?"):
        compare_config("cfg:" + spec)
    for offset in (0, 4096):
        data = bytearray(512 * 1024)
        if offset:
            data[510:512] = b"\x55\xaa"
            data[450] = ord("9")
            data[454:458] = (offset // 512).to_bytes(4, "little")
            data[458:462] = (800).to_bytes(4, "little")
        data[offset+512:offset+1024] = b"part test 8 16\npart venti 16 700\n".ljust(512, b"\0")
        start = offset + 8192 + 248 * 1024
        data[start:start+8192] = (b"venti config\n" + b"x" * 8192)[:8192]
        (root / "cfg").write_bytes(data)
        for label in ("test", "venti", "absent"):
            compare_config("cfg:" + label)
    with (root / "left").open("wb") as f:
        f.truncate(4 * 1024 * 1024)
    sp.run([nine, "venti/fmtarenas", "-a", "1M", "sample", "left"], cwd=root, check=True)
    # Slice offsets in the diagnostic table stay relative to the selected volume.
    image = (root / "left").read_bytes()
    prefix = bytearray(8192)
    prefix[512:1024] = b"part arenas 16 8208\n".ljust(512, b"\0")
    (root / "disk").write_bytes(prefix + image + bytes(8192))
    def compare_report(command, args, data=b""):
        expected = sp.run(["./" + command, *args], input=data, capture_output=True, cwd=root)
        actual = sp.run([nine, "venti/" + command, *args], input=data, capture_output=True, cwd=root)
        assert (actual.returncode, actual.stdout) == (expected.returncode, expected.stdout), (args, actual)
        def normalize(text):
            return re.sub(rb"(?m)^\d{4}/\d{4} \d\d:\d\d:\d\d ", b"", text.replace(b"./" + command.encode(), b"venti/" + command.encode()))
        assert normalize(actual.stderr) == normalize(expected.stderr), (args, actual.stderr, expected.stderr)

    for cmd in ("rdarena", "printarenapart", "verifyarena"):
        compare_report(cmd, ["-x"])
    compare_report("rdarena", ["left", "missing"])
    compare_report("verifyarena", ["-vv"], image[794624:1843200])
    compare_report("verifyarena", ["-vb1M", "disk:arenas", "missing", "sample0", "sample0"])
    compare_report("verifyarena", ["-vv", "left"])
    for selector in ("disk:8k-4104k", "disk:arenas"):
        for flags in ([], ["-q"], ["-v"], ["-qv"]):
            args = [*flags, selector, "sample1"]
            expected = sp.run(["./rdarena", *args], cwd=root, capture_output=True, check=True)
            actual = sp.run([nine, "venti/rdarena", *args], cwd=root, capture_output=True, check=True)
            assert actual.stdout == expected.stdout == image[1843200:2891776]
            assert actual.stderr == expected.stderr, (args, actual.stderr, expected.stderr)
        for command in ("printarenapart", "verifyarena", "checkarenas"):
            plain = sp.run([nine, "venti/" + command, "left"], cwd=root, capture_output=True, check=True)
            selected = sp.run([nine, "venti/" + command, selector], cwd=root, capture_output=True, check=True)
            assert selected.stdout == plain.stdout, (command, selector)
    short = sp.run([nine, "venti/rdarena", "-q", "disk:8k-4096k", "sample2"], cwd=root, capture_output=True)
    assert short.returncode and not short.stdout
    shutil.copy(root / "left", root / "right")
    with (root / "right").open("r+b") as f:
        for offset in (0, 8191, 65536, 1048575, 1048576):
            f.seek(794624 + offset)
            f.write(b"!")
    for flags, names in (([], []), ([], ["none"]), ([], ["sample0", "sample0"]),
                         (["-vb8K", "-s", "20"], ["sample1", "sample0"]),
                         (["-b", "64K"], ["sample2"])):
        args = [*flags, "left", "right", *names]
        expected = sp.run(["./cmparenas", *args], cwd=root, capture_output=True, check=True)
        result = sp.run([nine, "venti/cmparenas", *args], cwd=root, capture_output=True, check=True)
        assert result.stdout == expected.stdout, (args, result.stdout, expected.stdout)
        assert result.stderr == expected.stderr, (args, result.stderr, expected.stderr)
    # Build a sealed arena with obsolete extension fields and padding.
    # Check both messages and the full file, including neighboring arenas.
    for version in (4, 5):
        original = root / "left"
        sp.run([nine, "venti/fmtarenas", *(["-4"] if version == 4 else []),
                "-a", "1M", "sample", "left"], cwd=root, check=True)
        data = bytearray(original.read_bytes())
        start = 794624
        end = start + 1048576
        seal = end - 8192 + (104 if version == 4 else 108)
        data[seal:seal + 2] = b"\x01\x01"
        data[seal + 90] = 123
        data[end - 20:end] = hashlib.sha1(data[start:end]).digest()
        for mismatch, force in ((False, False), (True, False), (True, True)):
            before = data.copy()
            if mismatch:
                before[end - 1] ^= 1
            args = [*(["-f"] if force else []), "-b64K", "copy", "sample0", "sample1", "missing"]
            results = []
            target = root / "copy"
            for cmd in (["./reseal"], [nine, "venti/reseal"]):
                target.write_bytes(before)
                result = sp.run([*cmd, *args], cwd=root, capture_output=True, check=True)
                results.append((result.stderr, target.read_bytes()))
            compare_report("verifyarena", ["-vv", "copy", "sample0", "sample1"])
            assert results[0][0] == results[1][0], (version, args, results[0][0], results[1][0])
            assert results[0][1] == results[1][1]
            if mismatch and not force:
                assert results[1][1] == before
            else:
                assert b"sample0: verified:" in results[1][0]
                assert results[1][1][seal + 90] == 0
                sp.run([nine, "venti/verifyarena", "copy", "sample0"], cwd=root, check=True)
    # Keep the regular system utilities first when running the integration script.
    sp.run(["sh", "tests/venti.sh"], env=dict(os.environ, NINE=str(nine), REF_INSPECT=tmp), check=True)
    for status in ([], ["0 used mirrored"] * 3,
                   ["a" * 40 + " sealed mirrored", "1,230 used mirrored", "unexpected"]):
        data = "".join(f"2026/0101 00:00:00 A{i} (0-1)\n2026/0101 00:00:01 A{i}: {s}\n"
                       for i, s in enumerate(status)).encode()
        expected = sp.check_output([plan9 / "bin/awk", "-f", src / "mirror-log.awk"], input=data)
        assert sp.check_output([nine, "awk", "-f", nine.parent.parent / "lib/mirror-log.awk"], input=data) == expected
