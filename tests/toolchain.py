"""Compare 9c and 9l flags and diagnostics with recording drivers."""
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile

ref = Path(os.environ["PLAN9"]).resolve() / "bin"
port = Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin").resolve()
with tempfile.TemporaryDirectory() as home:
    root = Path(home)
    env = dict(os.environ, PLAN9=home, TMPDIR=home, CC9FLAGS="-DARG -O1", SYSVERSION="5.8")
    (root / "config").write_text("egrep='egrep'\n")
    (root / "lib").mkdir()
    driver = root / "recorder"
    driver.write_text(r"""#!/bin/sh
printf '<%s>\n' "$@"
echo 'In file included from sys.h' >&2
echo 'warn: previously marked deprecated' >&2
echo 'this is an __p9l_autolib_token' >&2
echo 'alpha.c: In function main' >&2
echo 'alpha.c: error: bad (first use in this function)' >&2
echo '"alpha.c", line 3: one' >&2
echo '"alpha.c", line 3: one' >&2
echo 'is dangerous, better use' >&2
echo 'ld: warning: ignoring duplicate libraries: -l9' >&2
echo 'text-based stub' >&2
echo >&2
echo 'last' >&2
exit 7
""")
    driver.chmod(0o700)
    for name in ["clang", "gcc", "cc", "xlc_r", "tcc"]:
        (root / name).symlink_to(driver)
    env["PATH"] = home + os.pathsep + env["PATH"]

    def compare(command, system, cc, *args):
        settings = dict(env, SYSNAME=system, CC9=cc)
        def run(argv):
            p = sp.run([*argv, *args], cwd=root, env=settings, timeout=10, capture_output=True)
            return p.returncode, p.stdout, p.stderr
        expected = run([ref / command])
        for invocation in [[port / command], [port / "9", command]]:
            got = run(invocation)
            if got != expected:
                print(command, system, cc, args)
                print("Expected", expected)
                print("Got", got)
                raise AssertionError("driver behavior differs")

    for system, cc in [("OpenBSD", "clang"), ("NetBSD", "gcc"), ("Linux", "gcc"),
                       ("Linux", "clang"), ("Linux", "tcc"), ("Darwin", "clang"),
                       ("OSF1", "cc"), ("AIX", "xlc_r"), ("SunOS", "cc"), ("SunOS", "gcc"), ("HP-UX", "cc"), ("Other", "cc")]:
        compare("9c", system, cc, "-o", "source.o", "input file.c")
    for system, cc in [("OpenBSD", "clang"), ("Linux", "gcc"), ("Darwin", "clang"),
                       ("OSF1", "cc"), ("AIX", "xlc_r"), ("SunOS", "cc"), ("Other", "cc")]:
        compare("9l", system, cc, "-l", "-o", "prog", "-Llocal", "-lhello")
