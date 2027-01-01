"""Compare grep diagnostics and matched output against plan9port."""
import os
from pathlib import Path
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/grep"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(*options, data=b"abc\nxyz\n", stdin=None):
    def run(*cmd):
        result = subprocess.run([*cmd, *options], cwd=tmp, input=data if stdin is None else None,
                                stdin=stdin, capture_output=True, timeout=10)
        return result.returncode, result.stdout, result.stderr

    expected = run(reference)
    for cmd in ((nine, "grep"), (nine.with_name("grep"),)):
        actual = run(*cmd)
        if expected != actual:
            raise AssertionError((cmd, options, expected, actual))


with tempfile.TemporaryDirectory() as tmp:
    (Path(tmp) / "input").write_bytes(b"abc\nxyz\n")
    for flags in ((), ("-c",), ("-L",), ("-ls",), ("-n",)):
        for files in ((".",), ("absent",), ("input/notdir",), ("input", ".", "absent")):
            check(*flags, "a", *files)
    if os.name == "posix":
        directory = os.open(tmp, os.O_RDONLY)
        try:
            check("-c", "a", stdin=directory)
        finally:
            os.close(directory)

    # Bprint and fprint format file names as lib9 %s, even though
    # opening the file and copying its matching records preserve bytes.
    if os.name == "posix":
        for name in (b"bad\xffname", b"short\xe2\x82", b"lead\x80ab", b"end\xff"):
            path = Path(tmp) / os.fsdecode(name)
            try:
                path.write_bytes(b"hit\xff\n[\n")
            except OSError:
                # Some file systems require well-formed UTF-8 names.
                continue
            check("-n", "hit", name, "input")
            check("-cl", "hit", name, "input")
            check("-L", "absent", name)
            check("-f", name)
            path.unlink()
            check("hit", name)
            check("-f", name)
            path.mkdir()
            check("hit", name)

    # Newline is a token and increments the diagnostic counter before
    # an incomplete expression is rejected. Classes may span lines.
    check("-f", ".")
    check("-f", "absent")
    for data in (b"", b"\n", b"a\nb\n", b"a\n\nb", b"a\n[", b"a\n[\n",
                 b"[\na\n", b"a\n(\n", b"a\n)\n", b"a\n+\n", b"a\n|\n",
                 b"a\nb|\n", b"*\n", b"a\0b\n", b"a\n*\nb", b"[x\na]\n",
                 b"[x\na]\n(\n", b"*[\na\n", b"a\n\n\n|\n"):
        (Path(tmp) / "patterns").write_bytes(data)
        check("-f", "patterns")
        if b"\0" not in data:
            check("-e", data.decode())

    # Distinguish incomplete and malformed sequences from a real U+FFFD.
    data = (b"\xff\n\xfa\n\x80\n\xd0\n\xa0\n\xc0\x80\n\xed\xb0\x80\n\x00\nab\x00cd\n"
            + "\u00a0\n🐈\n�\n".encode() + b"a\xffa\n\xe2\x82")
    for pattern in (".", "^.$", "^[^a]$", "[^a]", "�", "^..$", "🐈", "a", "a.a"):
        check(pattern, data=data)
    for pattern in (b"\xff", b"^\xfa$", b"^\x80$"):
        (Path(tmp) / "patterns").write_bytes(pattern)
        check("-f", "patterns", data=data)

    # Only the last byte of an ungrouped UTF-8 literal is repeated.
    # A group or bracket expression repeats all bytes together.
    for char in ("é", "日", "🐈"):
        raw = char.encode()
        data = b"\n".join((b"", raw[:-1], raw, raw * 2, raw + raw[-1:],
                           raw + raw[-1:] * 2, raw[-1:], b"a" + raw, b""))
        for atom in (char, "\\" + char, f"({char})", f"[{char}]", ".", f"({char}|.)"):
            for quantifier in ("?", "*", "+"):
                check(f"^{atom}{quantifier}$", data=data)
        for pattern in (raw[-1:], raw[:-1] + b"$", b"^" + raw[-1:] + b"+$"):
            (Path(tmp) / "patterns").write_bytes(pattern)
            check("-f", "patterns", data=data)

    # Once -f has selected a stream, subsequent -e options keep reading
    # that stream from just after a NUL or report EOF on line zero.
    sample = b"a\nb\na\0\na\0b\nc\nz\n"
    for patterns in (b"a\n", b"a\0b", b"a\0b\0c", b"a\0[", b"a\\", b"a\\\n",
                     b"a\\\nb", b"\\\na", b"a\\\n\\\nb", b"[a\\", b"a\n\\\n", b"a\\\0b"):
        (Path(tmp) / "patterns").write_bytes(patterns)
        for flags in (("-f", "patterns"), ("-e", "z", "-f", "patterns"),
                      ("-f", "patterns", "-e", "z"), ("-f", "patterns", "-ez", "-ey")):
            check(*flags, data=sample)
    for pattern in ("a\\\nb", "a\\\n", "a\\\n\\\nb", "\\\na", "*a\\\nb"):
        check("-e", pattern, data=sample)

    # With -b on stdin output is buffered, but a 512-line boundary
    # flushes earlier matches even when the boundary line did not match.
    if os.name == "posix":
        import select
        for command in ((reference,), (nine, "grep"), (nine.with_name("grep"),)):
            for flags in ("-b", "-bi"):
                child = subprocess.Popen([*command, flags, "hit"], stdin=subprocess.PIPE,
                                         stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                try:
                    child.stdin.write(b"hit\n" + b"x\n" * 511)
                    child.stdin.flush()
                    assert select.select([child.stdout], [], [], 5)[0], (command, flags)
                    assert child.stdout.readline() == b"hit\n"
                    assert child.communicate(timeout=5) == (b"", b"")
                    assert child.returncode == 0
                finally:
                    if child.poll() is None:
                        child.kill()
                        child.wait()

    # rclass emits a raw 0xff byte for empty ranges and splits Unicode
    # intervals at page boundaries before checking their UTF lengths.
    classes = b"\xff\n\x80\n" + "𐀀\n𐀁\n🐈\n日\n\uFFFF\nA\na\nz\n1\n".encode()
    for pattern in ("[z-a]", "[z-a0-9]", "[^z-a]", "[^a]", "[^ab]", "[a-𐀀]",
                    "[a-𐀁]", "[a-𐀿]", "[^𐀀]", "[^𐀁]", "[^𐀿]", "[a-🐈]",
                    "[\ufffe-🐈]", "[^\uffff]", "[^🐈]", "[𐀀-🐈]", "[日-🐈]"):
        check(pattern, data=classes)
    # Use unterminated classes to test lexer limits independently of the
    # much smaller range table used by the reference compiler.
    for prefix, limit in (("[", 16379), ("[^", 16375)):
        for n in (limit-1, limit):
            pattern = prefix + "x" * n
            check(pattern)
            (Path(tmp) / "patterns").write_text(pattern)
            check("-f", "patterns")

    # Grouping is bounded by yacc stack depth, not libregexp captures.
    for n in (127, 128, 300):
        check("(a)" * n, data=b"a" * n + b"\n")
    for prefix, inner, limit in (("", "a", 148), ("x", "a", 147), ("x|", "a", 146),
                                 ("x\n", "a", 146), ("", "a|b", 147), ("", "a*", 148)):
        for n in (limit - 1, limit):
            pattern = prefix + "(" * n + inner + ")" * n
            check(pattern)
            (Path(tmp) / "patterns").write_text(pattern + "\n")
            check("-f", "patterns")

    # ^ consumes the initial file marker or a newline. A match ending
    # after a consumed newline selects the following line if one exists.
    lines = b"a\nb\na\na\n\nb\n\n\na\nb"
    for pattern in ("^^", "^^^", "$^", "^$", "$$", "a^", "a^b", "a$^b", "a$b",
                    "a[\n]b", "a|a^b", "^a^b", "a^b^a", "a^b|b^a", "(a^)+b"):
        check("-n", pattern, data=lines)
        check("-vc", pattern, data=lines)
    check("-ni", "-e", "*A", "-e", "A^B", data=lines)
    check("-n", "a^b", data=b"x" * 16383 + b"a\nb")
    (Path(tmp) / "head").write_bytes(b"a\n")
    (Path(tmp) / "tail").write_bytes(b"b\na\nb")
    check("-n", "a^b", "head", "tail")

    # Full supplementary pages compare the first two UTF-8 bytes
    # independently. Partial pages on either end still match normally.
    points = [0x10000, 0x10001, 0x10fff, 0x11000, 0x20000, 0x30000,
              0x3ffff, 0x40000, 0x40fff, 0x4fefe, 0x50000, 0x50fff,
              0x60000, 0x80000, 0x90000, 0x100000, 0x10ffff]
    data = b"x\n\xff\n" + "".join(chr(c) + "\n" for c in points).encode()
    for low, high in ((0x10000, 0x50fff), (0x30000, 0x40fff), (0x10001, 0x4fefe),
                      (0x10000, 0x10ffff), (0x30000, 0x40000), (0x30000, 0x50000),
                      (0x40000, 0x10ffff), (0x10000, 0x90fff)):
        pair = chr(low) + "-" + chr(high)
        check("-n", "[" + pair + "]", data=data)
        check("-v", "^[x" + pair + "]+$", data=data)

    # Keep the stream open. NUL ends yyparse, and a subsequent -e
    # continues from the unread bytes of that same -f stream.
    if os.name == "posix":
        fifo = Path(tmp) / "stream"
        os.mkfifo(fifo)
        for data, args, expected in (
            (b"a\0", (), (0, b"a\n", b"")),
            (b"a\n\0", (), (0, b"a\n", b"")),
            (b"a\0b\0", ("-e", "ignored"), (0, b"a\nb\n", b"")),
            (b"a\\\0b\0", (), (0, b"a\0b\n", b"")),
            (b"a\n(\n", (), (1, b"", b"grep: stream:3: syntax error\n")),
            (b"[\nx]\n(\n", (), (1, b"", b"grep: stream:4: syntax error\n")),
        ):
            for cmd in ((reference,), (nine, "grep"), (nine.with_name("grep"),)):
                fd = os.open(fifo, os.O_RDWR | os.O_NONBLOCK)
                try:
                    os.write(fd, data)
                    subject = b"a\0b\n" if b"\\\0" in data else b"a\nb\n"
                    result = subprocess.run([*cmd, "-f", "stream", *args], cwd=tmp,
                                            input=subject, capture_output=True, timeout=5)
                    assert (result.returncode, result.stdout, result.stderr) == expected, (cmd, data)
                finally:
                    os.close(fd)

    # Split a literal, an escaped NUL and a multiline class across reads.
    for head, tail in ((b"*", b"hit"), (b"a\\", b"\0b"), (b"[x", b"\na]")):
        (Path(tmp) / "patterns").write_bytes(b"z" + b"\n" * (8191 - len(head)) + head + tail + b"\0b")
        check("-f", "patterns", "-e", "ignored", data=b"a\nb\na\0b\nhit\n")
    (Path(tmp) / "second").write_bytes(b"x\0y")
    check("-f", "patterns", "-f", "second", "-e", "ignored", data=b"a\nb\nx\ny\n")
