"""Bounded byte-command failure checks. Set NINE to the installed 9 executable."""
import errno
import os
from pathlib import Path
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time
import unittest

windows = os.name == "nt"
if not windows:
    import resource

    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))

suffix = ".exe" if windows else ""
nine = Path(os.environ.get("NINE", "zig-out/bin/9" + suffix)).absolute()
data = b"012345678\n" * 5000
timeout = 10
posix = unittest.skipIf(windows, "requires Unix descriptor and signal semantics")


def commands(name, *args):
    yield [nine.with_name(name + suffix), *args]
    yield [nine, name, *args]


def zero_file_limit():
    signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
    resource.setrlimit(resource.RLIMIT_FSIZE, (0, 0))


class ByteFailures(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.copy = self.root / "copy"

    def check(self, cmd, *, status=0, error=b"", output=None, **kwargs):
        kwargs.setdefault("stdout", subprocess.PIPE)
        if "stdin" not in kwargs:
            kwargs.setdefault("input", b"")
        result = subprocess.run(cmd, cwd=self.root, timeout=timeout,
                                stderr=subprocess.PIPE, **kwargs)
        self.assertEqual(result.returncode, status, result.stderr[:160])
        self.assertEqual(result.stderr, error)
        if output is not None:
            self.assertEqual(result.stdout, output)

    @posix
    def test_closed_pipe(self):
        # H1/H4. Start with no reader so the first write fails deterministically.
        # Never run an infinite producer, even if tee ignores SIGPIPE.
        for name, args in (("tee", ["copy"]), ("cat", []), ("wc", []),
                           ("echo", ["one"]), ("ascii", []),
                           ("basename", ["a/b"]), ("cleanname", ["a/../b"])):
            for cmd in commands(name, *args):
                with self.subTest(cmd=cmd):
                    read, write = os.pipe()
                    os.close(read)
                    with os.fdopen(write, "wb") as sink:
                        self.check(cmd, input=data, stdout=sink, status=-signal.SIGPIPE)
                    if name == "tee":
                        first = self.copy.read_bytes()
                        self.assertTrue(0 < len(first) <= 8192)
                        self.assertEqual(first, data[:len(first)])
        for cmd in commands("tee", "-i", "copy"):
            with self.subTest(cmd=cmd):
                read, write = os.pipe()
                os.close(read)
                with os.fdopen(write, "wb") as sink:
                    self.check(cmd, input=data, stdout=sink)
                self.assertEqual(self.copy.read_bytes(), data)

    @posix
    def test_interrupted_echo(self):
        # H2. Stop only our child after some bytes have reached its pipe.
        # Drain the pipe only after continuing it. A single write can return
        # a short count when interrupted, but lib9 write retries the rest.
        args = ["a" * 100000, "b" * 100000]
        expected = (" ".join(args) + "\n").encode()
        for cmd in commands("echo", *args):
            with self.subTest(program=cmd[0]):
                with subprocess.Popen(cmd, cwd=self.root, stdin=subprocess.DEVNULL,
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE) as p:
                    try:
                        self.assertTrue(select.select([p.stdout], [], [], timeout)[0])
                        os.kill(p.pid, signal.SIGSTOP)
                        deadline = time.monotonic() + timeout
                        while True:
                            pid, status = os.waitpid(p.pid, os.WUNTRACED | os.WNOHANG)
                            if pid:
                                if not os.WIFSTOPPED(status):
                                    p.returncode = os.waitstatus_to_exitcode(status)
                                    self.fail("echo exited before its pipe filled")
                                break
                            self.assertLess(time.monotonic(), deadline, "echo did not stop")
                            time.sleep(0.005)
                        os.kill(p.pid, signal.SIGCONT)
                        out, err = p.communicate(timeout=timeout)
                    finally:
                        if p.returncode is None:
                            p.kill()
                            p.wait(timeout=timeout)
                self.assertEqual((p.returncode, err), (0, b""))
                self.assertEqual(len(out), len(expected))
                self.assertEqual(out, expected)

    @unittest.skipUnless(sys.platform.startswith("openbsd"), "OpenBSD short-write fixture")
    def test_timed_echo(self):
        # H2. OpenBSD normally resumes a stopped pipe write. A small
        # private socket buffer and SO_SNDTIMEO also force a short write.
        expected = b"a" * 100000 + b" " + b"b" * 100000 + b"\n"
        for cmd in commands("echo", "a" * 100000, "b" * 100000):
            reader, writer = socket.socketpair()
            with self.subTest(program=cmd[0]), reader, writer:
                writer.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
                writer.setsockopt(socket.SOL_SOCKET, socket.SO_SNDTIMEO, struct.pack("@ll", 0, 200000))
                reader.settimeout(timeout)
                with subprocess.Popen(cmd, cwd=self.root, stdin=subprocess.DEVNULL,
                                      stdout=writer, stderr=subprocess.PIPE) as p:
                    try:
                        self.assertTrue(select.select([reader], [], [], timeout)[0])
                        # Give retries the full timeout before the first,
                        # already blocked write returns a short count.
                        writer.setsockopt(socket.SOL_SOCKET, socket.SO_SNDTIMEO, struct.pack("@ll", timeout, 0))
                        writer.close()
                        time.sleep(0.3)
                        out = bytearray()
                        while chunk := reader.recv(65536):
                            out.extend(chunk)
                            self.assertLessEqual(len(out), len(expected))
                        _, err = p.communicate(timeout=timeout)
                    finally:
                        if p.returncode is None:
                            p.kill()
                            p.wait(timeout=timeout)
                self.assertEqual((p.returncode, err), (0, b""))
                self.assertEqual(len(out), len(expected))
                self.assertEqual(out, expected)

    @posix
    def test_wc_read_error(self):
        # H3. A failed read (unlike a failed open) counts a zero row,
        # keeps exit status zero, and includes subsequent files in totals.
        (self.root / "a").write_bytes(b"a b\n")
        for cmd in commands("wc", "a", ".", "a"):
            with self.subTest(cmd=cmd):
                self.check(cmd, error=os.fsencode(".: " + os.strerror(errno.EISDIR) + "\n"),
                           output=b"      1       2       4 a\n      0       0       0 .\n"
                                  b"      1       2       4 a\n      2       4       8 total\n")

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux EINVAL fixture")
    def test_wc_invalid_read(self):
        # Unlike sysfs network attributes, an epoll descriptor is private
        # and always fails read(2) with EINVAL on Linux.
        with select.epoll() as poller:
            for cmd in commands("wc"):
                with self.subTest(cmd=cmd):
                    self.check(cmd, stdin=poller.fileno(), output=b"      0       0       0\n",
                               error=b"<nil>: Invalid argument\n")

    @posix
    def test_failed_output(self):
        # H5. EBADF on write and EFBIG on a private regular file work
        # without /dev/full. Exercise both buffered flush and direct writes.
        for name in ("ascii", "basename", "cleanname"):
            for length in (1, 10000):
                for cmd in commands(name, "x" * length):
                    with self.subTest(program=cmd[0], name=name, length=length):
                        with open(os.devnull, "rb") as sink:
                            self.check(cmd, stdout=sink)
                        with tempfile.TemporaryFile(dir=self.root) as sink:
                            self.check(cmd, stdout=sink, preexec_fn=zero_file_limit)
                            self.assertEqual(sink.tell(), 0)

    def test_unknown_alias(self):
        # M1. Never use a destructive command to detect accidental dispatch.
        alias = self.root / ("myecho" + suffix)
        echo = nine.with_name("echo" + suffix)
        if windows:
            shutil.copyfile(echo, alias)
        else:
            alias.symlink_to(echo)
        result = subprocess.run([alias, "echo", "marker"], capture_output=True,
                                input=b"", cwd=self.root, timeout=timeout)
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertEqual(result.stdout, b"")
        self.assertNotIn(b"panic", result.stderr)

    @unittest.skipUnless(windows or sys.platform == "darwin", "case-folding targets")
    def test_uppercase_alias(self):
        for name, arg, expected in (("ECHO", "a/b", b"a/b\n"), ("BASENAME", "a/b", b"b\n")):
            with self.subTest(name=name):
                alias = self.root / (name + suffix)
                source = nine.with_name(name.lower() + suffix)
                if windows:
                    shutil.copyfile(source, alias)
                else:
                    alias.symlink_to(source)
                self.check([alias, arg], output=expected)

    @posix
    def test_socket_output(self):
        # M2. A UDP socket with no destination cannot send any data.
        reason = os.fsencode(os.strerror(errno.EDESTADDRREQ)) + b"\n"
        for name, args, status, error in (
            ("tee", ["copy"], 0, b""),
            ("echo", ["one"], 0, b"echo: write error: " + reason),
            ("cat", [], 1, b"cat: write error copying <stdin>: " + reason),
        ):
            for cmd in commands(name, *args):
                with self.subTest(cmd=cmd), socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sink:
                    self.check(cmd, input=data, stdout=sink, status=status, error=error)
                    if name == "tee":
                        self.assertEqual(self.copy.read_bytes(), data)

    @posix
    def test_cat_sysfatal(self):
        # Leave two bytes for a three-byte rune at the 255-byte limit.
        for cmd in commands("cat", "一" * 100):
            with self.subTest(cmd=cmd):
                self.check(cmd, status=1, output=b"",
                           error=("cat: can't open " + "一" * 81 + "\n").encode())

    @posix
    def test_libdraw_launch(self):
        # libdraw supplies its client name as argv[0] and duplicates a
        # full-duplex pipe onto stdin and stdout. EOF needs no display.
        parent, child = socket.socketpair()
        with parent, child:
            parent.shutdown(socket.SHUT_WR)
            self.check(["client", "client", "(devdraw)"],
                       executable=nine.with_name("devdraw"),
                       env=dict(os.environ, NOLIBTHREADDAEMONIZE="1"),
                       stdin=child, stdout=child)

    def test_devdraw_argument(self):
        # L1. Use bare argv[0] for the direct invocation, as a shell would.
        env = os.environ.copy()
        env.pop("NOLIBTHREADDAEMONIZE", None)
        for cmd in commands("echo", "echo", "(devdraw)"):
            with self.subTest(cmd=cmd):
                self.check([cmd[0].stem, *cmd[1:]], executable=cmd[0], env=env,
                           output=b"echo (devdraw)\n")
                self.check([cmd[0].stem, *cmd[1:]], executable=cmd[0],
                           env=dict(env, NOLIBTHREADDAEMONIZE="1"),
                           output=b"echo (devdraw)\n")


if __name__ == "__main__":
    unittest.main()
