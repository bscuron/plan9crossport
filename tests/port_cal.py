"""Calendar layout and argument coverage for cal and 9 cal."""
from datetime import date
import os
import signal
import struct
import subprocess
import time


MONTHS = ("January", "February", "March", "April", "May", "June",
          "July", "August", "September", "October", "November", "December")
HEADING = " S  M Tu  W Th  F  S"


def grid(year, month):
    # datetime uses proleptic Gregorian dates. Before the British switch
    # adjust the weekday by the accumulated Julian calendar drift.
    sunday = (date(year, month, 1).weekday() + 1) % 7
    if (year, month) <= (1752, 9):
        y = year - (month <= 2)
        sunday = (sunday + y // 100 - y // 400 - 2) % 7
    leap = year % 4 == 0 and (year <= 1752 or year % 100 != 0 or year % 400 == 0)
    length = (31, 28 + leap, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31)[month - 1]
    cells = ["  "] * sunday
    for day in range(1, length + 1):
        if (year, month) != (1752, 9) or day not in range(3, 14):
            cells.append(f"{day:2}")
    cells.extend(["  "] * (42 - len(cells)))
    return [" ".join(cells[i:i + 7]) for i in range(0, 42, 7)]


def single(year, month):
    lines = [f"   {MONTHS[month - 1]} {year}", HEADING]
    lines.extend(row.rstrip() for row in grid(year, month))
    return ("\n".join(lines) + "\n").encode()


def annual(year):
    lines = ["", "", "", " " * 32 + str(year), ""]
    for start in (1, 4, 7, 10):
        months = range(start, start + 3)
        lines.append(" " * 9 + (" " * 20).join(MONTHS[m - 1][:3] for m in months))
        lines.append("   ".join([HEADING] * 3))
        for rows in zip(*(grid(year, m) for m in months)):
            lines.append("   ".join(rows).rstrip())
    return ("\n".join(lines) + "\n" * 4).encode()


def exercise(check):
    for month, name in enumerate(MONTHS, 1):
        for token in sorted({str(month), name.lower(), name[:3].lower()}):
            check([token, "1752"], b"", single(1752, month))
    check(["sept", "1752"], b"ignored\n", single(1752, 9))
    for year in (1, 4, 12, 100, 400, 1500, 1700, 1752, 1800, 1900, 2000, 2100, 9999):
        check(["feb", str(year)], b"", single(year, 2))

    # All fourteen ordinary annual layouts, plus both calendar systems,
    # the short year of 1752 and the endpoints of the annual form.
    for year in (13, 90, 1500, 1751, 1752, 1753, 1800, 1900, *range(2000, 2028), 9999):
        check([str(year)], b"", annual(year))

    # Decimal accumulation wraps in a signed 32-bit int. Only the month
    # accepts a negative result (the representation of a dictionary word).
    check(["010", "0001"], b"", single(1, 10))
    check(["4294967295", "4294969320"], b"", single(2024, 1))
    check(["4294967284", "9999"], b"", single(9999, 12))
    check(["18446744073709551617", "12"], b"", single(12, 1))
    check(["0" * 300 + "2024"], b"", annual(2024))
    check(["4294969320"], b"", annual(2024))
    for arg in ("", "0", "10000", "-1", "+1", "--", " 1", "1 ", "01x", "0x10",
                "Jan", "Sept", "janu", "février", "１２", "2147483648", "4294967283",
                "4294967296"):
        check([arg], b"", b"cal: bad argument\n", status=1)
    for pair in (["13", "2024"], ["0", "1"], ["jan", "0"], ["12", "10000"],
                 ["jan", "feb"], ["jan", "4294967295"], ["1", ""]):
        check(pair, b"", b"cal: bad argument\n", status=1)
    check(["1", "2", "3"], b"", b"", status=1, stderr=b"usage: cal [month] [year]\n")

    # Shift the current instant into mid-February 2004. This avoids
    # depending on the host timezone or crossing a month during the test.
    offset = 1076803200 - int(time.time())
    data = (b"TZif" + bytes(16) + struct.pack(">6I", 0, 0, 0, 1, 1, 4)
            + struct.pack(">iBiBB", 0, 0, offset, 0, 0) + b"CAL\0")
    env = {"timezone": "calendar.tzif"}
    files = {"calendar.tzif": data}
    check([], b"", single(2004, 2), env=env, files=files)
    for token, month in (("1", 1), ("12", 12), ("sept", 9), ("4294967295", 1)):
        check([token], b"", single(2004, month), env=env, files=files)

    # Timezone databases with a long transition history can exceed 64 KiB.
    # The referenced type and its abbreviation come after all timestamps.
    count = 13300
    data = (b"TZif" + bytes(16) + struct.pack(">6I", 0, 0, 0, count, 1, 4)
            + b"".join(struct.pack(">i", i) for i in range(count)) + bytes(count)
            + struct.pack(">iBB", offset, 0, 0) + b"CAL\0")
    check([], b"", single(2004, 2), env=env, files={"calendar.tzif": data})


def exercise_posix(command):
    # Bio ignores failed flushes on exit. SIGPIPE still follows the
    # disposition inherited across exec.
    for arg, status in (("9999", 0), ("0", 1)):
        cmd = [*command, arg]
        with open(os.devnull, "rb") as readonly:
            result = subprocess.run(cmd, stdout=readonly, stderr=subprocess.PIPE, timeout=10)
        assert (result.returncode, result.stderr) == (status, b""), result
        read_fd, write_fd = os.pipe()
        os.close(read_fd)
        with os.fdopen(write_fd, "wb") as broken:
            for restore, expected in ((True, -signal.SIGPIPE), (False, status)):
                result = subprocess.run(cmd, stdout=broken, stderr=subprocess.PIPE,
                                        restore_signals=restore, timeout=10)
                assert (result.returncode, result.stderr) == (expected, b""), result

    import resource
    import tempfile

    def limit_output():
        resource.setrlimit(resource.RLIMIT_FSIZE, (80, 80))
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)

    with tempfile.TemporaryFile() as output:
        result = subprocess.run([*command, "1752"], stdout=output, stderr=subprocess.PIPE,
                                preexec_fn=limit_output, timeout=10)
        output.seek(0)
        assert (result.returncode, result.stderr, output.read()) == (0, b"", annual(1752)[:80]), result
