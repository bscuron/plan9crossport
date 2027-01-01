"""Compare tail option handling, input kinds and live output with plan9port."""
import os
from pathlib import Path
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/tail"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()
ports = ((nine, "tail"), (nine.with_name("tail"),))


def check(*args, data=b"a\nb\nc\n"):
    def run(cmd):
        p = subprocess.run([*cmd, *args], input=data, cwd=directory,
                           capture_output=True, timeout=10)
        return p.returncode, p.stdout, p.stderr

    expected = run((reference,))
    for cmd in ports:
        actual = run(cmd)
        assert actual == expected, (cmd, args, len(data), actual[0], actual[2], expected[2])


with tempfile.TemporaryDirectory() as directory:
    Path(directory, "+name").write_bytes(b"one\ntwo\n")
    for args in (("+name",), ("+absent",), ("--suffix",), ("--suffix", "+name"),
                 ("-1", "+name"), ("-r", "+name"), ("-c+2", "+name")):
        check(*args)
    for number in ("010", "0x2", "09", "2147483647", "2147483648",
                   "9223372036854775807", "9223372036854775808", "0xffffffffffffffff"):
        check("-n", number)
        check("-c" + number)
    if os.name == "posix":
        check(os.fsdecode(b"absent\xff"))
        for flags in ((), ("-c1",), ("+0c",), ("+2",), ("-r",)):
            check(*flags, ".")

    for size in (8191, 8192, 16383, 16384, 32769):
        data = b"a\n" + b"x" * size + b"\n\nlast"
        Path(directory, "long").write_bytes(data)
        for flags in (("-2",), ("-3r",), ("+2",), ("-c5",)):
            check(*flags, "long")
            check(*flags, data=data)

if os.name == "posix":
    import select
    import time

    def pipe(cmd, option):
        r, w = os.pipe()
        try:
            os.write(w, b"head\nfirst\n")
            with subprocess.Popen([*cmd, option], stdin=r, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE) as p:
                try:
                    # Ensure the first block has been consumed before testing
                    # whether skip() or copy() made its suffix visible.
                    deadline = time.monotonic() + 5
                    while select.select([r], [], [], 0)[0]:
                        assert p.poll() is None and time.monotonic() < deadline, cmd
                        time.sleep(0.01)
                    early = bool(select.select([p.stdout], [], [], 0.3)[0])
                    os.write(w, b"next\n")
                    assert select.select([p.stdout], [], [], 5)[0], cmd
                    os.close(w)
                    w = None
                    out, err = p.communicate(timeout=5)
                    return early, out, err, p.returncode
                finally:
                    p.kill()
                    p.wait()
        finally:
            if w is not None:
                os.close(w)
            os.close(r)

    for option in ("+2", "+1", "+5c"):
        expected = pipe((reference,), option)
        for cmd in ports:
            assert pipe(cmd, option) == expected, (cmd, option)

    # In follow mode the suffix of the skipped block is held until the
    # next successful copy. Start all commands before appending one line.
    with tempfile.TemporaryDirectory() as tmp:
        source = Path(tmp, "follow")
        source.write_bytes(b"head\nfirst\n")
        followers = []
        try:
            for cmd in ((reference,), *ports):
                p = subprocess.Popen([*cmd, "-f", "+2", source], stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE)
                followers.append(p)
            assert not select.select([p.stdout for p in followers], [], [], 0.5)[0]
            with source.open("ab") as f:
                f.write(b"next\n")
            for p in followers:
                assert select.select([p.stdout], [], [], 8)[0], p.args
                assert os.read(p.stdout.fileno(), 1024) == b"first\nnext\n", p.args
        finally:
            for p in followers:
                p.kill()
                p.wait()
