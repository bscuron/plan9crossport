"""Compare manual rendering and HTML conversion against pinned plan9port."""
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


def render(command, page, device, converter):
    if device is not None:
        return subprocess.run(command, input=device, env=env, capture_output=True, timeout=30)
    if args.compact or args.typeset or args.preview:
        options = ["-n" if args.compact else "-t", page.suffix[1:], "--", page.stem]
    else:
        options = ["-N", "-man", page]
    output = subprocess.run(
        [*command, *options], env=env, stdin=subprocess.DEVNULL,
        capture_output=True, timeout=30,
    )
    if args.preview and not output.returncode:
        html = subprocess.run(converter, input=output.stdout, env=env, capture_output=True, timeout=30)
        html.stderr = output.stderr + html.stderr
        return html
    return output


def difference(a, b):
    left = a.split(b"\n")
    right = b.split(b"\n")
    for n, (x, y) in enumerate(zip(left, right), 1):
        if x != y:
            return f"line {n} expected {x!r}, got {y!r}"
    return f"expected {len(a)} bytes, got {len(b)}"


parser = argparse.ArgumentParser(description=__doc__)
mode = parser.add_mutually_exclusive_group()
mode.add_argument("--html", action="store_true", help="compare troff2html on identical reference man -t streams")
mode.add_argument("--typeset", action="store_true", help="compare man -t device output")
mode.add_argument("--preview", action="store_true", help="compare the complete man -t | troff2html pipeline")
mode.add_argument("--compact", action="store_true", help="compare man -n lookup and formatting by section")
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
tool = "troff2html" if args.html else "man" if args.compact or args.typeset or args.preview else "troff"
for page in pages:
    device = None
    if args.html:
        source = subprocess.run(
            [root / "bin" / "man", "-t", page.suffix[1:], "--", page.stem],
            env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=30,
        )
        if source.returncode:
            print(page.name, "reference man -t returned", source.returncode)
            skipped += 1
            continue
        device = source.stdout
    want = render([root / "bin" / tool], page, device, [root / "bin" / "troff2html"])
    actual = render([nine, tool], page, device, [nine, "troff2html"])
    direct = render([nine.with_name(tool)], page, device, [nine.with_name("troff2html")])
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
