"""Compare local ndb files, collision chains and stale indexes with plan9port."""
import os
from pathlib import Path
import subprocess
import tempfile

ref = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def run(port, cmd, *args, env=None):
    prog = [nine, cmd] if port else [ref / cmd]
    p = subprocess.run([*prog, *args], capture_output=True, timeout=10, check=True, env=env)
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


for data in (b"nj/R1 nj/astro/R1 nj/astro/R1/path nj/astro/R1/C1 nj/astro/\n",
             b"x y\0 ignored\nz\n",
             b"a\xffbcde 10.0.0.1 tail\xff\n",
             b"a " * 63 + b"last tail\n",
             b"prefix\n" + b" " * 8191 + b"\nafter\n",
             b"prefix\n" + b" " * 8192 + b"\nafter\n",
             b"host.example alpha\n" + b"host.example 192.0.2.1\n" * 500 +
             b"host.example beta\nother.example gamma\npartial"):
    expected = subprocess.run([ref / "ndbmkdb"], input=data, capture_output=True, check=True)
    actual = subprocess.run([nine, "ndbmkdb"], input=data, capture_output=True, check=True)
    assert actual.stdout == expected.stdout, (data[:64], expected.stdout, actual.stdout)


with tempfile.TemporaryDirectory() as d:
    # ndbopen(nil) expands #9 literally. A trailing slash in PLAN9 must
    # survive the exact comparison used to reorder the main database.
    home = Path(d) / "ndb"
    home.mkdir()
    (home / "local").write_text(f"database file=extra file={d}//ndb/local\n"
                                "sys=x ip=192.0.2.1 tag=main\n")
    extra = home / "extra"
    extra.write_text("sys=x ip=192.0.2.2 tag=child\n")
    for root in (d, d + "/"):
        env = dict(os.environ, PLAN9=root)
        for params in (("ndbquery", "sys", "x"),
                       ("ndbipquery", "sys", "x", "tag"),
                       ("ndbquery", "-zf", extra, "sys", "x"),
                       ("ndbipquery", f"-zf{extra}", "sys", "x", "tag")):
            expected = run(False, *params, env=env)
            actual = run(True, *params, env=env)
            assert actual == expected, (root, params, expected, actual)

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

    # Keep creation and write failures local to this test directory.
    # With an eight-byte limit only the index header fits.
    errors = Path(d) / "errors"
    errors.write_bytes(b"sys=a\n")
    blocked = Path(f"{errors}.sys")
    blocked.mkdir()
    for cmd in ([ref / "ndbmkhash"], [nine, "ndbmkhash"]):
        p = subprocess.run([*cmd, errors, "sys"], capture_output=True, timeout=10)
        assert (p.returncode, p.stderr) == (1, f"mkhash: can't create {blocked}\n".encode())
    if os.name == "posix":
        import resource
        import signal

        def header_only():
            signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
            resource.setrlimit(resource.RLIMIT_FSIZE, (8, 8))

        short = Path(f"{errors}.tag")
        for cmd in ([ref / "ndbmkhash"], [nine, "ndbmkhash"]):
            p = subprocess.run([*cmd, errors, "tag"], capture_output=True, timeout=10,
                               preexec_fn=header_only, umask=0)
            assert (p.returncode, p.stderr) == (1, f"mkhash: writing {short}\n".encode()), p
            assert short.stat().st_mode & 0o777 == 0o664
            assert short.stat().st_size == 8
            short.unlink()

    # A current header with one readable bucket is still an index.
    # A failed initial slot read ends the search, but a cached miss
    # advances to the child on subsequent queries.
    partial = Path(d) / "partial"
    (Path(d) / "fallback").write_text("sys=b tag=third\n")
    prefix = b"database file=fallback\n"
    partial.write_bytes(prefix + b"sys=a tag=first\nsys=b tag=second\n")
    stamp = int(partial.stat().st_mtime)
    Path(f"{partial}.sys").write_bytes(stamp.to_bytes(4, "little") +
                                      (2).to_bytes(4, "little") +
                                      len(prefix).to_bytes(3, "little"))
    query(partial, "sys", "a")
    query(partial, "sys", "b")
    query(partial, "sys", "b", "tag", "3")

    # Skip the first matching entry, then prefer a later field on the
    # matching line over both the line prefix and the entry default.
    db.write_bytes(b"sys=a other=x\ntag=default\n prev=one tag=early sys=a tag=" +
                   b"v" * 90 + b" sys=a\nsys=a tag=next\n")
    for attr in ("tag", "prev", "absent"):
        query(db, "sys", "a", attr)
    # Repeated queries restore the first cached hit and continue after
    # that entry when the requested attribute is only present later.
    index = mkhash(db, "sys")
    query(db, "sys", "a", "tag", "3")
    query(db, "sys", "a", "absent", "3")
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

    # A relative spelling of the main file opens it again. Only a
    # literal match of the original path moves it within the list.
    db.write_text("database file=child file=data\nsys=a n=main\n")
    query(db, "sys", "a")
    query(db, "sys", "a", "n")

    # lib9 formats each string separately. Interior bad bytes produce
    # Runeerror and incomplete tails end that field, even before '='.
    malformed = Path(d) / "malformed"
    malformed.write_bytes(b"sys=x ip=192.0.2.1 tag=a\xffbcde odd\xff=tail\xff\n"
                          b"sys=y ip=192.0.2.2 tag=last\xe2\x82\n")
    for indexed in (False, True):
        if indexed:
            mkhash(malformed, "sys")
        for name in ("x", "y"):
            query(malformed, "sys", name)
            query(malformed, "sys", name, "tag")
            params = ("ndbipquery", "-f", malformed, "sys", name, "tag")
            assert run(True, *params) == run(False, *params)

    # strncpy ends the visible name or value at an embedded NUL, while
    # the parser still advances past the remainder of the field.
    binary = Path(d) / "binary"
    binary.write_bytes(b"sys=a\0hidden tag=abc\0def x\0yz=check\n")
    query(binary, "sys", "a")
    query(binary, "x", "check")
    mkhash(binary, "sys")
    query(binary, "sys", "a", "tag")

    # The normal reader stops at 8192 bytes, including the newline.
    # mkhash has a larger buffer and can index a later entry directly.
    for length in (8192, 8193, 16380, 16381):
        longline = Path(d) / f"line{length}"
        longline.write_bytes(b"sys=a\nsys=" + b"x" * (length - 5) + b"\nsys=two\n")
        query(longline, "sys", "two")
        mkhash(longline, "sys")
        query(longline, "sys", "two")

    # Replacing the input buffer after a buffered seek changes the first
    # counting pass of mkhash. The last database entry can also hit EOF.
    config = Path(d) / "config"
    for contents in (b"database file=missing\nsys=a\nsys=b\n",
                     b"sys=a\ndatabase\n", b"sys=a\ndatabase\n\n",
                     b"database\nsys=a\n" + b"#" * 8176 + b"\n",
                     b"database\nsys=a\n" + b"#" * 8177 + b"\n",
                     b"database\nsys=a\n" + b"#\n" * 5000 + b"sys=b\n"):
        config.write_bytes(contents)
        mkhash(config, "sys")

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

    hosts = Path(d) / "hosts"
    hosts.write_text(
        "sys=one ip=192.0.2.13 gw=router dns=some.test dns=198.51.100.1\n"
        "sys=router ip=192.0.2.1 ip=192.0.2.2\n"
        "sys=router ip=192.0.2.3\n"
        "sys=some.test ip=198.51.100.10\n"
        "dom=some.test ip=198.51.100.11\n"
        "ipnet=v4 ip=192.0.2.0 ipmask=255.255.255.0 tag=v4\n"
        "sys=six ip=2001:db8::4\n"
        "ipnet=v6 ip=2001:db8:: ipmask=/64 tag=v6\n"
    )
    for stage in range(3):
        if stage == 1:
            for key in ("sys", "ip", "dom", "database"):
                mkhash(hosts, key)
        if stage == 2:
            with hosts.open("ab") as f:
                f.write(b"# comment\n" * 14000)
            mkhash(hosts, "sys")
            mkhash(hosts, "database")
            # Force a stale subnet index independently of the clock.
            ipidx = Path(f"{hosts}.ip")
            ipidx.write_bytes(bytes(4) + ipidx.read_bytes()[4:])
        for args in (("sys", "one", "ip", "@gw", "@dns"),
                     ("sys", "one", "tag", "ipmask"),
                     ("sys", "six", "ip", "tag", "ipmask"),
                     ("ip", "192.0.2.19", "ip", "ipmask", "tag"),
                     ("ip", "10.2.3.4", "ip", "@ipmask"),
                     ("ip", "10.2.3.4", "ipmask", "ipmask"),
                     ("sys", "missing", "ip")):
            params = ("ndbipquery", "-f", hosts, *args)
            expected = run(False, *params)
            actual = run(True, *params)
            assert actual == expected, (stage, params, expected, actual)

    # Expansion through a second file preserves repetitions. Once the
    # child is too large to scan, misses are cached by attribute and value.
    db.write_text("database file=addresses\nsys=one ip=192.0.2.13 "
                  "dns=some.test dns=some.test dns=other.test\n")
    addresses = Path(d) / "addresses"
    addresses.write_text("dom=some.test ip=192.0.2.21 ip=192.0.2.22\n")
    params = ("ndbipquery", "-f", db, "sys", "one", "ip", "@dns")
    for stage in range(3):
        if stage == 1:
            with addresses.open("ab") as f:
                f.write(b"# comment\n" * 14000)
        if stage == 2:
            mkhash(addresses, "dom")
        expected = run(False, *params)
        actual = run(True, *params)
        assert actual == expected, (stage, params, expected, actual)
