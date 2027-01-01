"""Compare local ndb files, collision chains and stale indexes with plan9port."""
import os
from pathlib import Path
import subprocess
import tempfile

ref = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def run(port, cmd, *args):
    prog = [nine, cmd] if port else [ref / cmd]
    p = subprocess.run([*prog, *args], capture_output=True, timeout=10, check=True)
    return p.stdout, p.stderr


def query(db, *args):
    params = ("ndbquery", "-f", db, *args)
    expected = run(False, *params)
    actual = run(True, *params)
    assert actual == expected, (params, expected, actual)


def mkhash(db, key):
    index = Path(f"{db}.{key}")
    index.unlink(missing_ok=True)
    expected = run(False, "ndbmkhash", db, key)
    data = index.read_bytes()
    if key == "sys":
        query(db, "sys", "a")
    index.unlink()
    actual = run(True, "ndbmkhash", db, key)
    assert actual == expected, (expected, actual)
    assert index.read_bytes() == data, (key, data[:96], index.read_bytes()[:96])
    return index


with tempfile.TemporaryDirectory() as d:
    db = Path(d) / "data"
    db.write_bytes(b"# comment\nsys=a sys=a n=first\r\n\n# header\n"
                   b"sys=b n=other\n sys=a n=near\n"
                   b"sys=a n=last\nsys=\xce\xb1 n=greek\n")
    query(db, "sys", "a")
    index = mkhash(db, "sys")
    for value in ("a", "b", "missing", "α"):
        query(db, "sys", value)
        query(db, "sys", value, "n", "2")
    data = index.read_bytes()
    index.write_bytes(data[:8] + b"\x01\x00\x80" * int.from_bytes(data[4:8], "little"))
    query(db, "sys", "a")
    index.write_bytes(bytes(4) + data[4:])
    query(db, "sys", "a")
    index.unlink()

    child = Path(d) / "child"
    child.write_bytes(b"sys=a n=child\nsys=a n=again\n")
    db.write_text(f"database file=child file={db}\nsys=a n=main\n")
    mkhash(child, "sys")
    query(db, "sys", "a")
    query(db, "sys", "a", "n")
    for cmd in ([ref / "ndbmkhash"], [nine, "ndbmkhash"]):
        p = subprocess.run([*cmd, db, "database"], capture_output=True, timeout=10)
        assert (p.returncode, p.stderr) == (1, f"mkhash: {db} changed underfoot\n".encode())
        assert not Path(f"{db}.database").exists()

    # Files above 128 KiB require a current index, even for database=.
    for size in (131072, 131073):
        large = Path(d) / str(size)
        header = b"sys=a n=one\nsys=a n=two\n"
        large.write_bytes(header + b"#\n" * ((size - len(header)) // 2) + b"\n" * (size % 2))
        query(large, "sys", "a")
        query(large, "database", "")
        idx = mkhash(large, "sys")
        query(large, "sys", "a")
        mkhash(large, "database")
        query(large, "sys", "a", "n", "3")
        idx.write_bytes(bytes(4) + idx.read_bytes()[4:])
        query(large, "sys", "a")
