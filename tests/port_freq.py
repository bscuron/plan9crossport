"""Byte and rune histograms, per-file resets and Biobuf I/O boundaries."""
from collections import Counter


def _report(values, fields="doxc"):
    rows = bytearray()
    for code, count in sorted(Counter(values).items()):
        if "d" in fields:
            rows += f"{code:3d} ".encode()
        if "o" in fields:
            rows += f"{code:03o} ".encode()
        if "x" in fields:
            rows += f"{code:02x} ".encode()
        if "c" in fields:
            char = "-" if code <= 32 or 127 <= code < 160 else chr(code)
            rows += char.encode("utf-8", "surrogatepass") + b" "
        rows += f"{count:8d}\n".encode()
    return bytes(rows)


def exercise(check):
    check([], b"", b"")
    check(["-r"], b"", b"")
    check([], b"z!z\n", b" 10 012 0a -        1\n 33 041 21 !        1\n122 172 7a z        2\n")
    data = bytes(range(255, -1, -1)) * 33
    check([], data, _report(data))
    for mask in range(1, 16):
        flags = "".join(c for i, c in enumerate("cxdo") if mask & (1 << i))
        check(["-" + flags], data, _report(data, flags))
    check(["-x", "-cxc", "-dd", "-o"], b"A" * 100000, b" 65 101 41 A   100000\n")

    # -r by itself retains all four fields. Plan 9 accepts surrogate runes.
    values = [0, 1, 31, 32, 33, 126, 127, 159, 160, 255, 256, 2047,
              2048, 0xd800, 0xdfff, 0xfffd, 0xffff, 0x10000, 0x10ffff, 33]
    data = "".join(map(chr, reversed(values))).encode("utf-8", "surrogatepass")
    check(["-r"], data, _report(values))
    check(["-cxr", "-rr"], data, _report(values, "xc"))
    check(["-r", "-do"], data, _report(values, "do"))
    values = list(range(1500))
    check(["-r"], "".join(map(chr, values)).encode(), _report(values))

    # Bgetrune replays bytes after an invalid lead, but drops the entire
    # incomplete lookahead at EOF. Exercise each possible block split.
    for split in (1, 2, 3):
        n = 8192 - split
        check(["-rx"], b"a" * n + "🌍".encode() + b"!", _report([97] * n + [0x1f30d, 33], "x"))
    bad = (b"\xc0\x80", b"\xe0\x9f\xbf", b"\xf0\x8f\xbf\xbf", b"\xf4\x90\x80\x80", b"\xffabc")
    check(["-rd"], b"".join(s + b"!" for s in bad),
          _report([0xfffd] * 14 + [33] * 5 + [97, 98, 99], "d"))
    for tail in (b"\x80", b"\xc2", b"\xe2\x82", b"\xe0x", b"\xf0\x90\x80", b"\xffab"):
        check(["-rd"], b"a" + tail, b" 97        1\n")

    # Only the absence of operands selects stdin. A literal dash is a file.
    files = {"-": b"xx", "-q": b"y", "empty": b"", "a λ": b"zzz"}
    check(["-d", "-", "-q", "a λ", "empty", "-"], b"ignored",
          _report(b"xx", "d") + _report(b"y", "d") + _report(b"zzz", "d") + _report(b"xx", "d"),
          files=files)
    check(["--", "-q"], b"ignored", _report(b"y"), files=files)
    check(["--"], b"Z", _report(b"Z"))
    check(["-", "missing", "a λ", "absent"], b"stdin", _report(b"zzz"),
          stderr=b"cannot open -\ncannot open missing\ncannot open absent\n", files={"a λ": b"zzz"})
    check(["-r", "head", "tail"], b"", _report([0xfffd, 65]), files={"head": b"\xe2\x82", "tail": b"\xacA"})
    for option, byte in (("-z", b"z"), ("-xr-", b"-"), ("-Ā", b"\0"), ("-œ", b"S"), ("-λ", b"")):
        check([option, "missing"], b"ignored", b"", 1, b"freq: unknown option " + byte + b"\n")


def exercise_posix(command):
    import os
    from pathlib import Path
    import resource
    import select
    import signal
    import subprocess
    import tempfile
    import time

    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        (base / "data").write_bytes(b"AAA")
        (base / "link").symlink_to("data")
        p = subprocess.run([*command, ".", "link", b"bad\x80x", b"end\xff"], cwd=tmp,
                           capture_output=True, timeout=10)
        assert (p.returncode, p.stdout, p.stderr) == (
            0, _report(b"AAA"), "cannot open bad�x\ncannot open end\n".encode()), p
        # The eight-character frequency field is a minimum width.
        with (base / "wide").open("wb") as f:
            f.truncate(100000001)
        p = subprocess.run([*command, "wide"], cwd=tmp, capture_output=True, timeout=30)
        assert (p.returncode, p.stdout, p.stderr) == (0, b"  0 000 00 - 100000001\n", b""), p

        # Let the second open block until the first Bflush is visible.
        os.mkfifo(base / "wait")
        with subprocess.Popen([*command, "data", "wait"], cwd=tmp,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as p:
            try:
                assert select.select([p.stdout], [], [], 5)[0], command
                assert os.read(p.stdout.fileno(), 4096) == _report(b"AAA")
                # Opening a FIFO without a waiting reader must not hang
                # the test if the child skipped or failed the second open.
                deadline = time.monotonic() + 5
                while True:
                    try:
                        fd = os.open(base / "wait", os.O_WRONLY | os.O_NONBLOCK)
                        break
                    except OSError:
                        if p.poll() is not None or time.monotonic() > deadline:
                            raise
                        time.sleep(0.01)
                with os.fdopen(fd, "wb") as dest:
                    dest.write(b"B")
                assert p.communicate(timeout=5) == (_report(b"B"), b"")
                assert p.returncode == 0
            finally:
                if p.poll() is None:
                    p.kill()

        # A short Bflush disables output, but later files are still opened.
        def limit_output():
            signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
            resource.setrlimit(resource.RLIMIT_FSIZE, (7, 7))

        with tempfile.TemporaryFile() as out:
            p = subprocess.run([*command, "data", "missing", "link"], cwd=tmp,
                               stdout=out, stderr=subprocess.PIPE, preexec_fn=limit_output, timeout=10)
            out.seek(0)
            assert (p.returncode, out.read(), p.stderr) == (0, _report(b"AAA")[:7], b"cannot open missing\n"), p

    for restore, status in ((True, -signal.SIGPIPE), (False, 0)):
        reader, writer = os.pipe()
        os.close(reader)
        try:
            p = subprocess.run(command, input=b"x", stdout=writer, stderr=subprocess.PIPE,
                               restore_signals=restore, timeout=10)
            assert (p.returncode, p.stderr) == (status, b""), p
        finally:
            os.close(writer)

    reader, writer = os.pipe()
    try:
        os.set_blocking(reader, False)
        os.write(writer, b"a\xe2\x82")
        p = subprocess.run([*command, "-r"], stdin=reader, capture_output=True, timeout=10)
        assert (p.returncode, p.stdout, p.stderr) == (0, _report(b"a"), b""), p
    finally:
        os.close(reader)
        os.close(writer)
    _packets(command)


def _packets(command):
    """Sequenced packets expose read sizes and individual flush boundaries."""
    import socket
    import subprocess

    if not hasattr(socket, "SOCK_SEQPACKET"):
        return
    try:
        source, sender = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
    except OSError:
        return  # Some systems only support stream and datagram socket pairs.
    with source, subprocess.Popen([*command, "-rx"], stdin=source,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE) as p, sender:
        sender.settimeout(5)
        for block in (b"a" * 8191 + b"\xe2", b"\x82\xac" + b"b" * 8189 + b"c"):
            sender.sendall(block)
        sender.close()
        assert p.communicate(timeout=5) == (b"61     8191\n62     8189\n63        1\n20ac        1\n", b"")
        assert p.returncode == 0

    # The next two-byte %C conversion cannot start in the last byte of
    # the 8192-byte block. Numeric fields, by contrast, may be split.
    for values, flags, boundary in (([*range(5), *range(256, 956)], "c", 8191),
                                    (list(range(700)), "d", 8192)):
        receiver, dest = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        with receiver, dest:
            receiver.settimeout(5)
            p = subprocess.run([*command, "-r" + flags], input="".join(map(chr, values)).encode(),
                               stdout=dest, stderr=subprocess.PIPE, timeout=10)
            assert (p.returncode, p.stderr) == (0, b""), p
            expected = _report(values, flags)
            assert receiver.recv(16384) == expected[:boundary]
            assert receiver.recv(16384) == expected[boundary:]
