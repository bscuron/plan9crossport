"""Compare dc's signed-radix fractional output against installed Plan 9."""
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
