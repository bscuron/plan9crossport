"""sum.c checks for the three algorithms, operand parsing and file I/O."""
import os
from pathlib import Path
import subprocess
import tempfile
import zlib


def _report(data, mode="", name=None):
    size = len(data)
    if mode == "r":
        value = 0
        for byte in data:
            value = ((value >> 1) + ((value & 1) << 15) + byte) & 0xffff
        fields = f"{value:05d}{(size + 1023) // 1024:6d}"
    elif mode == "5":
        value = sum(data)
        fields = f"{(value + (value >> 16)) & 0xffff:05d}{(size + 511) // 512:6d}"
    else:
        trailer = ((size & 0xffffffff) ^ 0xcc55cc55).to_bytes(4, "big")
        value = zlib.crc32(trailer, zlib.crc32(data, 0xffffffff)) ^ 0xffffffff
        fields = f"{value:08x} {size:6d}"
    return (fields + ("" if name is None else " " + name) + "\n").encode()


def exercise(check):
    check([], b"", b"2aa280dc      0\n")
    check(["--"], b"abc", b"05c435fb      3\n")
    check(["-5r"], b"abc", b"16556     1\n")
    check(["-r", "-r55"], b"abc", b"00294     1\n")
    # sum5 folds the high half exactly once, even when that creates a carry.
    check(["-5"], b"\xff" * 514 + b"\x01", b"00000     2\n")
    for arg in ("-x", "-r5?", "--help", "-λ"):
        check([arg, "missing"], b"abc", b"", 1, b"Usage: sum [-r5] [files]\n")

    sample = bytes(range(256)) * 68
    sizes = (0, 1, 511, 512, 513, 1023, 1024, 1025, 8191, 8192, 8193, 17001)
    files = {f"n{size}": sample[:size] for size in sizes}
    for mode in ("", "r", "5"):
        flags = ["-" + mode] if mode else []
        check(flags, sample, _report(sample, mode))
        check(flags + list(files), b"ignored",
              b"".join(_report(data, mode, name) for name, data in files.items()), files=files)
    data = bytes(range(256)) * 4096
    check([], data, _report(data))

    files = {"-": b"abc", "-5": b"", "--": sample, "two words λ": b"\x00\xff"}
    expected = b"".join(_report(data, "r", name) for name, data in files.items())
    for args in (["-r"], ["-r", "--"]):
        check(args + list(files), b"ignored", expected, files=files)
    check([".", "-"], b"", _report(b"abc", name="-"), 1,
          b"sum: .: read error: Is a directory\n", files=files)
    check(["bad", "-", "absent", "-"], b"ignored", _report(b"abc", name="-") * 2, 1,
          b"sum: bad: No such file or directory\nsum: absent: No such file or directory\n", files=files)


def exercise_posix(command):
    import errno
    import signal

    prefix = os.fsencode(command[-1]) + b": "

    def error(name, code):
        return prefix + name + b": " + os.fsencode(os.strerror(code)) + b"\n"

    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "a").write_bytes(b"abc")
        (root / "loop").symlink_to("loop")
        p = subprocess.run([*command, ".", "a/x", "loop", "", "a"], cwd=tmp,
                           capture_output=True, timeout=10)
        diagnostics = (error(b".: read error", errno.EISDIR) + error(b"a/x", errno.ENOTDIR)
                       + error(b"loop", errno.ELOOP) + error(b"", errno.ENOENT))
        assert (p.returncode, p.stdout, p.stderr) == (1, _report(b"abc", name="a"), diagnostics), p
        with (root / "a").open("ab") as stream:
            p = subprocess.run(command, stdin=stream, capture_output=True, timeout=10)
            assert (p.returncode, p.stdout, p.stderr) == (1, b"", error(b"<stdin>: read error", errno.EBADF)), p

        # A malformed byte within a name becomes Runeerror, an incomplete tail is dropped.
        try:
            for name in (b"bad\x80x", b"end\xc2"):
                (root / os.fsdecode(name)).write_bytes(b"")
        except OSError as exc:
            if exc.errno not in (errno.EINVAL, errno.EILSEQ):
                raise
        else:
            p = subprocess.run([*command, b"bad\x80x", b"end\xc2"], cwd=tmp, capture_output=True, timeout=10)
            expected = _report(b"", name="bad\ufffdx") + _report(b"", name="end")
            assert (p.returncode, p.stdout, p.stderr) == (0, expected, b""), p
        _packets(command, root)

    # A read error after successful reads discards the partial checksum.
    reader, writer = os.pipe()
    try:
        os.set_blocking(reader, False)
        os.write(writer, b"abc")
        p = subprocess.run(command, stdin=reader, capture_output=True, timeout=10)
        assert (p.returncode, p.stdout, p.stderr) == (1, b"", error(b"<stdin>: read error", errno.EAGAIN)), p
    finally:
        os.close(reader)
        os.close(writer)

    for restore, status in ((True, -signal.SIGPIPE), (False, 0)):
        reader, writer = os.pipe()
        os.close(reader)
        try:
            p = subprocess.run(command, input=b"abc", stdout=writer, stderr=subprocess.PIPE,
                               restore_signals=restore, timeout=10)
            assert (p.returncode, p.stderr) == (status, b""), p
        finally:
            os.close(writer)


def _packets(command, root):
    """Message boundaries expose sumfile's 8 KiB read and separate print calls."""
    import socket

    if not hasattr(socket, "SOCK_SEQPACKET"):
        return
    try:
        source, sender = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
    except OSError:
        return
    with source, subprocess.Popen(command, stdin=source, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE) as p, sender:
        sender.settimeout(5)
        sender.sendall(b"a" * 8192 + b"x")
        sender.sendall(b"b")
        sender.close()
        assert p.communicate(timeout=5) == (_report(b"a" * 8192 + b"b"), b"")
        assert p.returncode == 0

    # A multibyte rune cannot start in the last byte of the 256-byte print buffer.
    (root / "λ").write_bytes(b"abc")
    prefix = "./" * 127
    receiver, dest = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
    with receiver, dest:
        receiver.settimeout(5)
        p = subprocess.run([*command, prefix + "λ"], stdout=dest, stderr=subprocess.PIPE, cwd=root, timeout=10)
        assert (p.returncode, p.stderr) == (0, b""), p
        dest.close()
        for packet in (b"05c435fb      3", b" " + prefix.encode(), "λ".encode(), b"\n", b""):
            assert receiver.recv(8192) == packet
