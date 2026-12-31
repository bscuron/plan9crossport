"""Exercise Mail in private Xvfb and upas/fs instances with fabricated messages."""
from pathlib import Path
import hashlib
import runpy
import select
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

    def test_quote():
        start("9", "Mail")
        wait_for(lambda: "Mail/mbox/" in read("index"), "mailbox startup")
        wait_for(lambda: read("2/body").startswith("2/"), "message listing")
        time.sleep(.2)
        shot = screen.snapshot("listing")
        top = max(y for y in range(22, 600) if shot.color(775, y) == "ffffea"
                  and shot.color(775, y-1) != "ffffea")
        screen.click(3, 21, top + 6)
        wait_for(lambda: "Mail/mbox/2/" in read("index"), "message open")
        wait_for(lambda: "sample 2" in read("3/body"), "message body")
        check("From: joe@example.invalid\n" in read("3/body"), "display name leaked")
        check("To: test@example.invalid, next@example.invalid\nCC: copy@example.invalid\n"
              in read("3/body"), "quoted addresses or comments")
        # Write appends rawunix and a newline to an existing mailbox.
        stored = cwd / "stored"
        stored.write_bytes(b"")
        sp.run([bin_dir / "9p", "write", "acme/3/tag"], input=b" Write ",
               env=env, cwd=cwd, check=True, timeout=4)
        time.sleep(.25)
        shot = screen.snapshot("write")
        tags = [y for y in range(22, 600) if shot.color(775, y) == "eaffff"
                and shot.color(775, y-1) != "eaffff"]
        screen.click(2, 16 + (read("3/tag").index("Write") + 2)*9, tags[2]+7)
        wait_for(lambda: "[wrote]" in read("2/body"), "Write did not mark the menu")
        inbox = (cwd / "inbox").read_bytes()
        check(stored.read_bytes() == inbox[inbox.index(b"From joe", 1):] + b"\n",
              "incorrect Write content")
        pos = read("3/body").index("sample")
        for leaf, data in (("addr", f"#{pos},#{pos+6}".encode()), ("ctl", b"dot=addr\nshow\n")):
            sp.run([bin_dir / "9p", "write", "acme/3/" + leaf],
                   input=data, cwd=cwd, env=env, check=True, timeout=4)
        for n in (1, 2):
            time.sleep(.25)
            shot = screen.snapshot("quote-" + str(n))
            tags = [y for y in range(22, 600) if shot.color(775, y) == "eaffff"
                    and shot.color(775, y-1) != "eaffff"]
            screen.click(2, 20 + read("3/tag").index("Q")*9, tags[2]+7)
            wait_for(lambda: "Mail/mbox/QReply1" in read("index"), "missing quoted reply")
            expected = "To: relay@example.invalid\nSubject: Re: Demo 2\n\n" + "> sample\n" * n
            wait_for(lambda: read("4/body") == expected, "quoted text or draft reuse")
        check(read("index").count("QReply") == 1, "extra draft")
        screen.drag(2, 16 + read("3/tag").index("Reply")*9, tags[2]+7, 81, 0)
        wait_for(lambda: "Mail/mbox/Replyall2" in read("index"), "Reply all")
        all_body = ("To: joe@example.invalid\nTo: test@example.invalid, next@example.invalid\n"
                    "CC: copy@example.invalid\nSubject: Re: Demo 2\nInclude: Mail/mbox/2/raw\n\n")
        wait_for(lambda: read("5/body") == all_body, "Reply all included the relay or lost recipients")
        print("Mail selected text quote, draft reuse and Reply all passed")

    def test_multi():
        start("9", "Mail")
        wait_for(lambda: "Mail/mbox/" in read("index"), "mailbox startup")
        wait_for(lambda: "Demo 1" in read("2/body"), "message listing")
        for leaf, data in (("addr", b","), ("ctl", b"dot=addr\nshow\n")):
            sp.run([bin_dir / "9p", "write", "acme/2/" + leaf],
                   input=data, cwd=cwd, env=env, check=True, timeout=4)
        time.sleep(.25)
        shot = screen.snapshot("multi")
        y = next(y for y in range(22, 600) if shot.color(25, y) == "eeee9e")
        screen.click(3, 25, y + 6)
        wait_for(lambda: all(f"Mail/mbox/{i}/" in read("index") for i in (1, 2)),
                 "B3 did not open all selected messages")
        check(read("index").count("Mail/mbox/") == 3, "duplicate message windows")
        print("Mail multiline message look passed")

    def test_named():
        stored = cwd / "stored"
        stored.write_bytes((cwd / "inbox").read_bytes().replace(b"Demo", b"Saved"))

        def rootctl(data):
            sp.run([bin_dir / "9p", "write", "mail/ctl"], input=data,
                   env=env, cwd=cwd, timeout=5, check=True)

        def subject(name):
            return sp.run([bin_dir / "9p", "read", f"mail/{name}/1/subject"],
                          env=env, cwd=cwd, timeout=5, stdout=sp.PIPE,
                          stderr=sp.DEVNULL).stdout

        def mailbox(name, *args):
            mail = start("9", "Mail", *args)
            wait_for(lambda: f"Mail/{name}/" in read("index"), "missing named mailbox")
            row = next(line for line in read("index").splitlines() if f"Mail/{name}/" in line)
            ident = row.split()[0]
            wait_for(lambda: "Saved 2" in read(ident + "/body"), "wrong mailbox contents")
            check(subject(name) == b"Saved 1", "wrong alias")
            if name == "reused":
                # The retained root control belongs to the old store.
                # Its cleanup must not close the new store with that name.
                rootctl(b"close reused")
                rootctl(b"open 'user''s mail' reused")
            shot = screen.snapshot("named-" + name)
            tags = [y for y in range(22, 600) if shot.color(775, y) == "eaffff"
                    and shot.color(775, y-1) != "eaffff"]
            screen.click(2, 16 + (read(ident + "/tag").index("Del") + 1)*9, tags[1]+7)
            check(mail.wait(timeout=5) == 0, "named mailbox did not close")

        rootctl(b"open stored")
        mailbox("stored", "stored")
        check(subject("stored") == b"Saved 1", "Mail closed shared store")
        rootctl(b"close stored")
        stored = stored.rename(cwd / "user's mail")
        mailbox("archive", str(stored), "archive")
        check(not subject("archive"), "Mail left its private alias open")
        mailbox("mbox-0", str(stored), "mbox")
        check(subject("mbox") == b"Demo 1", "Mail replaced existing name")
        check(not subject("mbox-0"), "Mail left collision alias open")
        mailbox("reused", str(stored), "reused")
        check(subject("reused") == b"Saved 1", "Mail closed replacement store")
        rootctl(b"close reused")
        print("Mail named store, path, alias, name collision and replacement passed")

    def test_watcher():
        (cwd / "rules").write_text("plumb to seemail\n")
        start("plumber", "-f", "-p", "rules")
        wait_for((Path(env["NAMESPACE"]) / "plumb").is_socket, "private plumber")
        start("upas/fs", "-p", "-S", "silent", "-f", "inbox")
        wait_for((Path(env["NAMESPACE"]) / "silent").is_socket, "non-polling mailbox")
        mail = start("9", "Mail")
        wait_for(lambda: "Mail/mbox/" in read("index"), "missing mailbox")
        wait_for(lambda: read("2/body").startswith("2/"), "mailbox startup")
        reader = sp.Popen([bin_dir / "9p", "read", "plumb/seemail"], env=env,
                          cwd=cwd, stdout=sp.PIPE)
        processes.append(reader)
        first = (cwd / "inbox").read_bytes()
        second = first[first.index(b"From joe", 1):]
        added = second.replace(b"Demo 2", b"Demo 3").replace(b"sample 2", b"sample 3")
        with (cwd / "inbox").open("ab") as inbox:
            inbox.write(added)

        def notice(kind, number, raw):
            check(select.select([reader.stdout], [], [], 22)[0], f"no {kind} notice")
            frame = reader.stdout.read1(4096).decode()
            attrs = ("filetype=mail sender=joe@example.invalid "
                     f"length={len(raw)} mailtype={kind} date='Mon Jan 02 01:02:03 UTC 2006' "
                     f"digest={hashlib.sha1(raw).hexdigest()}")
            check(frame == f"mailfs\nseemail\n/mail/fs\ntext\n{attrs}\n15\n/mail/fs/mbox/{number}",
                  f"unexpected notification {frame!r}")

        notice("new", 3, added)
        wait_for(lambda: read("2/body").startswith("3/"), "new message did not reach Mail")
        quiet = sp.check_output([bin_dir / "9p", "ls", "silent/mbox"], cwd=cwd, env=env)
        check(b"3" not in quiet, "-p did not disable polling")
        sp.run([bin_dir / "9p", "write", "mail/ctl"], cwd=cwd, env=env,
               input=b"delete mbox 2", timeout=4, check=True)
        notice("delete", 2, second)
        wait_for(lambda: "2/" not in read("2/body"), "deletion did not reach Mail")
        check((cwd / "inbox").read_bytes() == first[:-len(second)] + added,
              "unrelated messages changed")
        check(mail.poll() is None, "Mail exited")
        print("Automatic private delivery, removal and disabled polling passed")

    def test_plumbing():
        (cwd / "rules").write_text("plumb to seemail\nplumb to showmail\nplumb to sendmail\nplumb to image\n")
        start("plumber", "-f", "-p", "rules")
        wait_for((Path(env["NAMESPACE"]) / "plumb").is_socket, "private plumber")
        env.pop("PLAN9_MAIL_MARSHAL", None)
        mail = start("9", "Mail")
        wait_for(lambda: "Mail/mbox/" in read("index"), "missing mailbox")
        wait_for(lambda: read("2/body").startswith("2/"), "mailbox startup")
        original = (cwd / "inbox").read_bytes()
        mixed = (b"From joe Mon Jan 02 01:02:03 UTC 2006\n"
                 b"From: New User <joe@example.invalid>\nTo: test@example.invalid\n"
                 b"Subject: Demo 3\nContent-Type: multipart/mixed; boundary=m\n\n"
                 b"--m\nContent-Type: text/plain\n\nHello\n\n"
                 b"--m\nContent-Type: image/png; name=demo.png\n"
                 b"Content-Transfer-Encoding: base64\n\nYWJj\n--m--\n")
        with (cwd / "inbox").open("ab") as inbox:
            inbox.write(mixed)

        def plumb(port, data, attrs=""):
            args = [bin_dir / "plumb", "-d", port]
            if attrs:
                args.extend(["-a", attrs])
            sp.run([*args, data], cwd=cwd, env=env, timeout=4, check=True)

        digest = hashlib.sha1(mixed).hexdigest()
        plumb("seemail", "Mail/mbox/3", "mailtype=new digest=" + digest)
        wait_for(lambda: read("2/body").startswith("3/"), "seemail did not refresh menu")
        plumb("showmail", "Mail/other/1")
        plumb("showmail", "Mail/mbox/2", "digest=bogus")
        plumb("showmail", "Mail/mbox/3", "digest=" + digest)
        wait_for(lambda: "Mail/mbox/3/" in read("index"), "showmail did not open")
        body = ("From: joe@example.invalid\nDate: Mon Jan 02 01:02:03 UTC 2006\n"
                "To: test@example.invalid\nSubject: Demo 3\n\n\nHello\n"
                "\n===> 2/ (image/png) []\n\t9p read mail/mbox/3/2/body > "
                f"{cwd}/demo.png\n")
        wait_for(lambda: read("3/body") == body, "unexpected multipart rendering")
        check(sp.check_output([bin_dir / "9p", "read", "mail/mbox/3/2/body"],
                              cwd=cwd, env=env, timeout=4) == b"abc", "attachment decoding")
        check(not (cwd / "demo.png").exists(), "Mail wrote an attachment without interaction")
        # The image port has only this passive receiver and no viewer.
        receiver = sp.Popen([bin_dir / "9p", "read", "plumb/image"], env=env,
                            cwd=cwd, stdout=sp.PIPE)
        processes.append(receiver)

        def receive_image():
            check(select.select([receiver.stdout], [], [], 4)[0], "image port timed out")
            return receiver.stdout.read1(4096)

        wait_for(lambda: sp.run([bin_dir / "plumb", "-d", "image", "ready"],
                                cwd=cwd, env=env, timeout=4,
                                stderr=sp.DEVNULL).returncode == 0, "image receiver startup")
        check(receive_image().endswith(b"\n5\nready"), "wrong image port")
        plumb("showmail", "Mail/mbox/3/2")
        expected_image = b"Mail\nimage\n\ntext\n\n22\nMail/mbox/3/2/body.png"
        check(receive_image() == expected_image, "incorrect attachment viewer request")
        # Button 3 on the selected 9P path uses the same local viewer.
        part = "mail/mbox/3/2/body"
        pos = body.index(part)
        for leaf, value in (("addr", f"#{pos},#{pos+len(part)}"), ("ctl", "dot=addr\nshow\n")):
            sp.run([bin_dir / "9p", "write", "acme/3/" + leaf], input=value.encode(),
                   cwd=cwd, env=env, check=True, timeout=4)
        time.sleep(.25)
        shot = screen.snapshot("part")
        points = [(x, y) for y in range(599, 100, -1) for x in range(130, 350, 5)
                  if shot.color(x, y) == "eeee9e"]
        check(points, "selected attachment path missing")
        x, y = points[0]
        screen.click(3, x+3, y-6)
        check(receive_image() == expected_image, "button 3 did not request image")
        plumb("showmail", "Mail/mbox/3")
        plumb("sendmail", "test@example.invalid", "Subject=Sample")
        wait_for(lambda: "Mail/mbox/Mail1" in read("index"), "missing draft")
        wait_for(lambda: read("4/body") == "test@example.invalid\nSubject: Sample\n\n\n",
                 "incorrect unsent draft")
        check(read("index").count("Mail/mbox/3/") == 1, "duplicate message window")
        plumb("seemail", "Mail/mbox/2", "mailtype=delete digest=bogus")
        plumb("seemail", "Mail/mbox/1", "mailtype=delete")
        wait_for(lambda: "1/" not in read("2/body"), "seemail did not remove row")
        check("2/" in read("2/body"), "stale digest removed message")
        check((cwd / "inbox").read_bytes() == original + mixed, "plumber changed mailbox")
        check(mail.poll() is None, "Mail exited")
        # Mail closes clean children first and leaves an unsaved draft
        # open until Del is explicitly repeated.
        sp.run([bin_dir / "9p", "write", "acme/4/body"], input=b"not sent\n",
               cwd=cwd, env=env, check=True, timeout=4)
        draft = read("4/body")
        time.sleep(.2)
        shot = screen.snapshot("shutdown")
        tops = [y for y in range(22, 600) if shot.color(775, y) == "ffffea"
                and shot.color(775, y-1) != "ffffea"]
        screen.click(2, 16 + (read("2/tag").index("Del") + 1) * 9, tops[1]-9)
        wait_for(lambda: "+Errors" in read("index") and "Mail/mbox/3/" not in read("index"),
                 "Del did not close the clean message or warn for the dirty draft")
        check(mail.poll() is None and read("4/body") == draft, "Del discarded unsent draft")
        sp.run([bin_dir / "9p", "write", "acme/2/ctl"], input=b"show\n",
               cwd=cwd, env=env, check=True, timeout=4)
        time.sleep(.25)
        shot = screen.snapshot("warned")
        # Acme can collapse the fixture to its tag when +Errors opens.
        tags = [y for y in range(22, 600) if shot.color(775, y) == "eaffff"
                and shot.color(775, y-1) != "eaffff"]
        screen.click(2, 16 + (read("2/tag").index("Del") + 1) * 9, tags[1]+7)
        check(mail.wait(timeout=5) == 0, "Mail did not stop its plumber subscribers")
        check("Mail/mbox/" not in read("index"), "Mail left windows open after repeated Del")
        print("Private Mail plumb notifications, multipart display and unsent draft passed")

    try:
        (cwd / "file").write_text("fixture\n")
        (cwd / "inbox").write_text("".join(
            "From joe Mon Jan 02 01:02:03 UTC 2006\n"
            "From: New User <joe@example.invalid>\nTo: test@example.invalid\n"
            f"Subject: Demo {i}\n\nsample {i}\n" for i in (1, 2)))
        if len(sys.argv) > 2 and sys.argv[2] == "quote":
            file = cwd / "inbox"
            file.write_text(file.read_text().replace(
                "New User <joe@example.invalid>\nTo: test@example.invalid",
                '"User, New" <joe@example.invalid>\nSender: relay@example.invalid\n'
                'To: "User, Other" <test@example.invalid>, next@example.invalid (other)\n'
                'Cc: copy@example.invalid'))
        if len(sys.argv) > 2 and sys.argv[2] == "multi":
            file = cwd / "inbox"
            file.write_text(file.read_text().replace("Subject: Demo", "Subject: " + "é" * 90 + "Demo"))
        start("upas/fs", "-S", "mail", "-f", "inbox")
        start("acme", "-c1", "-W", "800x600", "-f", "/mnt/font/Fixed/15/font", "file")
        for service in ("mail", "acme"):
            wait_for((Path(env["NAMESPACE"]) / service).is_socket, service)
        if len(sys.argv) > 2 and sys.argv[2] == "quote":
            test_quote()
            sys.exit(0)
        if len(sys.argv) > 2 and sys.argv[2] == "multi":
            test_multi()
            sys.exit(0)
        if len(sys.argv) > 2 and sys.argv[2] == "named":
            test_named()
            sys.exit(0)
        if len(sys.argv) > 2 and sys.argv[2] == "watch":
            test_watcher()
            sys.exit(0)
        if len(sys.argv) > 2 and sys.argv[2] == "plumb":
            test_plumbing()
            sys.exit(0)
        # Only a local recording stub can run. Never use a system mailer.
        mode = sys.argv[2] if len(sys.argv) > 2 else "record"
        check(mode in ("record", "reject", "unconfigured"), "unknown recorder mode")
        recorder = cwd / "record marshal"
        recorder.write_text('#!/bin/sh\nprintf "%s\\n" "$@" > "$HOME/args"\n'
                            'cat > "$HOME/input"\n' + ("exit 1\n" if mode == "reject" else ""))
        recorder.chmod(0o700)
        if mode != "unconfigured":
            env["PLAN9_MAIL_MARSHAL"] = str(recorder)
        archive = cwd / "outgoing"
        archive.write_bytes(b"original\n")
        mail = start("9", "Mail", "-o", str(archive))
        env.pop("PLAN9_MAIL_MARSHAL", None)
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
        # Saving adds a menu annotation but does not remove either message.
        original = (cwd / "inbox").read_bytes()
        screen.click(2, 16 + (read("3/tag").index("Save") + 2)*9, y-9)
        saved = expected.replace("2006 \n", "2006 \t[saved]\n", 1)
        wait_for(lambda: read("2/body") == saved, "Save did not annotate the mailbox")
        check((cwd / "stored").read_bytes() == original[original.index(b"From joe", 1):],
              "Save copied the wrong message")
        screen.click(2, 16 + (read("3/tag").index("Reply") + 2)*9, y-9)
        wait_for(lambda: "Mail/mbox/Reply1" in read("index"), "button 2 Reply")
        wait_for(lambda: read("4/tag") == "Mail/mbox/Reply1 Del Snarf |fmt Look Post Undo",
                 "draft tag")
        check(read("4/body") == "To: joe@example.invalid\nSubject: Re: Demo 2\n"
              "Include: Mail/mbox/2/raw\n\n", "reply body")
        check(read("4/ctl").split()[4] == "0", "draft starts clean")
        def write(leaf, data):
            sp.run([bin_dir / "9p", "write", "acme/" + leaf], input=data,
                   cwd=cwd, env=env, check=True, timeout=4)

        def bottom(name):
            time.sleep(.3)
            shot = screen.snapshot(name)
            return max(i for i in range(22, 600) if shot.color(700, i) == "ffffea"
                       and shot.color(700, i-1) != "ffffea")

        def close_window(number, name):
            y = bottom("close-" + number)
            screen.click(2, 16 + (read(number + "/tag").index("Del") + 1)*9, y-9)
            wait_for(lambda: name not in read("index"), "Del did not close " + name)

        write("4/body", b"hello offline\nFrom some line")
        draft = read("4/body")
        y = bottom("post")
        screen.click(2, 16 + (read("4/tag").index("Post") + 2)*9, y-9)
        if mode != "record":
            why = "marshal failed" if mode == "reject" else "delivery is unavailable"
            wait_for(lambda: "+Errors" in read("index"), "missing Post failure warning")
            wait_for(lambda: why in read("5/body"), "wrong Post failure warning")
            check(read("4/body") == draft and read("4/ctl").split()[4] == "1",
                  "failed Post changed the draft")
            check(read("2/body") == saved, "failed Post marked the original")
            check((cwd / "input").exists() == (mode == "reject"), "wrong recorder invocation")
            check(archive.read_bytes() == b"original\n", "failed Post wrote an archive copy")
            print("Mail Post retained the draft with helper mode", mode)
            raise SystemExit(0)
        wait_for(lambda: "Reply1-R " in read("4/tag"), "Post did not rename the draft")
        check(read("4/tag").startswith("Mail/mbox/Mail/mbox/Reply1-R "), "posted name")
        check(read("4/body") == draft and read("4/ctl").split()[4] == "0",
              "successful Post must keep a clean draft")
        check((cwd / "args").read_text().splitlines() ==
              ["-8", "-R", "Mail/mbox/2/", "-A", "Mail/mbox/2/raw"], "marshal arguments")
        check((cwd / "input").read_bytes() ==
              b"To: joe@example.invalid\nSubject: Re: Demo 2\n\nhello offline\nFrom some line\n\n", "marshal stdin")
        lines = archive.read_text().splitlines(keepends=True)
        check(lines[0] == "original\n" and lines[1].startswith("From rio "), "outgoing envelope")
        date = lines[1][len("From rio "):]
        check("".join(lines[2:]) == (
            "From: rio\nDate: " + date + "Include: Mail/mbox/2/raw\n"
            'Content-Type: text/plain; charset="UTF-8"\nContent-Transfer-Encoding: 8bit\n'
            "To: joe@example.invalid\nSubject: Re: Demo 2\n\nhello offline\n From some line\n\n"
            "=====> Include: Mail/mbox/2/raw\n\n"), "incorrect outgoing copy")
        saved = saved.replace("[saved]", "[saved]\t[replied]")
        wait_for(lambda: read("2/body") == saved, "Post did not mark the original")
        close_window("4", "Mail/mbox/Reply1")
        y = bottom("mark")
        screen.click(2, 16 + (read("3/tag").index("Delmesg") + 2)*9, y-9)
        marked = "(deleted)-" + saved
        wait_for(lambda: read("2/body") == marked and "Mail/mbox/2/" not in read("index"),
                 "Delmesg did not mark and close the message")
        check((cwd / "inbox").read_bytes() == original, "Delmesg changed disk before Put")
        y = bottom("marked")
        screen.click(3, 16 + len("(deleted)-") * 9 + 3, y+6)
        wait_for(lambda: "Mail/mbox/2/" in read("index"), "could not reopen marked message")
        wait_for(lambda: "UnDelmesg" in read("5/tag"), "missing UnDelmesg command")
        y = bottom("unmark")
        screen.click(2, 16 + (read("5/tag").index("UnDelmesg") + 2)*9, y-9)
        wait_for(lambda: read("2/body") == saved, "UnDelmesg did not reverse the mark")
        close_window("5", "Mail/mbox/2/")
        write("2/addr", b"#0,#2")
        write("2/ctl", b"dot=addr")
        y = bottom("selected")
        screen.click(2, 16 + (read("2/tag").index("Delmesg") + 2)*9, y-9)
        wait_for(lambda: read("2/body") == marked, "mailbox Delmesg ignored the selection")
        # Delivery from outside Mail must retain both the saved annotation
        # and the unsaved deletion mark when Get refreshes the menu.
        delivery = original[original.index(b"From joe", 1):]
        delivery = delivery.replace(b"Demo 2", b"Demo 3").replace(b"sample 2", b"sample 3")
        with (cwd / "inbox").open("ab") as inbox:
            inbox.write(delivery)
        write("2/tag", b"Get ")
        time.sleep(.3)
        screen.click(2, 16 + (read("2/tag").index("Get") + 1)*9, y-9)
        newest = expected[:expected.index("1/")].replace("2/", "3/").replace("Demo 2", "Demo 3")
        wait_for(lambda: read("2/body") == newest + marked, "Get lost the new message or old marks")
        check(read("2/ctl").split()[4] == "1", "Get cleared pending deletions")
        screen.click(2, 16 + (read("2/tag").index("Put") + 1)*9, y-9)
        wait_for(lambda: read("2/body") == newest + expected[expected.index("1/"):], "Put did not update menu")
        check((cwd / "inbox").read_bytes() == original[:original.index(b"From joe", 1)] + delivery,
              "Put did not preserve the other message")
        check(read("2/ctl").split()[4] == "0", "Put left the mailbox dirty")
        # A conflicting replacement of a marked message must not redirect
        # the pending action to the replacement or discard the user's marks.
        write("2/addr", b"#0,#2")
        write("2/ctl", b"dot=addr")
        screen.click(2, 16 + (read("2/tag").index("Delmesg") + 2)*9, y-9)
        wait_for(lambda: read("2/body").startswith("(deleted)-3/"), "second mark was lost")
        before = read("2/body")
        changed = (cwd / "inbox").read_bytes().replace(b"Demo 3", b"Revised")
        (cwd / "inbox").write_bytes(changed)
        screen.click(2, 16 + (read("2/tag").index("Get") + 1)*9, y-9)
        wait_for(lambda: "+Errors" in read("index"), "Get ignored an external replacement")
        wait_for(lambda: "mailbox changed outside Mail" in read("6/body"), "wrong conflict warning")
        check(read("2/body") == before, "Get discarded a conflicting mark")
        check((cwd / "inbox").read_bytes() == changed, "Get overwrote the replacement")
        check(mail.poll() is None, "mail reader exited")
        print("Mail open, Save, offline Post, Delmesg, UnDelmesg, Get and Put passed")
    finally:
        for proc in reversed(processes):
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=5)
