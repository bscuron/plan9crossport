"""Shared reference fixtures for direct commands and the 9 launcher."""
import importlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile

COMMANDS = ("ascii", "cal", "cmp", "col", "comm", "fmt", "freq", "getflags", "pbd", "read",
            "split", "strings", "sum", "tr", "unicode", "uniq", "unutf", "xd")


def exercise(prefix, runner, environment, cwd, windows, names=COMMANDS, reference=False):
    ext = ".exe" if windows else ""
    count = 0
    for name in names:
        print(f"Checking {name}", flush=True)
        module = importlib.import_module("port_" + name)
        direct = str(prefix / "bin" / (name + ext))
        commands = [[direct]]
        if not reference:
            commands.append([str(prefix / "bin" / ("9" + ext)), name])

        def check(args, stdin, stdout, status=0, stderr=b"", *, files=None, env=None, directory=None,
                  expected_files=None):
            nonlocal count
            variables = environment.copy()
            for key, value in (env or {}).items():
                if value is None:
                    variables.pop(key, None)
                else:
                    variables[key] = value
            for command in commands:
                with tempfile.TemporaryDirectory(dir=cwd) as tmp:
                    work = Path(tmp)
                    if directory is not None:
                        work /= directory
                        work.mkdir(parents=True)
                    for path, data in (files or {}).items():
                        (work / path).write_bytes(data)
                    proc = subprocess.run([*runner, *command, *args], cwd=work, input=stdin,
                                          capture_output=True, timeout=30, env=variables)
                    diagnostic = proc.stderr
                    if len(command) == 1:
                        # Wine converts the Unix executable name to a DOS path.
                        executable = ("Z:" + direct.replace("/", "\\")) if runner else direct
                        diagnostic = diagnostic.replace(os.fsencode(executable), name.encode())
                    for label, got, want in (("status", proc.returncode, status), ("stdout", proc.stdout, stdout),
                                             ("stderr", diagnostic, stderr)):
                        if got != want:
                            raise AssertionError(f"{command} {args!r} {label}: got {repr(got)[:500]}, "
                                                 f"expected {repr(want)[:500]}")
                    if expected_files is not None:
                        actual = {p.relative_to(work).as_posix(): p.read_bytes()
                                  for p in work.rglob("*") if p.is_file()}
                        if actual.keys() != expected_files.keys():
                            raise AssertionError(f"{command} {args!r} files: got {sorted(actual)}, "
                                                 f"expected {sorted(expected_files)}")
                        for path, data in expected_files.items():
                            if actual[path] != data:
                                raise AssertionError(f"{command} {args!r} {path}: got {repr(actual[path])[:500]}, "
                                                     f"expected {repr(data)[:500]}")
                    count += 1

        module.exercise(check)
        # OpenBSD exposes even closed descriptors as /dev/fd entries.
        # Opening one must report EBADF instead of aborting inside openat.
        if not windows and sys.platform.startswith("openbsd"):
            diagnostics = {
                "fmt": b"fmt: can't open /dev/fd/9: Bad file descriptor\n",
                "split": b"split: can't open /dev/fd/9: Bad file descriptor\n",
                "sum": b"sum: /dev/fd/9: Bad file descriptor\n",
                "xd": b"xd: can't open /dev/fd/9\n",
            }
            if name in diagnostics:
                check(["/dev/fd/9"], b"", b"", 1, diagnostics[name])
        if not windows and hasattr(module, "exercise_posix"):
            for command in commands:
                module.exercise_posix(command)
    return count


if __name__ == "__main__":
    import argparse
    sys.dont_write_bytecode = True
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("prefix", type=Path)
    parser.add_argument("commands", nargs="*")
    parser.add_argument("--reference", action="store_true", help="exercise only the original executables")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        total = exercise(args.prefix.resolve(), [], os.environ, Path(tmp), os.name == "nt",
                         args.commands or COMMANDS, args.reference)
    print(f"{total} checks passed")
