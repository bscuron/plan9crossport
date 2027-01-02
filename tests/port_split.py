"""Compare the files left behind by src/cmd/split.c, including on error."""


def exercise(check):
    def split(args, data, pieces, error=b"", files=None, warning=b""):
        check(args, data, b"", int(bool(error)), error or warning,
              files=files, expected_files={**(files or {}), **pieces})

    split([], b"", {})
    split([], b"unterminated", {})
    split([], b"x\n" * 1000 + b"y\nend", {"xaa": b"x\n" * 1000, "xab": b"y\nend"})
    split(["-l1"], b"\n\x00\xff\r\nlast", {"xaa": b"\n", "xab": b"\x00\xff\r\nlast"})
    split(["-n", "010"], b"a\n" * 9, {"xaa": b"a\n" * 8, "xab": b"a\n"})
    for count in ("0x2", "+2more", "4294967298", " 2"):
        split(["-n1", "-l", count], b"a\nb\nc\n", {"xaa": b"a\nb\n", "xab": b"c\n"})
    for count in ("", "09", "-1", "0", "2147483648", "bad"):
        split(["-n", count], b"a\nb\n", {"xaa": b"a\n", "xab": b"b\n"})
    split(["-n2147483647"], b"a\nb\n", {})
    split(["-n2147483646"], b"a\nb\n", {"xaa": b"a\nb\n"})
    split(["-ixn1", "-f", "", "-s.ext", "--", "-in"], b"skip", {"aa": b"X\n", "ab": b"Y\n"},
          files={"-in": b"X\nY\n", "aa": b"truncate me"})
    split(["-"], b"ignored\n", {"xaa": b"file\n"}, files={"-": b"file\n"})

    # Brdline only accepts complete records up to and including 8192
    # bytes. In line mode Bread copies everything else to the last piece.
    full = b"x" * 8191 + b"\n"
    split(["-n1"], full + b"a\n", {"xaa": full, "xab": b"a\n"})
    split(["-e", "^x"], full + full, {"xaa": full, "xab": full})
    long = b"x" * 8192 + b"\nx\n"
    split(["-n1"], long, {})
    split(["-n1"], b"a\n" + long, {"xaa": b"a\n" + long})
    split(["-e."], b"a\n" + long, {"xaa": b"a\n"})
    split(["-e", "^header"], b"preamble\nheader\ntext\ntail", {"xaa": b"header\ntext\n"})
    split(["-e", ""], b"\na\n", {"xaa": b"\n", "xab": b"a\n"})
    split(["-e.", "-x"], b"one\ntwo\n", {"xaa": b"", "xab": b""})
    split(["-e^tag$"], b"\0tag\ntag\0hidden\nB\0C\n", {"xaa": b"tag\0hidden\nB\0C\n"})

    # Match against folded bytes but preserve every original output byte.
    split(["-e[", "-n1", "-ie^NAME (.*)", "-s.old", "-s", ".TXT"],
          "Name ΔBC\nBody\nNAME DEf\n".encode(),
          {"Δbc.TXT": "Name ΔBC\nBody\n".encode(), "def.TXT": b"NAME DEf\n"})
    split(["-xe^#(.*)", "-s.out"], b"#foo\nold\n#bar\n#foo\nnew\n",
          {"foo.out": b"new\n", "bar.out": b""})
    split(["-x", "-e", "^#([a-z]+)?$", "-fpart", "-s.ext"],
          b"#\na\n#abc\nb\n#\nc\n", {"partaa": b"a\n", "abc.ext": b"b\n", "partab": b"c\n"})
    split(["-e", "([a-b-d]+)"], b"abcd\n", {"abcd": b"abcd\n"})
    split(["-e", "(a*)(a*)", "-s.out"], b"aa\n", {"aa.out": b"aa\n"})
    split(["-e", "(a*)(a*)"], b"a\nx\n", {"a": b"a\n"},
          b"grep: can't create : No such file or directory\n")
    split(["-e", "(z*)", "-sblank"], b"x\n", {"blank": b"x\n"})

    # After zz, warn once and keep writing to the current piece even
    # under -x. A captured filename can still replace that piece.
    alphabet = "abcdefghijklmnopqrstuvwxyz"
    pieces = {"p" + a + b: b"" for a in alphabet for b in alphabet}
    pieces.update({"pzz": b"#\n#\n", "next": b"#\n"})
    split(["-f", "p", "-xe^#(next)?$"], b"#\n" * 678 + b"#next\n#\n", pieces,
          warning=b"split: file pzz not split\n")

    usage = b"usage: split [-n num] [-e exp] [-f stem] [-s suff] [-x] [-i] [file]\n"
    for args in (["-z"], ["-n"], ["-l"], ["-ie"], ["-s"], ["-f"], ["missing", "extra"]):
        split(args, b"", {}, usage)
    for pattern, diagnostic in (("*[", b"malformed '[]'"), ("x|*", b"missing operand for |"),
                                ("a|)", b"unmatched right paren"),
                                ("[" + "a" * 32 + "]", b"char class too large; increase Reclass.spans size"),
                                ("(" * 20 + "a" + ")" * 20, b"can't happen: operator stack overflow")):
        split(["-e", pattern], b"", {}, b"regerror: " + diagnostic + b"\n")
    for path in ("", "-", "missing"):
        split(["-e[", path], b"", {}, b"split: can't open " + path.encode() + b": No such file or directory\n")
    split(["-fmissing/"], b"a\n", {}, b"grep: can't create missing/aa: No such file or directory\n")
    split(["input/b"], b"", {}, b"split: can't open input/b: Not a directory\n", files={"input": b"x"})
    split(["-e^#(.*)"], b"#foo\n#input/b\n", {"foo": b"#foo\n"},
          b"grep: can't create input/b: Not a directory\n", files={"input": b"x"})


def exercise_posix(command):
    import os
    from pathlib import Path
    import resource
    import signal
    import subprocess
    import tempfile

    def limit_size():
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        resource.setrlimit(resource.RLIMIT_FSIZE, (4, 4))

    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        # Short writes during Bwrite and at Bterm both go unreported.
        proc = subprocess.run([*command, "-e^part"], cwd=root, capture_output=True, timeout=10,
                              input=b"part\n" + b"x\n" * 5000 + b"part2\n", preexec_fn=limit_size)
        assert (proc.returncode, proc.stdout, proc.stderr) == (0, b"", b""), (command, proc)
        assert {p.name: p.read_bytes() for p in root.iterdir()} == {"xaa": b"part", "xab": b"part"}

        (root / "dir").mkdir()
        proc = subprocess.run([*command, "-e(.*)"], cwd=root, capture_output=True, timeout=10, input=b"dir\n")
        assert (proc.returncode, proc.stdout, proc.stderr) == (
            1, b"", b"grep: can't create dir: Is a directory\n"), (command, proc)

        # Diagnostics use the signal disposition inherited from the shell.
        read, write = os.pipe()
        os.close(read)
        try:
            for restore, status in ((True, -signal.SIGPIPE), (False, 1)):
                proc = subprocess.run([*command, "-?"], stderr=write, cwd=root, timeout=10,
                                      input=b"", stdout=subprocess.PIPE, restore_signals=restore)
                assert (proc.returncode, proc.stdout) == (status, b""), (command, proc)
        finally:
            os.close(write)
