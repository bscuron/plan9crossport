"""Report failed Zig commands as annotations on the native CI check."""
import subprocess
import sys


def annotation(text):
    return text.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")


def diagnostic(command, text):
    if "tests/windows.py" in command:
        return text[-4000:]
    if "test" in command and len(text) > 4000:
        # A single stack trace can fill the annotation. Put the test names
        # first, with any timeouts ahead of the other failures.
        errors = [line for line in text.splitlines() if line.startswith("error: '")]
        if errors:
            errors.sort(key=lambda line: "timed out after" not in line)
            text = "\n".join(errors) + "\n\n" + text
    return text[:4000]


if __name__ == "__main__":
    command = sys.argv[1:]
    result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    text = result.stdout.decode("utf-8", errors="replace")
    if result.returncode:
        print(f"::error title={annotation(' '.join(command))}::{annotation(diagnostic(command, text))}", flush=True)
    sys.stdout.buffer.write(result.stdout)
    sys.exit(result.returncode)
