"""Compare listen1 diagnostics and simultaneous local connections with plan9port."""
import os
from pathlib import Path
import re
import socket
import subprocess
import tempfile
import time

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/listen1"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()
commands = ((reference,), (nine, "listen1"), (nine.with_name("listen1"),))


def diagnostic(cmd, args):
    p = subprocess.run([*cmd, *args], capture_output=True, timeout=5)
    return p.returncode, p.stdout, p.stderr.replace(os.fsencode(cmd[0]) + b":", b"listen1:")


def connect(server, address):
    deadline = time.monotonic() + 5
    while True:
        client = socket.socket(socket.AF_UNIX if isinstance(address, str) else socket.AF_INET)
        client.settimeout(5)
        try:
            client.connect(address)
            return client
        except (FileNotFoundError, ConnectionRefusedError):
            client.close()
            if server.poll() is not None or time.monotonic() >= deadline:
                raise
            time.sleep(.02)


def session(cmd, address, *args, verbose=True):
    label = "unix!" + address if isinstance(address, str) else "tcp!%s!%s" % address
    flags = ["-tv", "--"] if verbose else []
    server = subprocess.Popen([*cmd, *flags, label, *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    replies = []
    try:
        with connect(server, address) as first, connect(server, address) as second:
            for client, data in ((second, b"second\x00\xff\n"), (first, b"first")):
                if args[0] == "/bin/cat":
                    client.sendall(data)
                    client.shutdown(socket.SHUT_WR)
                with client.makefile("rb") as response:
                    replies.append(response.read())
        assert server.poll() is None
    finally:
        server.terminate()
        out, err = server.communicate(timeout=5)
    return replies, re.sub(rb"/dev/fd/[0-9]+", b"/dev/fd/N", out), err


def compare(fn, *args, **kwargs):
    expected = fn(commands[0], *args, **kwargs)
    for cmd in commands[1:]:
        actual = fn(cmd, *args, **kwargs)
        assert actual == expected, (cmd, args, expected, actual)


for args in ([], ["-x"], ["-v", "tcp!localhost!1"]):
    compare(diagnostic, args)
for bad in ("bad", "tcp!80", "tcp!!80", "tcp!localhost!", "net!localhost!1234",
            "tcp!127.0.0.1!nosuchservice", "other!localhost!123"):
    compare(diagnostic, ["-v", bad, "/bin/cat"])
with tempfile.TemporaryDirectory() as tmp:
    path = tmp + "/listener"
    compare(session, path, "/bin/cat")
    compare(session, path, "/no/such/program")
    compare(session, path, "/bin/echo", "two words", verbose=False)
with socket.socket() as sock:
    sock.bind(("127.0.0.1", 0))
    endpoint = sock.getsockname()
compare(session, endpoint, "/bin/cat")
