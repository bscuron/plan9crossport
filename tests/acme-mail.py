"""Exercise Mail in private Xvfb and upas/fs instances with fabricated messages."""
from pathlib import Path
import runpy
import subprocess as sp
import sys
import time

fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))
root = Path(sys.argv[1]).resolve()
bin_dir = root / "bin"
check = fixture["check"]


def wait_for(test, description):
    for _ in range(100):
        if test():
            return
        time.sleep(.05)
    raise RuntimeError(description)


with fixture["private_display"](root) as (screen, env, cwd):
    env["PLAN9_DISPLAY"] = "x11"
    processes = []

    def start(*args):
        proc = sp.Popen([bin_dir / args[0], *args[1:]], env=env, cwd=cwd, stdin=sp.DEVNULL)
        processes.append(proc)
        return proc

    def read(leaf):
        return sp.check_output([bin_dir / "9p", "read", "acme/" + leaf],
                               cwd=cwd, env=env, timeout=4).decode()

    try:
        (cwd / "file").write_text("fixture\n")
        (cwd / "inbox").write_text("".join(
            "From joe Mon Jan 02 01:02:03 UTC 2006\n"
            "From: New User <joe@example.invalid>\nTo: test@example.invalid\n"
            f"Subject: Demo {i}\n\nsample {i}\n" for i in (1, 2)))
        start("upas/fs", "-S", "mail", "-f", "inbox")
        start("acme", "-c1", "-W", "800x600", "-f", "/mnt/font/Fixed/15/font", "file")
        for service in ("mail", "acme"):
            wait_for((Path(env["NAMESPACE"]) / service).is_socket, service)
        mail = start("9", "Mail")
        wait_for(lambda: "Mail/mbox/" in read("index"), "missing mailbox")
        expected = "".join(f"{i}/\tNew User <joe@example.invalid>\tMon 02 Jan 2006 \n\tDemo {i}\n"
                           for i in (2, 1))
        wait_for(lambda: read("2/body") == expected, "unexpected message order or formatting")
        wait_for(lambda: read("2/tag") == "Mail/mbox/ Del Snarf | Look Put Mail Delmesg ", "mailbox tag")
        time.sleep(.3)
        shot = screen.snapshot("mail")
        y = max(i for i in range(22, 600) if shot.color(560, i) == "ffffea"
                and shot.color(560, i-1) != "ffffea")
        screen.click(3, 20, y+6)
        wait_for(lambda: "Mail/mbox/2/" in read("index"), "button 3 message open")
        wait_for(lambda: read("3/tag") == "Mail/mbox/2/ Del Snarf | Look Q Reply all Delmesg Save ", "message tag")
        wait_for(lambda: read("3/body") == "From: joe@example.invalid\nDate: Mon Jan 02 01:02:03 UTC 2006\n"
              "To: test@example.invalid\nSubject: Demo 2\n\nsample 2\n", "message body")
        time.sleep(.3)
        shot = screen.snapshot("reply")
        y = max(i for i in range(22, 600) if shot.color(560, i) == "ffffea"
                and shot.color(560, i-1) != "ffffea")
        screen.click(2, 16 + (read("3/tag").index("Reply") + 2)*9, y-9)
        wait_for(lambda: "Mail/mbox/Reply1" in read("index"), "button 2 Reply")
        wait_for(lambda: read("4/tag") == "Mail/mbox/Reply1 Del Snarf |fmt Look Post Undo",
                 "draft tag")
        check(read("4/body") == "To: joe@example.invalid\nSubject: Re: Demo 2\n"
              "Include: Mail/mbox/2/raw\n\n", "reply body")
        check(read("4/ctl").split()[4] == "0", "draft starts clean")
        check(mail.poll() is None, "mail reader exited")
        print("Mail mailbox, button 3 message and button 2 reply match the plan9port fixture")
    finally:
        for proc in reversed(processes):
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=5)
