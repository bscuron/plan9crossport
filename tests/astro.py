"""Compare astro event ordering, prompts and catalogue reads against plan9port."""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(os.environ.get("PLAN9", "../plan9port")).resolve()
reference = root / "bin/astro"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(date, *args, location="40 74 0", combined=False):
    data = f"{date}\n{location}\n".encode()

    def run(*cmd):
        result = subprocess.run([*cmd, *args], input=data, cwd=tmp, timeout=15,
                                env=dict(os.environ, PLAN9=tmp), stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT if combined else subprocess.PIPE)
        return result.returncode, result.stdout, result.stderr

    expected = run(reference)
    for cmd in ((nine, "astro"), (nine.with_name("astro"),)):
        actual = run(*cmd)
        assert actual == expected, (cmd, date, args, expected, actual)
    return expected


with tempfile.TemporaryDirectory() as tmp:
    # Missing star data is reported once per event search. Both position
    # modes use the occultation model without opening the catalogue.
    check("2024 1 1 0 0", "-dlo", "-c2")
    check("2024 1 1 0 0", "-dlop")
    check("2024 1 1 0 0", "-dlo", "-e", "sun", "moon")

    # A missing interval retains the default day. An empty one repeats it.
    for interval in (("-C",), ("-C", ""), ("-C.25d",)):
        check("2024 4 8 18 0", "-djlt", "-e", "sun", "moon", "-c2", *interval,
              location="32.184\n40 74 0", combined=True)

    # Untimed conjunctions and lunar phases tie at midnight.
    for date in ("2024 4 9", "2024 4 12", "2024 4 30", "2024 5 23", "2024 7 13"):
        check(date + " 0 0", "-dl")

    table = Path(tmp, "sky", "estartab")
    table.parent.mkdir()
    row = next(line for line in (root / "sky/estartab").read_bytes().splitlines()
               if line.startswith(b"099305 "))
    table.write_bytes(row)
    assert b"Occultation of SAO" not in check("2024 1 1 0 0", "-dlo")[1]
    table.write_bytes(row.replace(b"099305 ", b"099305x") + b"\n")
    assert b"Occultation of SAO 99305" in check("2024 1 1 0 0", "-dlo")[1]
