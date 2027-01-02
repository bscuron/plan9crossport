"""Shared reference fixtures for direct commands and the 9 launcher."""
import importlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile

COMMANDS = ("cal", "col", "comm", "freq", "pbd", "tr", "unicode", "uniq", "unutf")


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

        def check(args, stdin, stdout, status=0, stderr=b"", *, files=None, env=None, directory=None):
            nonlocal count
            for command in commands:
                with tempfile.TemporaryDirectory(dir=cwd) as tmp:
                    work = Path(tmp)
                    if directory is not None:
                        work /= directory
                        work.mkdir(parents=True)
                    for path, data in (files or {}).items():
                        (work / path).write_bytes(data)
                    proc = subprocess.run([*runner, *command, *args], cwd=work, input=stdin,
                                          capture_output=True, timeout=30, env={**environment, **(env or {})})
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
                    count += 1

        module.exercise(check)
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
