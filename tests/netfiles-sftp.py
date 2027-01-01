"""Local netfilelib tests with a private fake batch command and socket."""
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile

bin = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute().parent
ref = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin"
fake = r'''
import os, shlex, sys
from pathlib import Path
assert sys.argv[1:] == ["-b", "/dev/stdin", "fixture"]
cache = os.environ.get("CACHE") == "1"
def prompt():
    if cache:
        print("sftp> ", end="", flush=True)
prompt()
for line in sys.stdin:
    assert line.startswith("-")
    print(("" if cache else "sftp> ") + line, end="", flush=True)
    words = shlex.split(line[1:])
    if words == ["stop"]:
        break
    if words == ["cd","/file"]:
        print("Can't change directory", file=sys.stderr)
    elif words == ["cd","/missing"]:
        print("Couldn't stat remote file", file=sys.stderr)
    elif words == ["ls","-l"]:
        print("d .\nd ..\nd folder\n- file")
    elif words[0] == "get":
        print("Fetching file")
        Path(words[2]).write_bytes(b'hello\x00there')
    elif words[0] == "put":
        print("Uploading file")
        Path("copy").write_bytes(Path(words[1]).read_bytes())
    prompt()
'''


def check(root, env):
    def run(name, path, data=b"", options=()):
        proc = subprocess.run([root / name, *options, "fixture", path],
                              cwd=env["NAMESPACE"], env=env, timeout=8,
                              capture_output=True, input=data)
        assert proc.returncode == 0, (name, proc.stderr)
        return proc.stdout
    assert run("netfilestat", "/") == b"directory\n"
    assert run("netfilestat", "/file") == b"file\n"
    assert run("netfilestat", "/missing") == b"nonexistent\n"
    assert run("netfileget", "/", options=("-d",)) == b"folder/\nfile\n"
    assert run("netfileget", "/file") == b"hello\x00there"
    copy = Path(env["NAMESPACE"]) / "copy"
    payload = bytes(range(256)) * 400
    assert run("netfileput", "/file", payload) == b""
    assert copy.read_bytes() == payload
    copy.unlink()
    assert not list(copy.parent.glob("*.netfile.*"))
    print(root, "cache" if env["CACHE"] == "1" else "batch", "passed")


with tempfile.TemporaryDirectory() as tmp:
    folder = Path(tmp)
    executable = folder / "sftp"
    executable.write_text("#!" + sys.executable + "\n" + fake)
    executable.chmod(0o700)
    env = dict(os.environ, NAMESPACE=tmp, TMPDIR=tmp, CACHE="0",
               PATH=os.pathsep.join((tmp, str(ref), "/bin", "/usr/bin")))
    check(bin, env)
    env["CACHE"] = "1"
    with (folder / "log").open("w") as log:
        subprocess.run([bin / "sftpcache", "fixture"], cwd=tmp, env=env,
                       stdout=log, stderr=log, check=True, timeout=8)
        try:
            check(ref, env)
            check(bin, env)
        finally:
            with socket.socket(socket.AF_UNIX) as sock:
                sock.settimeout(5)
                sock.connect(str(folder / "fixture.sftp"))
                sock.sendall(b"stop\n")
                assert sock.recv(128) == b"!!! unexpected eof\n"
