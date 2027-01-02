"""Check each 9P data write in isolation on a private Acme display."""
import getpass
from pathlib import Path
import runpy
import socket
from struct import pack, unpack
import subprocess as sp
import sys
import time

fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))
root = Path(sys.argv[1]).resolve()
font = str(root / "font/lucm/unicode.9.font") if "--reference" in sys.argv else "/mnt/font/Fixed/15/font"


def string(text):
    return pack("<H", len(text)) + text


def request(kind, payload):
    tag = 65535 if kind == 100 else 1
    sock.sendall(pack("<IBH", 7 + len(payload), kind, tag) + payload)
    n, reply, number = unpack("<IBH", sock.recv(7, socket.MSG_WAITALL))
    body = sock.recv(n-7, socket.MSG_WAITALL) if n > 7 else b""
    assert (reply, number) == (kind+1, tag), (kind, reply, number, body)
    return body


def write(fid, data):
    assert request(118, pack("<IQI", fid, 0, len(data)) + data) == pack("<I", len(data))


def read(fid):
    return request(116, pack("<IQI", fid, 0, 1024))[4:]


with fixture["private_display"](root) as (_, env, cwd):
    env["PLAN9_DISPLAY"] = "x11"
    (cwd / "file").write_bytes(b"abcde")
    editor = sp.Popen([root / "bin/acme", "-c1", "-W", "800x600", "-f", font, "file"], env=env, cwd=cwd)
    try:
        service = Path(env["NAMESPACE"]) / "acme"
        for _ in range(100):
            if service.is_socket():
                break
            time.sleep(.05)
        with socket.socket(socket.AF_UNIX) as sock:
            sock.settimeout(5)
            sock.connect(str(service))
            request(100, pack("<I", 8216) + string(b"9P2000"))
            request(104, pack("<II", 1, 0xffffffff) + string(getpass.getuser().encode()) + string(b""))
            for fid, name in enumerate([b"body", b"addr", b"data", b"ctl", b"tag"], 2):
                request(110, pack("<IIH", 1, fid, 2) + string(b"1") + string(name))
                request(112, pack("<IB", fid, 2))
            # An empty replacement at a point starts a sequence. ctl
            # reports it as undoable even though no Undo word is visible.
            for payload in (b"", b"\0"):
                write(4, payload)
                ctl = read(5).split()
                assert ctl[4] == b"0" and ctl[-2:] == [b"1", b"0"], ctl
                assert b" Del Snarf Put |" in read(6)
                write(5, b"clean")
            write(5, b"nomark")
            write(4, b"")
            assert read(5).split()[-2:] == [b"0", b"0"]
            assert b" Del Snarf |" in read(6)
            assert read(2) == b"abcde"
            request(120, pack("<I", 4))
            request(110, pack("<IIH", 1, 4, 2) + string(b"1") + string(b"data"))
            request(112, pack("<IB", 4, 2))
            write(3, b"#1,#3")
            for payload, expected, pos in [(b"\xce", "a�de", 2), (b"\xbb", "a��de", 3),
                                           ("λ".encode(), "a��λde", 4)]:
                write(4, payload)
                text = read(2)
                assert text == expected.encode(), (text, expected)
                assert list(map(int, read(3).split())) == [pos, pos]
            for payload in [b"\0", b""]:
                write(3, b"#1,#2")
                write(4, payload)
                assert list(map(int, read(3).split())) == [1, 1]
            assert read(2) == "aλde".encode()
            write(5, b"name x\xff\xce\ndirty")
            tag = read(6).decode()
            assert tag.startswith("x�� Del "), tag
            assert int(read(5).split()[1]) == len(tag)
            # fullrunewrite checks the nominal rune length even when
            # enough bytes have arrived to identify a malformed encoding.
            for fid, name in [(2, b"body"), (6, b"tag")]:
                before = read(fid)
                suffix = ""
                for payload, added in [(b"\xf0\x9f", ""), (b"\x9a\x80", "🚀"),
                                       (b"\x80", ""), (b"B", "�B"),
                                       (b"\xe2X", ""), (b"Y", "�XY"),
                                       (b"\xff12", ""), (b"3", "�123"),
                                       (b"\xf0\x9f\x9a", "")]:
                    write(fid, payload)
                    suffix += added
                    assert read(fid) == before + suffix.encode(), (name, payload, read(fid))
                request(120, pack("<I", fid))
                request(110, pack("<IIH", 1, fid, 2) + string(b"1") + string(name))
                request(112, pack("<IB", fid, 2))
                write(fid, b"!")
                assert read(fid) == before + suffix.encode() + b"!"
            print("Acme data replacements, ctl names and streaming body and tag writes match")
    finally:
        editor.terminate()
        editor.wait(timeout=5)
