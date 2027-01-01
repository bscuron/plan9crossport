"""Exercise the original sftp batch protocol without an SSH connection."""
import os
from pathlib import Path
import socket
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/sftpcache"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()

fake = r"""#!/bin/sh
PATH=/bin:/usr/bin
[ "$1" = -b ] && [ "$2" = /dev/stdin ] && [ "$3" = fixture ] || exit 2
printf 'welcome\nsftp> '
count=0
while IFS= read -r line; do
    printf '%s\n' "$line"
    count=$((count+1))
    case "$line" in
        -stop) exit 0 ;;
        -failure) printf 'missing file\n' >&2 ;;
        *) printf 'reply %d %s \t\r\n\n' "$count" "$line" ;;
    esac
    printf 'sftp> '
done
"""


def exchange(path, commands):
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(5)
        client.connect(str(path))
        client.sendall(commands)
        data = bytearray()
        while chunk := client.recv(1024):
            data.extend(chunk)
        return bytes(data)


def check(cmd):
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "fixture.sftp"
        executable = Path(tmp) / "sftp"
        executable.write_text(fake)
        executable.chmod(0o700)
        env = dict(os.environ, PATH=tmp, NAMESPACE=tmp)
        with (Path(tmp) / "log").open("w+") as log:
            subprocess.run([*cmd, "fixture"], cwd=tmp, env=env, timeout=8,
                           stdout=log, stderr=log, check=True)
            try:
                assert exchange(path, b"ls a b\nfailure\nDONE\n") == (
                    b"reply 1 -ls a b\n\nmissing file\nDONE\n")
                assert exchange(path, b"\n") == b""
                assert exchange(path, b"pwd\nDONE\n") == b"reply 3 -pwd\n\nDONE\n"
            finally:
                assert exchange(path, b"stop\n") == b"!!! unexpected eof\n"
    print(*cmd, "passed")


for command in ((reference,), (nine, "sftpcache"), (nine.with_name("sftpcache"),)):
    check(command)
