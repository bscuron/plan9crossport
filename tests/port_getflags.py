"""Exercise getflags' rc script generation and lib9 output buffering."""
import os
import signal
import subprocess


def exercise(check):
    def ok(flags, args, script):
        check(args, b"ignored input", (script + "status=''\n").encode(), env={"flagfmt": flags})

    def usage(flags, args, flushed=b""):
        check(args, b"", flushed, stderr=b"status=usage\n", env={"flagfmt": flags})

    check(["-z"], b"", b"exit 'missing flagfmt'", stderr=b"$flagfmt not set\n",
          env={"flagfmt": None})
    ok("", [], "flag=()\n*=()\n")
    usage("", ["-a"])
    ok("a,b,c from to", ["-acfoo", "it's", "x y", ""],
       "flaga=()\nflagb=()\nflagc=()\nflaga=1\nflagc=(foo 'it''s')\n*=('x y' '')\n")
    ok("a,b", ["-aba", "-a"], "flaga=()\nflagb=()\nflaga=1\nflagb=1\nflaga=1\nflaga=1\n*=()\n")
    ok("x,y,x arg", ["-x", "file"], "flagx=()\nflagy=()\nflagx=()\nflagx=1\n*=(file)\n")
    ok("a,,b,", ["-,", "arg"], "flaga=()\nflag,=()\nflagb=()\nflag=()\nflag,=(arg)\n*=()\n")
    ok("-", ["---"], "flag-=()\nflag-=1\nflag-=1\n*=()\n")
    ok("🐈,α,☃ a b", ["-🐈α☃雪", "cat"], "flag🐈=()\nflagα=()\nflag☃=()\n"
       "flag🐈=1\nflagα=1\nflag☃=('雪' cat)\n*=()\n")

    for args, operands in [(["--", "-z"], "-z"), (["-", "-a"], "- -a"),
                           (["file", "-a"], "file -a"), (["", "-z"], "'' -z")]:
        ok("a", args, f"flaga=()\n*=({operands})\n")
    ok("x a b", ["-x", "--", "-x", "-x", "", ""],
       "flagx=()\nflagx=(-- -x)\nflagx=('' '')\n*=()\n")
    # Only spaces separate parameter names. A trailing run adds an argument.
    for spec in ("x   ", "x a\tb", "xname"):
        ok(spec, ["-x", "1", "2"], "flagx=()\nflagx=(1)\n*=(2)\n")
    for spec in ("x a  ", "x   a    b", "xa b"):
        ok(spec, ["-x", "1", "2"], "flagx=()\nflagx=(1 2)\n*=()\n")
        usage(spec, ["-x1"])
    usage("x arg", ["-x"])
    usage("a", ["-az"])
    usage("a", ["--a"])

    special = list("`^#*[]=|\\?${}()<>&; \t\n")
    quoted = " ".join("'" + s + "'" for s in special)
    ok("a", [*special, "'", '"', "x\x7f", "雪"], f"""flaga=()
*=({quoted} '''' " x\x7f '雪')
""")
    value = "a" * 494 + "雪" + "'" * 512
    ok("x val", ["-x", value], "flagx=()\nflagx=('" + value.replace("'", "''") + "')\n*=()\n")

    # An error drops even a full block until another character triggers a flush.
    prefix = b"flagx=()\nflagx=("
    for size, flushed in ((496, 0), (497, 512), (1008, 512), (1009, 1024)):
        usage("x a b", ["-x", "a" * size], (prefix + b"a" * size)[:flushed])
    for size, rune in ((494, "雪"), (493, "🐈")):
        usage("x a b", ["-x", "a" * size + rune], prefix + b"'" + b"a" * size)
    usage(",".join(["a"] * 115), ["-z"], (b"flaga=()\n" * 115)[:1024])


def exercise_posix(command):
    import resource
    import socket
    import tempfile

    def run(flags, args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, **options):
        return subprocess.run([*command, *args], stdin=subprocess.DEVNULL, stdout=stdout,
                              stderr=stderr, env=dict(os.environ, flagfmt=flags), timeout=10, **options)

    proc = run(b"\x80,a", ["-a", b"x\xffa", b"\xffabc", b"x\xe0a", b"x\x80"])
    assert proc.returncode == 0 and proc.stderr == b""
    assert proc.stdout == b"flag=()\nflaga=()\nflaga=1\n*=('x' '\xef\xbf\xbdabc' 'x' 'x')\nstatus=''\n"

    # findarg advances by runelen(Runeerror) when the key is malformed.
    proc = run(b"\xe0abc,b", [b"-\xe0", "x"])
    assert proc.returncode == 0 and proc.stderr == b""
    assert proc.stdout == b"flag=()\nflagb=()\nflag\xef\xbf\xbd=(x)\n*=()\nstatus=''\n"

    long_spec = ",".join(["a"] * 115)
    proc = run(long_spec, ["-z"], stderr=subprocess.STDOUT)
    assert proc.returncode == 0 and proc.stdout == (b"flaga=()\n" * 115)[:1024] + b"status=usage\n"

    reader, writer = os.pipe()
    os.close(reader)
    with os.fdopen(writer, "wb") as broken:
        for flags, arg, diagnostic in (("a", "-a", b""), (long_spec, "-z", b"status=usage\n")):
            proc = run(flags, [arg], broken, restore_signals=True)
            assert proc.returncode == -signal.SIGPIPE and proc.stderr == b""
            proc = run(flags, [arg], broken, restore_signals=False)
            assert proc.returncode == 0 and proc.stderr == diagnostic
        # A short invalid script never reaches the pipe.
        proc = run("a", ["-z"], broken)
        assert proc.returncode == 0 and proc.stderr == b"status=usage\n"

    with open(os.devnull, "rb") as readonly:
        proc = run("a", ["-a"], readonly)
        assert proc.returncode == 0 and proc.stderr == b""
        proc = run(long_spec, ["-z"], readonly)
        assert proc.returncode == 0 and proc.stderr == b"status=usage\n"
        proc = run("a", ["-z"], stderr=readonly)
        assert proc.returncode == 0 and proc.stdout == b""

    # Record the actual write boundaries for a successful script.
    reader, writer = socket.socketpair(type=socket.SOCK_DGRAM)
    with reader, writer:
        reader.settimeout(5)
        proc = run("x arg", ["-x", "a" * 494 + "雪"], writer)
        assert proc.returncode == 0 and proc.stderr == b""
        assert reader.recv(1024) == b"flagx=()\nflagx=('" + b"a" * 494
        assert reader.recv(1024) == "雪')\n*=()\nstatus=''\n".encode()

    def short_write():
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        resource.setrlimit(resource.RLIMIT_FSIZE, (7, 7))

    for arg, diagnostic in (("-a", b""), ("-z", b"status=usage\n")):
        with tempfile.TemporaryFile() as dest:
            proc = run(long_spec, [arg], dest, preexec_fn=short_write)
            assert proc.returncode == 0 and proc.stderr == diagnostic
            dest.seek(0)
            assert dest.read() == b"flaga=("
