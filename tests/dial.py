"""Verify two-way transfer and EOF behavior against ephemeral local peers."""
import os
from pathlib import Path
import socket
import subprocess
import tempfile
from concurrent.futures import ThreadPoolExecutor

nine = Path(os.getenv("NINE", "zig-out/bin/9")).absolute()
payload = bytes(range(256)) * 384

def exchange(family, path):
    with socket.socket(family, socket.SOCK_STREAM) as listener:
        listener.bind(path)
        listener.listen()
        listener.settimeout(10)
        address = ("tcp!127.0.0.1!" + str(listener.getsockname()[1])
                   if family == socket.AF_INET else "unix!" + path)
        with subprocess.Popen([nine, "dial", "-e", address],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
            try:
                conn, _ = listener.accept()
                with ThreadPoolExecutor(1) as pool, conn:
                    conn.settimeout(10)
                    result = pool.submit(proc.communicate, payload, timeout=10)
                    with conn.makefile("rb") as reader:
                        assert reader.read(len(payload)) == payload
                    conn.sendall(payload[::-1])
                assert result.result()[0] == payload[::-1]
                assert proc.wait(timeout=5) == 0
            finally:
                if proc.poll() is None:
                    proc.kill()
        with subprocess.Popen([nine, "dial", address], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE) as proc:
            try:
                conn, _ = listener.accept()
                with conn:
                    conn.sendall(b"remote end")
                assert proc.wait(timeout=5) == 0
                assert proc.stdout.read() == b"remote end"
            finally:
                if proc.poll() is None:
                    proc.kill()

exchange(socket.AF_INET, ("127.0.0.1", 0))
if hasattr(socket, "AF_UNIX") and os.name != "nt":
    with tempfile.TemporaryDirectory() as tmp:
        exchange(socket.AF_UNIX, os.path.join(tmp, "service"))
