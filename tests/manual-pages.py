"""Compare installed terminal manuals with pinned troff and report differences."""
import argparse
import os
from pathlib import Path
import subprocess
import sys

if os.name == "posix":
    import resource
    # Some reference versions dump core on individual pages.
    _, hard = resource.getrlimit(resource.RLIMIT_CORE)
    resource.setrlimit(resource.RLIMIT_CORE, (0, hard))


def render(command, page):
    options = ["-n", page.suffix[1:], "--", page.stem] if args.compact else ["-N", "-man", page]
    return subprocess.run(
        [*command, *options], env=env, stdin=subprocess.DEVNULL,
        capture_output=True, timeout=30,
    )


def difference(a, b):
    left = a.split(b"\n")
    right = b.split(b"\n")
    for n, (x, y) in enumerate(zip(left, right), 1):
        if x != y:
            return f"line {n} expected {x!r}, got {y!r}"
    return f"expected {len(a)} bytes, got {len(b)}"


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--compact", action="store_true", help="compare man -n lookup and formatting by section")
parser.add_argument("--report", action="store_true", help="report known formatting differences without failing")
parser.add_argument("pages", nargs="*", help="manual names, for example sleep.1 or 9p.3")
args = parser.parse_args()
root = Path(os.environ.get("PLAN9", "../plan9port")).resolve()
env = dict(os.environ, PLAN9=str(root))
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()
pages = sorted((root / "man").glob("man[134789]/*.[134789]"))
if args.pages:
    names = set(args.pages)
    pages = [p for p in pages if p.name in names]
    if names != {p.name for p in pages}:
        parser.error("requested manual not found")
if not pages:
    parser.error("no manual pages found, set PLAN9 to the pinned installation")

equal = failed = skipped = mismatches = 0
tool = "man" if args.compact else "troff"
for page in pages:
    want = render([root / "bin" / tool], page)
    actual = render([nine, tool], page)
    direct = render([nine.with_name(tool)], page)
    if actual.returncode or direct.returncode or (actual.stdout, actual.stderr) != (direct.stdout, direct.stderr):
        print(page.name, "Zig failed or invocations disagreed", actual.stderr[:200], direct.stderr[:200])
        failed += 1
    elif want.returncode:
        print(page.name, "reference returned", want.returncode)
        skipped += 1
    elif want.stdout != actual.stdout or want.stderr != actual.stderr:
        if want.stdout != actual.stdout:
            print(page.name, difference(want.stdout, actual.stdout))
        else:
            print(page.name, "stderr", difference(want.stderr, actual.stderr))
        mismatches += 1
    else:
        equal += 1
print(f"{equal} matched, {mismatches} differed, {skipped} reference failures, {failed} Zig failures")
sys.exit(1 if failed or (not args.report and (skipped or mismatches)) else 0)
