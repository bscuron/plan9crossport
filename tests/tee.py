"""Compare tee signals and append handling with plan9port, using bounded input."""
import os
from pathlib import Path
import select
import signal
import subprocess
import tempfile
import time

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin" / "tee"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()
payload = bytes(range(256)) * 192


def closed_pipe(cmd, flags):
    read, write = os.pipe()
    os.close(read)
    with os.fdopen(write, "wb") as sink, tempfile.TemporaryFile() as source:
        source.write(payload)
        source.seek(0)
        result = subprocess.run([*cmd, *flags, "copy"], cwd=root, stdin=source,
                                stdout=sink, stderr=subprocess.PIPE, timeout=5)
    return result.returncode, result.stderr, (root / "copy").read_bytes()


def interrupted(cmd, sig, action=signal.SIG_DFL):
    with subprocess.Popen(cmd, cwd=root, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          preexec_fn=lambda: signal.signal(sig, action)) as proc:
        try:
            # Wait until the command has installed its handlers and started copying.
            proc.stdin.write(b"a")
            proc.stdin.flush()
            assert select.select([proc.stdout], [], [], 5)[0]
            assert proc.stdout.read(1) == b"a"
            time.sleep(0.05)
            proc.send_signal(sig)
            if sig in (signal.SIGTSTP, getattr(signal, "SIGIO", None)):
                time.sleep(0.05)
                stdout, stderr = proc.communicate(b"b", timeout=3)
            else:
                proc.wait(timeout=3)
                stdout, stderr = proc.communicate(timeout=3)
            return proc.returncode, stdout, stderr
        finally:
            if proc.poll() is None:
                proc.kill()


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    commands = ((reference,), (nine, "tee"), (nine.with_name("tee"),))
    for flags in ((), ("-i",)):
        expected = closed_pipe(commands[0], flags)
        assert expected[0] == (0 if flags else -signal.SIGPIPE)
        assert expected[2] == (payload if flags else payload[:8192])
        for cmd in commands[1:]:
            assert closed_pipe(cmd, flags) == expected, (cmd, flags)
    for sig in (signal.SIGINT, signal.SIGHUP, signal.SIGTERM, signal.SIGTSTP):
        expected = interrupted((*commands[0], "-i"), sig)
        for cmd in commands[1:]:
            assert interrupted((*cmd, "-i"), sig) == expected, (cmd, sig)
    # SIGIO defaults vary by OS. Compare the response to the local C
    # command for both default and explicitly ignored signal dispositions.
    if hasattr(signal, "SIGIO"):
        for action in (signal.SIG_DFL, signal.SIG_IGN):
            for name in ("cat", "tee"):
                expected = interrupted((reference.with_name(name),), signal.SIGIO, action)
                for cmd in ((nine, name), (nine.with_name(name),)):
                    assert interrupted(cmd, signal.SIGIO, action) == expected, (cmd, action)
    for cmd in commands:
        # A single seek for each open file description leaves both writes
        # at the original end. O_APPEND would append the same bytes twice.
        (root / "copy").write_bytes(b"before")
        result = subprocess.run([*cmd, "-a", "copy", "copy", "new"], cwd=root,
                                input=payload, capture_output=True, timeout=5)
        assert (result.returncode, result.stdout, result.stderr) == (0, payload, b"")
        assert (root / "copy").read_bytes() == b"before" + payload
        assert (root / "new").read_bytes() == payload
        (root / "new").unlink()
