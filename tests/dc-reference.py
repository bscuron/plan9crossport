"""Compare dc's decimal wrapping and signed-radix fractional output against installed Plan 9."""
import os
from pathlib import Path
import random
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
