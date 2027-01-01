"""Compare dc's decimal wrapping and signed-radix fractional output against installed Plan 9."""
import os
from pathlib import Path
import random
import re
import subprocess
import sys

reference = Path(os.environ["PLAN9"]).resolve() / "bin/dc"
candidate = Path(sys.argv[1]).resolve() / "bin/dc"


def result(exe, script):
    command = subprocess.run([exe], input=script, capture_output=True,
                             timeout=20, check=True)
    return command.stdout, command.stderr


rng = random.Random(12)
count = 0
for scale in [1, 2, 3, 4, 5, 6, 7, 9, 10, 11, 15, 20, 45, 99]:
    for base in [2, 3, 5, 7, 10, 16, 25, 99, 100, 127, 1000]:
        samples = [rng.randint(1, 10**rng.randint(1, scale)) for _ in range(64)]
        script = f"{scale}k _{base}o " + " ".join(
            f".{n:0{scale}}pc" for n in samples) + "\n"
        if result(reference, script.encode()) != result(candidate, script.encode()):
            raise AssertionError(f"dc output differs at scale {scale}, base -{base}")
        count += len(samples)
print(f"dc matched {count} negative-radix fractions")

# Exercise both sides of line breaks, with the radix point and sign
# advancing the counter independently of the paired decimal digits.
lengths = [0, 1, 2, 3, 4, 5, 10, 20, 40, *range(63, 75), 129, 130, 131,
           *range(135, 144), 199, 201]
scales = [0, 1, 2, 3, 4, 9, 10, 13, 30, 59, *range(62, 74), 80, 97, 98, 99]
decimals = []
for sign in ["", "_"]:
    for length in lengths:
        whole = ("1" + "23456789" * 30)[:length]
        for scale in scales:
            if length or scale:
                fraction = "." + ("123456789" * 12)[:scale] if scale else ""
                decimals.append(sign + whole + fraction)
    for zeros in range(99):
        decimals.append(sign + "." + "0" * zeros + "1" * (99 - zeros))
script = "".join(number + "pc\n" for number in decimals).encode()
if result(reference, script) != result(candidate, script):
    raise AssertionError("dc decimal line wrapping differs")
print(f"dc matched {len(decimals)} decimal line wraps")

# Y reports allocator-specific block addresses and high-water marks.
# Check the layout, byte count, signed contents and reset between dumps.
dump = re.compile(
    rb"stk [0-9a-f]+ rd [0-9a-f]+ wt ([0-9a-f]+) beg ([0-9a-f]+) last [0-9a-f]+\n"
    rb"((?:-?\d+ )*)\nall \d+ rel \d+ headmor \d+\nnbytes \d+\n"
    rb"longest \d+ active \d+ maxsize \d+\n"
    rb"new all \d+ rel \d+ copy \d+ more \d+ lbytes \d+\n")


def diagnostics(exe, values):
    stdout, stderr = result(exe, b"".join(value + b"YYzpc\n" for value in values))
    matches = list(dump.finditer(stdout))
    assert len(matches) == 2 * len(values), stdout
    for i, match in enumerate(matches):
        wt, beg, data = match.groups()
        assert int(wt, 16) - int(beg, 16) == len(data.split())
        if i % 2:
            assert match[0].endswith(b"new all 0 rel 0 copy 0 more 0 lbytes 0\n")
    return dump.sub(rb"\3\n", stdout), stderr


values = [b"0", b"0.00", b"123.45", b"_1", b"_100", b"_101", b"_101.00",
          b"_1000001", b"_999999", b"12 34*", b"[hello]", "[é]".encode()]
assert diagnostics(reference, values) == diagnostics(candidate, values)
print(f"dc matched {2 * len(values)} diagnostic dumps")

# The C implementation classifies strings using signed chars. p and f
# format individual bytes, while P presents a single NUL-terminated string.
blocks = [s.encode() for s in ("é", "héllo", "好吗", "Ω", "𐀀", "🐝7", "é" * 72)]
blocks += [b"x\xffa", b"\x80\x83d", b"\x00d", b"x\x00h", b"\xff", b"\xff\x01",
           b"\x00\xff", b"\x01\x80", b"\0\0\0", b"\0\0\1"]
alphabet = bytes(b for b in range(256) if b not in b"[]" and (b < 100 or b >= 128))
blocks += [bytes(rng.choices(alphabet, k=rng.randrange(120))) for _ in range(256)]
script = b"".join(b"[" + block + b"]pfPc\n" for block in blocks)
assert result(reference, script) == result(candidate, script)
print(f"dc matched {len(blocks)} signed string blocks")

# Successful comparisons execute the same block returned by l. Missing
# functions install a recovery macro on the stack, other slots yield zero.
macros = [
    b"4l<1>xf 4 1 1=<22>f c 7 1 1=ap",
    b"1 2=<1> 7p 1 2!=<1>p",
    b"2l<1>Pf l<22>P l<23>P",
    b"[l<3>x7p]x f [1 1=<4>]x f",
    b"[3p]s<1>l<1>x [4p]S<1>l<1>xL<1>x l<1>x",
    b"7s<a>l1p 8s<353>lap 9s<>l<0>p",
    b"3 50xf c _1x _100x 1234x 0x 50sa 1 1=af",
    b"4950xf 5152sa laxf",
    "é[é]x".encode() + b"[\xff]x\xff",
]
for key in range(25):
    macros.append(f"7 1 1=<{key}>f l<{key}>xf".encode())
for script in macros:
    assert result(reference, script + b"\n") == result(candidate, script + b"\n"), script
print(f"dc matched {len(macros)} register and macro scripts")

# Z counts the signed complement bytes rather than the printed digits.
# Zero counts still contain a units digit that another Z can inspect.
operands = [str(n).replace("-", "_").encode() for n in
            [0, -1, -9, -10, -11, -99, -100, -101, -899, -900, -901, -999,
             -1000, -1001, -9999, -10000, -99999, 10**100, -(10**120 - 1)]]
operands += [b"[]", b"[a]", b"[\x80\x80]", b"[a\xffx]", b"[\x00\xffx]",
             b"[" + b"x" * 76 + b"]", "[é]".encode(), "[好吗]".encode()]
script = b"zZpc []Z1+pc []X1+pc\n"
script += b"".join(value + op for value in operands for op in
                   (b"Zpc\n", b"ZZpc\n", b"XZpc\n"))
script += b"".join(f"{scale}k 0vXpc 0.0vXpc 0.000vXpc 1.2 1.2-vXpc\n".encode()
                   for scale in (0, 1, 3, 10, 99))
assert result(reference, script) == result(candidate, script)
print("dc matched repeated digit counts and zero root scales")

# ^ checks the scale before requesting its second operand. Division
# preserves an existing zero block, including a failed reciprocal.
script = b"".join(v + b"^fc\n" for v in
                  (b"", b"0", b"1", b"1234", b"_1", b"_111", b"1.0",
                   b"2 1.2", b"[abc]", b"[abc] 2.3", b"7 12 10000"))
for scale in (0, 1, 3, 5, 10):
    script += f"{scale}k\n".encode()
    for zero in (b"0", b"0.0", b"0.000", b"0Z", b"0X"):
        for op in (b"/", b"%"):
            script += zero + b" 3.0" + op + b"dXp c\n"
            script += b"1 " + zero + op + b"dZp c\n"
    for base in (b"0", b"0.00", b".01", b"2", b"_2"):
        script += base + b" _3^dpXp c\n"
script += b"9999999999999999999999999k Kp\n"
assert result(reference, script) == result(candidate, script)
print("dc matched exponent underflow, division by zero and scale recovery")

script = b"".join(value + op + b"3pc\n"
                  for op in (b"=", b"<", b">", b"!=", b"!<", b"!>")
                  for value in (b"", b"0", b"1", b"2", b"_3", b"1.0"))
assert result(reference, script) == result(candidate, script)
print("dc matched comparison underflow without consuming the register key")

# The input radix is an ordinary dc block. A single A restores decimal
# input, regardless of the previous radix, including zero and negatives.
script = b""
for sign in ("", "_"):
    for base in (2**31-1, 2**31, 2**32, 2**63, 2**64, 10**100-13, 10**30-1):
        script += f"{sign}{base}i Ipc 12pc 1.2pc 1.234pc AF12345pc Ai\n".encode()
    for value in (".01", ".02", ".99", ".0001", ".0100", ".0101", "2.900",
                  "2.999", "2.9999", "4294967296.998", "4294967296.99"):
        script += f"{sign}{value}i Ipc Ai\n".encode()
    for op in (":", ";"):
        script += f"7 {sign}999999999999999999999999{op}3pc\n".encode()
assert result(reference, script) == result(candidate, script)
print("dc matched large input radices and signed base-100 scale removal")
