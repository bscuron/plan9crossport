"""Exercise every conversion mode of plan9port's unicode command."""
import os
import signal
import subprocess


def table(low, high):
    # Plan 9 accepts the surrogate range and writes a literal byte for U+0000.
    output = bytearray()
    for value in range(low, high + 1):
        output.extend(f"{value:04x} ".encode())
        output.extend(chr(value).encode("utf-8", "surrogatepass"))
        output.append(10 if value == high or (value - low) % 8 == 7 else 9)
    return bytes(output)


def exercise(check):
    usage = b"usage: unicode { [-t] hex hex ... | hexmin-hexmax ... | [-n] char ... }\n"
    for args in ([], ["-nt"], ["--"], ["-X"]):
        check(args, b"41\n", b"", 1, usage)

    # ARGBEGIN ignores unrecognized options. Only the first operand chooses
    # the conversion, including when it is empty or contains a hyphen.
    check(["-Xt", "-t", "--", "41", "0x42", "0X0043"], b"unused", b"ABC")
    check(["-nt", "A-9", "", "z"], b"", b"0041\n002d\n0039\n007a\n")
    check(["-n", "--", "-t", "-"], b"", b"002d\n0074\n002d\n")
    check(["", "0", "0a", "0b", "7F", "80"], b"", b"\0\n\0\n\n\n\x0b\n\x7f\n\xc2\x80\n")
    check(["-t", "g", "41", "0-1"], b"", b"0067\n0034\n0031\n0030\n002d\n0031\n")
    check(["-n", "A日🌍", "λ", "\ufffd", "\U0010ffff"], b"",
          b"0041\n65e5\n1f30d\n03bb\nfffd\n10ffff\n")
    check(["-n", "A", "x\x80y", "B"], b"", b"0041\n0078\n", 1,
          b"unicode: invalid utf string x\xc2\x80y\n")
    check(["-n", "A" * 2000], b"", b"0041\n" * 2000)

    # The reference assigns strtoul to a 32-bit int before checking Runemax.
    check(["-t", "100000041", "", "ffffffff00000042", "10010ffff"],
          b"", b"A\0B\xf4\x8f\xbf\xbf")
    for arg in ("-t", "0x", "110000", "ffffffff", "10000000000000041",
                "0x+1", "1_0", " 41", "41 ", "a-b", "é"):
        check(["41", arg, "42"], b"", b"A\n", 1,
              b"unicode: bad unicode value " + arg.encode() + b"\n")

    check(["-t", "0-", "0x41-0X4a", "100000041-100000042"], b"",
          table(0, 0) + table(65, 74) + table(65, 66))
    check(["0-10ffff"], b"", table(0, 0x10FFFF))
    for arg in ("-", "-0", "z-1", "0x-2", "0-z", "0-1-", "0-110000",
                "110000-110001", "2-1", "1-", "0--1", "41-42x"):
        check(["--", arg], b"", b"", 1, b"unicode: bad range " + arg.encode() + b"\n")
    check(["41-41", "42", "43-43"], b"", b"0041 A\n", 1, b"unicode: bad range 42\n")


def exercise_posix(command):
    # POSIX argv can contain malformed UTF-8. chartorune decodes each bad
    # byte to Runeerror. The diagnostic formatter drops an incomplete tail.
    for args, status, stdout, stderr in (
        (["-n", b"\xed\xa0\x80\xed\xbf\xbf\xf4\x90\x80\x80\xc0\xaf\xff\x80\xc3"],
         0, b"d800\ndfff\n" + b"fffd\n" * 9, b""),
        (["41", b"\xffabc\xe2\x82"], 1, b"A\n", b"unicode: bad unicode value \xef\xbf\xbdabc\n"),
        ([b"41-42\xffxy"], 1, b"", b"unicode: bad range 41-42\n"),
        (["-n", b"A\xc2\x80\xffxy"], 1, b"0041\n", b"unicode: invalid utf string A\xc2\x80\n"),
    ):
        proc = subprocess.run([*command, *args], capture_output=True, timeout=30)
        assert (proc.returncode, proc.stdout, proc.stderr) == (status, stdout, stderr), proc

    # A four-byte rune would straddle byte 8192. Bprint flushes the
    # preceding 8190 bytes and saves the final block until after fprint.
    data = table(0x10000, 0x104B0)
    proc = subprocess.run([*command, "10000-104b0", "bad"], stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, timeout=30)
    assert proc.returncode == 1 and proc.stdout == (
        data[:8190] + b"unicode: bad range bad\n" + data[8190:]
    ), (command, proc.returncode, proc.stdout[8180:8230])

    # The last Bio flush runs after diagnostics. A larger range flushes
    # during conversion. Failed writes do not disable operand validation.
    with open(os.devnull, "rb") as readonly:
        for args, status, diagnostic in (
            (["41"], 0, b""), (["0-2000", "bad"], 1, b"unicode: bad range bad\n"),
        ):
            proc = subprocess.run([*command, *args], stdout=readonly, stderr=subprocess.PIPE, timeout=30)
            assert (proc.returncode, proc.stderr) == (status, diagnostic), proc

    read_fd, write_fd = os.pipe()
    os.close(read_fd)
    with os.fdopen(write_fd, "wb") as broken:
        for args, diagnostic in (
            (["41", "GG"], b"unicode: bad unicode value GG\n"), (["0-2000", "bad"], b""),
        ):
            proc = subprocess.run([*command, *args], stdout=broken, stderr=subprocess.PIPE, timeout=30)
            assert (proc.returncode, proc.stderr) == (-signal.SIGPIPE, diagnostic), proc
        proc = subprocess.run([*command, "0-2000", "bad"], stdout=broken, stderr=subprocess.PIPE,
                              restore_signals=False, timeout=30)
        assert (proc.returncode, proc.stderr) == (1, b"unicode: bad range bad\n"), proc
