"""Report failed Zig commands as annotations on the native CI check."""
import subprocess
import sys


def annotation(text):
    return text.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")


if __name__ == "__main__":
    command = sys.argv[1:]
    result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    text = result.stdout.decode("utf-8", errors="replace")
    if result.returncode:
        # Preserve the initial assertion or compiler diagnostic ahead of the
        # build command and summary, which can be much longer than the error.
        diagnostic = text[:4000]
        if "tests/windows.py" in command:
            diagnostic = text[-4000:]
        print(f"::error title={annotation(' '.join(command))}::{annotation(diagnostic)}", flush=True)
    sys.stdout.buffer.write(result.stdout)
    sys.exit(result.returncode)
