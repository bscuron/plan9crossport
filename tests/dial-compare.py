"""Compare dial address syntax, error text and connected UDP with plan9port."""
import os
from pathlib import Path
import socket
import subprocess
import tempfile

ref = Path(os.getenv("PLAN9", "../plan9port")).resolve() / "bin/dial"
nine = Path(os.getenv("NINE", "zig-out/bin/9")).absolute()
commands = ((ref,), (nine, "dial"), (nine.with_name("dial"),))


def diagnostic(cmd, addr):
    p = subprocess.run([*cmd, addr], input=b"", capture_output=True, timeout=5)
    return p.returncode, p.stdout, p.stderr.replace(os.fsencode(cmd[0]) + b":", b"dial:")


with tempfile.TemporaryDirectory() as directory:
    for addr in ("-", "/tmp", "localhost!123", "tcp!!80", "net!localhost!123",
                 "tcp!localhost!", "tcp!localhost!09", "tcp!127.0.0.1!nonesuch",
                 "tcp!*!80", "udp!0.0.0.0!1", "tcp!::!80", "other!localhost!1",
                 "unix!" + directory + "/absent", "net!" + directory + "/absent",
                 "unix!" + "a" * 120):
        expected = diagnostic(commands[0], addr)
        for command in commands[1:]:
            actual = diagnostic(command, addr)
            assert actual == expected, (command, addr, expected, actual)


with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as peer:
    peer.bind(("127.0.0.1", 0))
    peer.settimeout(5)
    for cmd in commands:
        addr = "udp!127.0.0.1!" + hex(peer.getsockname()[1])
        with subprocess.Popen([*cmd, "-e", addr], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            try:
                child.stdin.write(b"test\x00packet")
                child.stdin.flush()
                packet, sender = peer.recvfrom(8192)
                assert packet == b"test\x00packet"
                peer.sendto(b"answer", sender)
                peer.sendto(b"", sender)
                assert child.communicate(timeout=5) == (b"answer", b"")
                assert child.returncode == 0
            finally:
                if child.poll() is None:
                    child.kill()
