"""Character tables and byte conversion in every radix supported by ascii."""
import os
import subprocess


def label(n):
    if n <= 32:
        controls = ("nul soh stx etx eot enq ack bel bs ht nl vt np cr so si "
                    "dle dc1 dc2 dc3 dc4 nak syn etb can em sub esc fs gs rs us sp")
        return controls.split()[n].ljust(3)
    if n == 127:
        return "del"
    if 128 <= n <= 160:
        return f"x{n:02x}"
    return f" {chr(n)} "


def table(base, size):
    # ascii keeps only enough digits for seven bits, even for the high half.
    capacity = base
    while capacity < 128:
        capacity *= base

    def number(n):
        return (number(n // base) if n >= base else "") + "0123456789abcdefghijklmnopqrstuvwxyz"[n % base]

    width = len(number(127))
    cells = [f"|{number(n % capacity).zfill(width)} {label(n)}" for n in range(size)]
    return ("".join("".join(cells[i:i+8]) + "|\n" for i in range(0, size, 8)) + "\n").encode()


def exercise(check):
    check([], b"ignored", table(16, 128))
    check(["-8onct"], b"", table(8, 256))
    for base in range(2, 37):
        check(["-8b" + str(base)], b"", table(base, 256))
    check(["-dt", *map(str, range(256))], b"", bytes(range(256)) + b"\n")
    check(["-dc", *map(str, range(256))], b"",
          ("".join(label(n) + "\n" for n in range(256)) + "\n").encode())
    check(["-odx", "41", "0a", "ff"], b"", " A \nnl \n ÿ \n\n".encode())
    check(["-n", "abc", "", "é"], b"", b"61\n62\n63\nc3\na9\n\n")
    check(["-b36", "-t", "z", "zz"], b"", b"#\x0f\n")
    check(["-tc", "", "100", "f"*500], b"", b"\0\0\xff\n")
    check(["-tn", "41"], b"", b"34\n31\n\n")
    check(["-"], b"", b"2d\n\n")
    check(["--", "-n"], b"", b"2d\n6e\n\n")
    check(["A", "41"], b"", b"41\n34\n31\n\n")
    check(["", "a"], b"", b"nul\nnl \n\n")
    check(["-n", "a"*4000], b"", b"61\n"*4000 + b"\n")
    for value in ("020", "0x10", " +16tail", "4294967312", "-4294967280"):
        check(["-b", value, "41"], b"", b" A \n\n")
    for args in (["-s"], ["-λ"], ["-b"], ["-b1"], ["-b37"], ["-b0b10"],
                 ["-b", ""], ["-b18446744073709551632"]):
        check(args, b"", b"", 1, b"usage: ascii [-8] [-xod | -b8] [-ncst] [--] [text]\n")
    for bad, char in (("F", b"F"), ("é", b""), ("-x", b"-")):
        check(["41", bad], b"", b" A \n", 1, b"ascii: bad input char " + char + b"\n")


def exercise_posix(command):
    # A diagnostic goes directly to fd 2 before the final Bio flush.
    error = os.fsencode(command[-1]) + b": bad input char G\n"
    for count in (100, 2048, 2049):
        result = subprocess.run([*command, "-c", *(["41"] * count), "G"],
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=20)
        before = 2048 if count > 2048 else 0
        assert result.returncode == 1
        assert result.stdout == b" A \n"*before + error + b" A \n"*(count - before)
