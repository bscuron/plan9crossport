"""Exercise filterkit deliver with private mailboxes and a private mail log."""
import os
from pathlib import Path
import re
import subprocess
import tempfile

port = [str(Path(os.environ.get("NINE", "zig-out/bin/9")).resolve()), "upas/deliver"]
reference = os.environ.get("REF_DELIVER")


def exercise(cmd, prelock):
    results = []
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        env = dict(os.environ, PLAN9=tmp, sysname="fixture")
        (root / "log").mkdir()
        log = root / "log/mail"
        log.touch()
        (root / "in").mkdir()
        box = root / "in/box"
        lock = root / "in/L.mbox"
        if prelock:
            lock.touch()
        (root / "sender").write_bytes(b' "a b"@host other\n')
        recipient = "site!next!person"

        def invoke(args, data=b""):
            # Use a regular file for reproducible 64 KiB read boundaries.
            source = root / "input"
            source.write_bytes(data)
            with source.open("rb") as inp:
                return subprocess.run(cmd + args, cwd=tmp, env=env, stdin=inp,
                                      capture_output=True, timeout=8)

        for args, suffix in [
            ([], b" recipient fromaddr-file mbox\n"),
            ([recipient, "missing", "in/box"], b": missing from address\n"),
            ([recipient, "sender", "in/box"], b": opening mailbox: No such file or directory\n"),
        ]:
            result = invoke(args)
            assert result.returncode == 1 and result.stderr.endswith(suffix), result
            assert not box.exists()
        assert lock.exists() and not (root / "L.mbox").exists()
        box.write_bytes(b"old\n")
        for raw, expected in [
            (b"", b"\n\n"),
            (b"plain\x00\n", b"plain\x00\n\n"),
            (b"From one\n", b"From one\n \n\n"),
            (b"mid From text\nFrom two\n", b"mid From text\nFrom two\n \n\n"),
            (b"a" * 65534 + b"From split", b"a" * 65534 + b"From split \n\n"),
            (b"From " + b"b" * 65540, b"From " + b"b" * 65531 + b" " + b"b" * 9 + b"\n\n"),
        ]:
            before = box.read_bytes()
            result = invoke(["-x", "--", recipient, "sender", "in/box"], raw)
            assert (result.returncode, result.stdout, result.stderr) == (0, b"", b""), result
            contents = box.read_bytes()
            assert contents.startswith(before)
            header, body = contents[len(before):].split(b"\n", 1)
            assert re.fullmatch(rb'From "a b"@host .{28}', header), header
            assert body == expected, (len(body), body[-32:])
            entry = log.read_bytes().splitlines()[-1]
            assert entry.startswith(b"fixture "), entry
            assert entry.endswith(b" delivered person " + header + b" (site!next!person) "
                                  + str(len(body)).encode()), entry
            results.append(body)
    return results


actual = exercise(port, False)
if reference:
    # Some Unix hosts reject the C DMEXCL create mode. Supply L.mbox
    # before execution to avoid five minutes of lock retries.
    assert exercise([str(Path(reference).resolve())], True) == actual
