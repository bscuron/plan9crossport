"""Compare upas/msgcat to the installed script on a private 9P service."""
from pathlib import Path
import os
import subprocess as sp
import sys
import tempfile
import time


def multipart(kind, parts):
    return ("multipart/" + kind + "; boundary=b\n\n" +
            "".join("--b\nContent-Type: " + part + "\n" for part in parts) + "--b--")


fixtures = [
    "text/plain\n\nplain",
    "text/html\n\n<p>hello</p><!-- cut --><b>end</b>",
    "text/html\n\n<p>a</p>\n<p>b</p>",
    "text/html\n\n<!--gone-->onlytext",
    "application/pdf\n\ntest",
    multipart("alternative", ["text/plain\n\nhello"]),
    multipart("related", ["text/html\n\n<p>alternative</p>", "text/plain\n\nhello"]),
    multipart("related", ["text/html\n\n<p>alternative</p>"]),
    multipart("mixed", ["text/plain\n\nhello", "application/pdf\n\ntest"]),
]
reference = Path(os.environ["PLAN9"]).resolve() / "bin"
ported = Path(sys.argv[1]).resolve() / "bin"
with tempfile.TemporaryDirectory(prefix="msgcat-", dir="/tmp") as root:
    cwd = Path(root)
    # The installed rc script puts its scratch file under /tmp/$USER.
    env = dict(HOME=root, home=root, NAMESPACE=root, USER=cwd.name + "/scratch",
               PLAN9=str(reference.parent), PATH=str(reference) + ":" + os.environ["PATH"])
    (cwd / "inbox").write_text("".join(
        "From local Thu Jan 01 01:02:03 UTC 2006\nSubject: Demo\nContent-Type: " + body + "\n"
        for body in fixtures))
    server = sp.Popen([ported / "upas/fs", "-p", "-S", "mail", "-f", "inbox"], env=env, cwd=cwd)
    try:
        for _ in range(100):
            if (cwd / "mail").is_socket():
                break
            time.sleep(.05)
        else:
            raise RuntimeError("private mailbox service failed to start")
        for i in range(1, len(fixtures) + 1):
            path = "mail/mbox/" + str(i)
            expected, actual = (sp.check_output([base / "upas/msgcat", path],
                                                env=env, cwd=cwd, timeout=20)
                                for base in (reference, ported))
            if actual != expected:
                raise AssertionError((path, expected, actual))
        print(f"{len(fixtures)} private 9P msgcat cases matched installed plan9port")
    finally:
        server.terminate()
        server.wait(timeout=5)
