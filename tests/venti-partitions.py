"""Exercise Venti writes on private regular files with guard regions."""
from contextlib import contextmanager
import os
from pathlib import Path
import subprocess as sp
import tempfile
import time

nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()
mib = 1024 * 1024


def run(cmd, *args, data=b"", fail=False):
    r = sp.run([nine, "venti/" + cmd, *args], cwd=root, input=data,
               capture_output=True, timeout=20)
    assert r.returncode == (1 if fail else 0), (cmd, args, r.stderr)
    return r.stdout


@contextmanager
def service(name, flags):
    sock = root / name
    addr = "unix!" + str(sock)
    with sp.Popen([nine, "venti/venti", flags, "-I", "64", "-B", "64K",
                   "-c", "config", "-a", addr], cwd=root) as server:
        try:
            for _ in range(200):
                if sock.is_socket():
                    break
                assert server.poll() is None
                time.sleep(.05)
            else:
                raise TimeoutError(sock)
            yield addr
        finally:
            server.terminate()
            server.wait(timeout=10)


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    before = bytearray(b"p" * 8192)
    after = b"s" * 4096
    table = b"part data 16 6160\n\0"
    before[512:512 + len(table)] = table
    sizes = {"arena": 3, "backup": 3, "index": 2, "bloom": 1}
    for name, size in sizes.items():
        (root / name).write_bytes(before + bytes(size * mib) + after)

    arena = "arena:data"
    backup = "backup:8k-3080k"
    index = "index:8k-2056k"
    bloom = "bloom:8k-1032k"
    original = (root / "arena").read_bytes()
    for suffix in (":missing", ":9M-1M", ":8K-10M", ":18446744073709551615T", ":bad"):
        run("fmtarenas", "-4", "a", "arena" + suffix, fail=True)
        assert (root / "arena").read_bytes() == original
    for path in (arena, backup):
        run("fmtarenas", "-4", "-a", "1M", "a", path)
    assert (root / "arena").read_bytes() == (root / "backup").read_bytes()
    run("fmtisect", "-1", "sec", index)
    run("fmtbloom", "-N", "8", bloom)
    (root / "config").write_text(f"index ix\narenas {arena}\nisect {index}\nbloom {bloom}\n")
    run("fmtindex", "config")
    run("buildindex", "-b", "config")
    run("checkindex", "config")

    payload = b"partition data" * 50
    with service("write.sock", "-sw") as addr:
        score = run("write", "-h", addr, data=payload).decode().strip()
        run("sync", "-h", addr)
    run("checkindex", "config")
    run("syncindex", "config")
    with service("read.sock", "-rs") as addr:
        assert run("read", "-h", addr, score) == payload

    run("mirrorarenas", arena, backup)
    original = (root / "arena").read_bytes()
    assert (root / "backup").read_bytes() == original
    with (root / "backup").open("r+b") as f:
        f.seek(len(before) + 270336)
        f.write(b"\0")
    run("fixarenas", "-f", "-a", "1M", "-b", "8K", backup, "none")
    assert (root / "backup").read_bytes() == original
    for name, size in sizes.items():
        contents = (root / name).read_bytes()
        assert len(contents) == len(before) + size * mib + len(after)
        assert contents.startswith(before) and contents.endswith(after), name

    # v4 arena and v1 index formats have deterministic markers. Compare
    # complete backing files and progress reports, including rounding.
    if "PLAN9" in os.environ:
        reference = Path(os.environ["PLAN9"]).resolve() / "bin/venti"
        for cmd, opts in (
            ("fmtarenas", ["-4", "-a", "1M", "a"]),
            ("fmtarenas", ["-4Z", "-a", "1M", "a"]),
            ("fmtisect", ["-1", "sec"]),
            ("fmtbloom", ["-N", "8"]),
            ("fmtbloom", ["-n", "100000"]),
        ):
            def format_with(program):
                f = root / "compare"
                f.write_bytes(before + bytes(3 * mib) + after)
                r = sp.run([program, *opts, "compare:8k-3080k"], cwd=root,
                           capture_output=True, timeout=20, check=True)
                return r.stdout, r.stderr, f.read_bytes()

            expected = format_with(reference / cmd)
            actual = format_with(nine.parent / "venti" / cmd)
            assert actual[:2] == expected[:2], (cmd, opts, actual[:2], expected[:2])
            assert actual[2] == expected[2], (cmd, opts)
