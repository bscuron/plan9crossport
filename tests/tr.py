"""Compare tr on split runes, malformed input, squeeze sets and errors."""
import os
from pathlib import Path
import subprocess

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/tr"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(data, *options):
    def run(*command):
        result = subprocess.run([*command, *options], input=data, capture_output=True, timeout=20)
        message = result.stderr.replace(os.fsencode(reference) + b": ", b"tr: ")
        return result.returncode, result.stdout, message

    expected = run(reference)
    for command in ((nine, "tr"), (nine.with_name("tr"),)):
        actual = run(*command)
        if expected != actual:
            raise AssertionError((command, options, data[-40:], expected, actual))


for data in (
    b"\x80ab", b"\xe2AZa", b"\xff1234ab", b"\xc0\x99aa", b"\xf1\x80\x81",
    b"\xe2\x82", b"abcd", b"aaaabbbbcc\0\0dd", b"abcde\xe2aa\xff",
    b"x" * 4095 + b"\xe2aaabc", b"x" * 4095 + "日λabc".encode(),
):
    for args in (("a", "b"), ("-d", "a"), ("-s", "a-c", "A"),
                 ("-cs", "a-z", r"\000"), ("-cs", "a-z", r"\000X"),
                 ("-cd", "a-z"), ("-ds", "b", "a-c")):
        check(data, *args)
for args in (("-Q",), ("-d",), ("-sd", "b"), ("z-a", "a"),
             ("a", r"\400"), ("aa", "xy")):
    check(b"", *args)

# Keep the producer open, as a pipeline which waits for a response before
# sending the rest of a UTF-8 sequence would do.
if os.name == "posix":
    import select
    for cmd in ((reference,), (nine, "tr"), (nine.with_name("tr"),)):
        with subprocess.Popen([*cmd, "a", "A"], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as pipe:
            for data, expected in ((b"a", b"A"), (b"a\xe2", b"A"), (b"\x82\xac", "€".encode())):
                pipe.stdin.write(data)
                pipe.stdin.flush()
                if not select.select([pipe.stdout], [], [], 10)[0]:
                    pipe.kill()
                    raise AssertionError((cmd, "output not flushed", data))
                assert pipe.stdout.read(len(expected)) == expected
            pipe.stdin.close()
            assert pipe.wait(timeout=10) == 0

    # Force real I/O errors without relying on /dev/full or SIGPIPE
    # handling. Only the child writing this temporary file is limited.
    import resource
    import signal
    import tempfile

    def limit_output():
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        resource.setrlimit(resource.RLIMIT_FSIZE, (2, 2))

    def failures(cmd):
        with tempfile.TemporaryDirectory() as tmp:
            directory = os.open(tmp, os.O_RDONLY)
            try:
                read = subprocess.run([*cmd, "a", "A"], stdin=directory,
                                      capture_output=True, timeout=10)
            finally:
                os.close(directory)
        with tempfile.TemporaryFile() as dest:
            write = subprocess.run([*cmd, "a", "A"], input=b"abc", stdout=dest,
                                   stderr=subprocess.PIPE, preexec_fn=limit_output, timeout=10)
            dest.seek(0)
            results = [(read.returncode, read.stdout, read.stderr),
                       (write.returncode, dest.read(), write.stderr)]
        return [(rc, data, err.replace(os.fsencode(reference) + b": ", b"tr: "))
                for rc, data, err in results]

    expected = failures((reference,))
    for cmd in ((nine, "tr"), (nine.with_name("tr"),)):
        actual = failures(cmd)
        if actual != expected:
            raise AssertionError((cmd, expected, actual))
