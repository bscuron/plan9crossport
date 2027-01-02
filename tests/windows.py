"""Run the same fixtures on native Windows, Wine, or a native Unix control."""
import argparse
import hashlib
import os
import re
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import tarfile
import zipfile


def dwarf_fixture(order, name=b"Box", pe=False):
    # Small ELF32 with a struct Box containing a signed 4-byte member x.
    abbrev = bytes.fromhex(
        "01 11 01 00 00 "  # compilation unit
        "02 24 00 0b 0b 3e 0b 00 00 "  # base type, size and encoding
        "03 13 01 03 08 0b 0b 00 00 "  # structure
        "04 0d 00 03 08 49 11 38 0b 00 00 00")  # member
    entries = b"\x01\x02\x04\x05\x03" + name + b"\0\x04\x04x\0\x0c\0\0\0"
    info = struct.pack(order + "IHIB", 7 + len(entries), 4, 0, 4) + entries
    if pe:
        # Minimal PE32+ section table. Names reference the COFF string table.
        image = bytearray(1536)
        image[:2] = b"MZ"
        struct.pack_into("<I", image, 60, 64)
        struct.pack_into("<4sHHIIIHHH", image, 64, b"PE\0\0", 0x8664, 2, 0,
                         len(image), 0, 240, 2, 0x20b)
        strings = bytearray(4)
        for i, (key, payload) in enumerate([(b".debug_info", info), (b".debug_abbrev", abbrev)]):
            offset = (i + 1) * 512
            struct.pack_into("<8sIIII", image, 328 + 40 * i, f"/{len(strings)}".encode(),
                             len(payload), 4096 * (i + 1), 512, offset)
            strings += key + b"\0"
            image[offset:offset + len(payload)] = payload
        struct.pack_into("<I", strings, 0, len(strings))
        return image + strings
    return elf_fixture(order, b".debug_info", info, b".debug_abbrev", abbrev)


def stabs_fixture(order):
    strings = b"\0"
    records = b""
    for tag, text in [(128, b"int:t(0,1)=r(0,1);-2147483648;2147483647;"),
                      (128, b"Pt:T(0,2)=s8x:(0,1),0,32;\\"),
                      (128, b"y:(0,1),32,32;;"), (32, b"pt:G(0,2)")]:
        records += struct.pack(order + "IBBHI", len(strings), tag, 0, 0, 0)
        strings += text + b"\0"
    return elf_fixture(order, b".stab", records, b".stabstr", strings)


def elf_fixture(order, first, data1, second, data2):
    names = b"\0.shstrtab\0" + first + b"\0" + second + b"\0"
    ident = b"\x7fELF\x01" + bytes([1 if order == "<" else 2, 1]) + bytes(9)
    header = ident + struct.pack(order + "HHIIIIIHHHHHH", 1, 3, 1, 0, 0, 52, 0, 52, 0, 0, 40, 4, 1)
    sections = bytes(40)
    data = b""
    for name, kind, payload in [(b".shstrtab", 3, names), (first, 1, data1),
                                (second, 1, data2)]:
        sections += struct.pack(order + "10I", names.index(name), kind, 0, 0,
                                52 + 160 + len(data), len(payload), 0, 0, 1, 0)
        data += payload
    return header + sections + data


def exercise(prefix, runner, env, cwd, windows, desktop):
    ext = ".exe" if windows else ""
    nine = prefix / "bin" / ("9" + ext)
    if not nine.is_file():
        raise FileNotFoundError(nine)
    env.pop("PLAN9_DISPLAY", None)
    env.pop("PLAN9", None)
    env.pop("NAMESPACE", None)
    env.pop("DEVDRAW", None)
    checks = 0

    def run(executable, args, data=b"", status=0, output=b"", *, variables=None):
        nonlocal checks
        print(executable.name, *(a if len(a) <= 120 else a[:117] + "..." for a in args), flush=True)
        working = prefix / "bin" if args[:1] == ["time"] or executable.name in ("rio-test.exe", "rio-term.exe", "window-test.exe") else cwd
        result = subprocess.run([*runner, str(executable), *args], cwd=working, env=env if variables is None else variables,
                                input=data, capture_output=True, timeout=90)
        if result.returncode != status or (output is not None and result.stdout != output):
            raise RuntimeError(
                f"{executable.name} {args!r}: expected exit {status}, got {result.returncode}, "
                f"stdout {result.stdout[:200]!r}, stderr {result.stderr[:2400]!r}")
        checks += 1
        return result

    sliced = cwd / "sliced.arenas"
    prefix_guard = b"P" * 8192
    suffix_guard = b"S" * 1024
    sliced.write_bytes(prefix_guard + bytes(3 * 1024 * 1024) + suffix_guard)
    part = sliced.name + ":8k-3080k"
    before = sliced.read_bytes()
    for args, expected_status, expected_error in [
        (["venti/fmtarenas", "-b128K", "bad", part], 1, b"block size too large, max 65536\n"),
        (["venti/fmtisect", "-b08", "bad", part], 0, b"usage: fmtisect [-1Z] [-b blocksize] name file\n"),
        (["venti/fmtbloom", "-N2", "-n100", part], 0, b"usage: fmtbloom [-n nblocks | -N nhash] [-s size] file\n"),
        (["venti/fmtindex", "-x"], 0, b"usage: fmtindex [-a] venti.conf\n"),
    ]:
        result = run(nine, args, status=expected_status)
        if result.stderr != expected_error or sliced.read_bytes() != before:
            raise RuntimeError(f"Unexpected formatter result for {args!r}: {result.stderr!r}")
    run(nine, ["venti/fmtarenas", "-4Ddisk", "-a1M", "-b010K", "check", part])
    run(nine, ["venti/checkarenas", "-a", part])
    raw_part = sliced.read_bytes()
    if not raw_part.startswith(prefix_guard) or not raw_part.endswith(suffix_guard):
        raise RuntimeError("Venti wrote outside the selected arena partition")

    left = cwd / "left.arenas"
    right = cwd / "right.arenas"
    with left.open("wb") as f:
        f.truncate(3 * 1024 * 1024)
    run(nine, ["venti/fmtarenas", "-a1M", "check", left.name])
    config = b"arenas left.arenas\n"
    (cwd / "config").write_bytes(config + b"\0end")
    run(nine, ["venti/readifile", "config"], output=config + b"\0end")
    run(nine, ["venti/conf", "-w", left.name], config)
    run(nine, ["venti/readifile", left.name], output=config)
    run(nine, ["venti/readifile", left.name + ":248k-256k"],
        output=(b"venti config\n" + config).ljust(8192, b"\0"))
    shutil.copyfile(left, right)
    with right.open("r+b") as f:
        # First arena starts after the partition header and table.
        f.seek(794624 + 8192)
        f.write(b"Z")
    run(nine, ["venti/cmparenas", left.name, right.name, "check1"])
    delta = run(nine, ["venti/cmparenas", "-b8K", left.name, right.name, "check0"], output=None)
    if not delta.stdout.startswith(b"mismatch at 2000\n2000  00 ") or b"\n      5a " not in delta.stdout:
        raise RuntimeError(f"unexpected arena difference {delta.stdout[:200]!r}")

    # A valid seal can cover obsolete extension bytes. Resealing
    # should canonicalize only the named arena's trailer.
    data = bytearray(left.read_bytes())
    start = 794624
    end = start + 1048576
    seal = end - 8192 + 108
    data[seal:seal + 2] = b"\x01\x01"
    data[end - 20:end] = hashlib.sha1(data[start:end]).digest()
    right.write_bytes(data)
    run(nine, ["venti/reseal", right.name, "check0"])
    data[seal + 1] = 0
    data[end - 20:end] = bytes(20)
    data[end - 20:end] = hashlib.sha1(data[start:end]).digest()
    if right.read_bytes() != data:
        raise RuntimeError("unexpected Venti trailer or neighboring arena change")
    verified = run(nine, ["venti/verifyarena", "-v", right.name, "check0"])
    if b"check0: verified score" not in verified.stderr:
        raise RuntimeError(f"missing Venti verification {verified.stderr!r}")
    data[end - 1] ^= 1
    right.write_bytes(data)
    mismatch = run(nine, ["venti/verifyarena", right.name, "check0", "missing"])
    if b"check0: mismatch checksum" not in mismatch.stderr or b"missing: did not find arena" not in mismatch.stderr:
        raise RuntimeError(f"missing Venti diagnostics {mismatch.stderr!r}")

    run(nine, ["upas/unvf"], b"Content-Transfer-Encoding: base64\n\nAAEC\nZg==\n--end\n", output=b"\0\1\2f")
    run(nine, ["upas/unvf"], b"Content-Transfer-Encoding: quoted-printable\n\nA=3D=\nB=0a=\n", output=b"A=\nB\n")
    (cwd / "addresses").write_bytes(b"User@Sub.Ex.Org user@ex.org\n")
    rules = cwd / "address-rules"
    rules.write_bytes(b"!=blocked\n")
    run(nine, ["upas/list", "check", rules.name, "addresses"], status=1)
    run(nine, ["upas/list", "add", rules.name, "addresses"])
    if rules.read_bytes() != b"!=blocked\n~user@(.*\\.)?ex\\.org\tuser@sub.ex.org\n":
        raise RuntimeError("upas/list did not preserve existing rules and collapse domains")
    run(nine, ["upas/list", "check", rules.name, "addresses"])
    daily = run(nine, ["upas/token", "sample"], output=None).stdout
    if len(daily) != 5:
        raise RuntimeError("expected five-byte Upas token")
    (cwd / "token-msg").write_bytes(b"Subject: " + daily + b"\n")
    run(nine, ["upas/token", "sample", "token-msg"])
    box = cwd / "test-mbox"
    box.write_bytes(b"existing\n")
    run(nine, ["upas/deliver", "local", "addresses", box.name], b"sample\n")
    message = box.read_bytes()
    if not message.startswith(b"existing\nFrom User@Sub.Ex.Org ") or not message.endswith(b"\nsample\n\n"):
        raise RuntimeError(f"unexpected mbox append {message!r}")

    # Match the rc code printed by getflags and the usage line assembled
    # from the same environment. Keep these variables local to the probes.
    flags = dict(env, flagfmt="a,λ,o name,r from to", args="file...")
    flags["0"] = "dir/π"
    for cmd in ([nine, "usage"], [prefix / "bin" / ("usage" + ext)]):
        usage = run(cmd[0], [*cmd[1:], "ignored"], status=1, variables=flags)
        if usage.stderr != "usage: π [-aλ] [-o name] [-r from to] file...\n".encode():
            raise RuntimeError(f"unexpected usage message: {usage.stderr!r}")
    for cmd in ([nine, "getflags"], [prefix / "bin" / ("getflags" + ext)]):
        run(cmd[0], [*cmd[1:], "-aλoout", "-r", "a'b", "x y", "--", "-a"], variables=flags,
            output=("flaga=()\nflagλ=()\nflago=()\nflagr=()\nflaga=1\nflagλ=1\n"
                    "flago=(out)\nflagr=('a''b' 'x y')\n*=(-a)\nstatus=''\n").encode())
        missing = run(cmd[0], [*cmd[1:], "-r", "one"], variables=flags)
        if missing.stderr != b"status=usage\n":
            raise RuntimeError(f"unexpected getflags error: {missing.stderr!r}")

    section = b"-----BEGIN TEST DATA-----\nYQBiY2Q=\n-----END TEST DATA-----\n"
    run(nine, ["pemencode", "TEST DATA"], b"a\0bcd", output=section)
    run(nine, ["pemdecode", "TEST DATA"], section, output=b"a\0bcd")
    run(nine, ["pemdecode", "MISSING"], section, status=1)
    run(nine, ["pemencode", "T"], b"abcd", output=b"-----BEGIN T-----\nYWJj\n-----END T-----\n")
    run(nine, ["rio", "-version"])
    for order in ("<", ">"):
        (cwd / "box.o").write_bytes(dwarf_fixture(order))
        definitions = run(nine, ["acidtypes", "box.o"], output=(
            b"\n//\n// symbols for box.o\n//\n\nsizeofstruct_Box = 4;\naggr struct_Box {\n"
            b"\t'D' 0 x;\n};\n\ndefn struct_Box(addr) { indent_struct_Box(addr, \"\"); }\n"
            b"defn indent_struct_Box(addr, indent) {\n\tcomplex struct_Box addr;\n"
            b'\tprint(indent, "x\t", addr.x, "\\n");\n};\n\n'))
        (cwd / "box.acid").write_bytes(definitions.stdout)
        run(nine, ["acid", "-l", "box.acid"], b"print(sizeofstruct_Box)\nwhatis struct_Box\n",
            output=(b"acid; 0x00000004\nacid; complex struct_Box {\n\t'D' 0 x;\n};\n"
                    b'defn struct_Box(addr) {\n\tindent_struct_Box(addr,"");\n}\nacid; \n'))
        (cwd / "stabs.o").write_bytes(stabs_fixture(order))
        result = run(nine, ["acidtypes", "stabs.o"], output=None)
        if b"'D' 32 y;" not in result.stdout or not result.stdout.endswith(b"complex Pt pt;\n"):
            raise RuntimeError(f"Unexpected STABS definitions {result.stdout!r}")
    (cwd / "box.exe").write_bytes(dwarf_fixture("<", pe=True))
    run(nine, ["acidtypes", "box.exe"], output=definitions.stdout.replace(b"box.o", b"box.exe"))
    if windows:
        run(nine, ["src", "-n", "box"], output=b"(executable)\n")
    (cwd / "anon.o").write_bytes(dwarf_fixture("<", b""))
    result = run(nine, ["acidtypes", "-p", "test", "anon.o"], output=None)
    if b"sizeoftest_2_ = 4;" not in result.stdout:
        raise RuntimeError(f"Incorrect anonymous type number {result.stdout!r}")
    run(nine, ["acid"], b"x=2\ndefn sq(n){return n*n;}\nprint(sq(x+3))\n",
        output=b"acid; acid; acid; 0x00000019\nacid; \n")
    (cwd / "source.txt").write_bytes(b"first line\nsecond line\n")
    run(nine, ["acid"], b'addsrcdir(".")\nprint(findsrc("source.txt")[1])\nprint(srcfiles)\n',
        output=b'acid; already in srcpath\nacid; second line\nacid; {"source.txt"}\nacid; \n')
    ascii_cmd = prefix / "bin" / ("ascii" + ext)
    # Check every table cell, including control names, UTF-8 labels,
    # eight columns per row and the trailing blank line.
    labels = ("nul soh stx etx eot enq ack bel bs ht nl vt np cr so si "
              "dle dc1 dc2 dc3 dc4 nak syn etb can em sub esc fs gs rs us sp").split()
    labels += [f" {chr(i)} " for i in range(33, 127)] + ["del"]
    labels += [f"x{i:02x}" for i in range(128, 161)]
    labels += [f" {chr(i)} " for i in range(161, 256)]
    for flags, count in (([], 128), (["-8"], 256)):
        table = "".join("".join(f"|{i:02x} {labels[i]:3}" for i in range(row, row + 8)) + "|\n"
                        for row in range(0, count, 8)) + "\n"
        run(ascii_cmd, flags, output=table.encode())
    if not windows:
        bad_name = b"bad\xff/ascii"
        for args, expected in [(["-z"], "usage: bad�/ascii [-8] [-xod | -b8] [-ncst] [--] [text]\n"),
                               (["-c", "g"], "bad�/ascii: bad input char g\n")]:
            result = subprocess.run([bad_name, *args], executable=ascii_cmd, cwd=cwd, env=env,
                                    capture_output=True, timeout=10)
            if (result.returncode, result.stdout, result.stderr) != (1, b"", expected.encode()):
                raise RuntimeError(f"Unexpected ascii diagnostic {result.stderr!r}")
            checks += 1
    run(ascii_cmd, ["-n", "é"], output=b"c3\na9\n\n")
    run(nine, ["ascii", "-dt", *map(str, range(256))], output=bytes(range(256)) + b"\n")
    if struct.calcsize("P") == 4:
        run(nine, ["ascii", "-b4294967312", "41"], status=1)
    else:
        run(nine, ["ascii", "-b4294967312", "41"], output=b" A \n\n")
    run(ascii_cmd, ["-b", "-4294967280", "41"], output=b" A \n\n")
    error = run(nine, ["ascii", "-c", "41", "g"], output=b" A \n", status=1)
    if error.stderr.strip() != b"ascii: bad input char g":
        raise RuntimeError(f"Unexpected ascii error {error.stderr!r}")
    error = run(ascii_cmd, ["-b1"], status=1)
    if not error.stderr.startswith(b"usage: ") or (ascii_cmd.name.encode() + b" [-8]") not in error.stderr:
        raise RuntimeError(f"Unexpected ascii usage {error.stderr!r}")
    if windows:
        nested = cwd / "nested"
        nested.mkdir()
        (nested / "tool.ExE").write_bytes(b"filename fixture")
        text = nested / "sample.txt"
        text.write_bytes(b"fixture")
        text.chmod(0o444)
        try:
            run(nine, ["ls", "-pF", "nested\\"], output=b"sample.txt\ntool.ExE*\n")
            run(nine, ["ls", "-pF", r"nested\tool.ExE"], output=b"tool.ExE*\n")
            details = run(nine, ["ls", "-lp", r"nested\sample.txt"], output=None).stdout
            if (not details.startswith(b"--r--r--r-- M 0 ") or
                    not details.endswith(b" sample.txt\n") or b" M 0 none none " in details):
                raise RuntimeError(f"Missing read-only attribute or file owner in {details!r}")
            run(nine, ["zip", "-f", "nested.zip", r"nested\sample.txt"])
            with zipfile.ZipFile(cwd / "nested.zip") as archive:
                entry = archive.getinfo("nested/sample.txt")
                if not entry.external_attr & 1 or archive.read(entry) != b"fixture":
                    raise RuntimeError("zip lost the read-only flag or file content")
            run(nine, ["unzip", "-cf", "nested.zip", r"nested\sample.txt"], output=b"fixture")
            run(nine, ["tar", "cf", "nested.tar", r"nested\sample.txt"])
            with tarfile.open(cwd / "nested.tar") as archive:
                entry = archive.getmember("nested/sample.txt")
                if entry.mode != 0o444:
                    raise RuntimeError(f"Unexpected tar member mode {entry.mode:o}")
            run(nine, ["tar", "tf", "nested.tar", r"nested\sample.txt"], output=b"nested/sample.txt\n")
        finally:
            text.chmod(0o666)
        for args in (["tar", "xf", "nested.tar"], ["unzip", "-f", "nested.zip"]):
            text.unlink()
            run(nine, args)
            if text.read_bytes() != b"fixture":
                raise RuntimeError(f"Bad extract from {args[-1]}")
        timed = run(nine, ["time", r".\9.exe", "awk", "BEGIN {for(i=0;i<60000;i++) n+=i}"])
        match = re.search(rb"(\d+\.\d{3})u (\d+\.\d{3})s (\d+\.\d{3})r", timed.stderr)
        if not match or float(match[1]) + float(match[2]) == 0:
            raise RuntimeError(f"Missing child CPU usage: {timed.stderr!r}")
    raw = bytes(range(256)) * 257 + b"\x1a\x00\r\n"
    filename = "Plan 9 α 日本語.txt"
    (cwd / filename).write_bytes(raw)
    # A second entry and the directory must follow the payload after patching
    # each local header, even when a positional write moves the OS file cursor.
    (cwd / "first.bin").write_bytes(raw)
    (cwd / "second.bin").write_bytes(raw[::-1])
    run(nine, ["zip", "-f", "test.zip", "first.bin", "second.bin"])
    with zipfile.ZipFile(cwd / "test.zip") as archive:
        if archive.read("first.bin") != raw or archive.read("second.bin") != raw[::-1]:
            raise RuntimeError("zip -f did not preserve both files")
    run(nine, ["unzip", "-tf", "test.zip"], output=b"first.bin\nsecond.bin\n")
    run(nine, ["echo", "hello world", "α", "🚀"], output="hello world α 🚀\n".encode())
    run(prefix / "bin" / ("echo" + ext), ["-n", "-n", "", "end"], output=b"-n  end")
    run(nine, ["echo", "-n"], output=b"")
    run(nine, ["echo", "-e", r"\n"], output=b"-e \\n\n")
    run(nine, ["echo", "a" * 9000, "b"], output=b"a" * 9000 + b" b\n")
    run(nine, ["unutf"], "abβ".encode(), output=b"0x61\n0x62\n0x3b2\n")
    run(nine, ["xd", "-b"], b"ABC", output=b"0000000  41 42 43\n0000003 \n")
    run(nine, ["fmt", "-l", "010"], b"one two three\n", output=b"one two\nthree\n")
    run(nine, ["grep", "-n", "abc"], b"abc\nxyz\n", output=b"1: abc\n")
    run(nine, ["tr", "a", "A"], b"abc\n", output=b"Abc\n")
    (cwd / "netdb").write_bytes(
        b"sys=one sys=one ip=192.0.2.7 gw=router\r\n"
        b"sys=router ip=192.0.2.1\n"
        b"ipnet=local ip=192.0.2.0 ipmask=255.255.255.0\n")
    for key in ("sys", "ip"):
        run(nine, ["ndbmkhash", "netdb", key])
    run(prefix / "bin" / ("ndbquery" + ext), ["-f", "netdb", "sys", "one"],
        output=b"sys=one sys=one ip=192.0.2.7 gw=router \n" * 2)
    run(nine, ["ndbipquery", "-f", "netdb", "ip", "192.0.2.7", "@gw", "ipnet"],
        output=b"gw=192.0.2.1 ipnet=local \n")
    run(prefix / "bin" / ("ndbmkhosts" + ext), ["example", "absent.ndb"], status=1)
    (cwd / "dictionary").write_bytes(b"apple\nberry\ncherry\n")
    run(nine, ["look", "be", "dictionary"], output=b"berry\n")
    run(nine, ["delatex"], b"ab\\-lower O'Neil $$hidden$$ done\n", output=b"ablower\nO'Neil\nhidden\ndone\n")
    (cwd / "legacy.y").write_bytes(b"%0 A 0101\n%%\ns: A { $$=$A; };\n")
    run(nine, ["yacc", "-d", "-S", "legacy.y"])
    if (cwd / "y.tab.h").read_bytes() != b"#define\tA\t65\n":
        raise RuntimeError("yacc did not decode the octal token value")
    run(nine, ["cb", "-s"], b"typedef enum E{A,B,C} E;\n", output=b"typedef enum E {\n\tA, B, C} E;\n")
    run(nine, ["htmlfmt"], b"alpha<table><tr><td>xx<td>yy</table>beta", output=b"alpha\nxx\nyy\n\nbeta\n")
    run(nine, ["mnihongo"], b"H1e2V-2.7s+5.5\ncA\n", output=b"H100V-2s5\ncA\n")
    (cwd / "tune.eq").write_bytes(b"define Supshift /1.2/\n")
    tuned = run(nine, ["eqn"], b".EQ\ninclude tune.eq\nx sup 2\n.EN\n", output=None)
    if b".lf 1 tune.eq\n.lf 2 -\n" not in tuned.stdout or b"\\v'-1.2m'" not in tuned.stdout:
        raise RuntimeError(f"Missing eqn Supshift adjustment {tuned.stdout!r}")
    run(nine, ["hoc", "-e", "print 3+4"], output=b"7 ")
    table = run(nine, ["tbl"], b".TS\nlu nu.\naa\t1.2\n.TE\n", output=None)
    if b"\\uaa\\d" not in table.stdout or b"\\u.2\\d" not in table.stdout:
        raise RuntimeError(f"Missing tbl half-line fields {table.stdout!r}")
    run(nine, ["split", "-n0x2", "-fpiece"], b"1\n2\n3\ntail")
    if (cwd / "pieceaa").read_bytes() != b"1\n2\n" or (cwd / "pieceab").read_bytes() != b"3\ntail":
        raise RuntimeError("split lost record boundaries or an unterminated tail")
    (cwd / "thesaurus").write_bytes(b"*Lcaf#e1 *S1 +warm\n")
    extended = b"\xf8\x88\x80\x80\x80\xfc\x84\x80\x80\x80\x80"
    run(nine, ["tcs"], extended, output=extended)
    run(nine, ["sprog", "-v"], b"Calling\nphonogram\ncardiograms\nwrongg\n",
        output=b"+l+ing+ing\tCalling\n-ph+m\tphonogram\n-ph+m+s\tcardiograms\nwrongg\n")
    saved = env.copy()
    try:
        env["dictpath"] = "."
        run(nine, ["mkindex", "-d", "thesaurus"], output="0\tcafé\n".encode())
        env["flagfmt"] = "a,b x "
        run(nine, ["getflags", "-ab", "one", "two", "tail"],
            output=b"flaga=()\nflagb=()\nflaga=1\nflagb=(one two)\n*=(tail)\nstatus=''\n")
    finally:
        env.clear()
        env.update(saved)
    before_zero = bytes(range(1, 256)) * 33
    run(nine, ["zerotrunc", "-ignored"], before_zero + raw, output=before_zero)
    run(prefix / "bin" / ("zerotrunc" + ext), [], b"abc\r\n\x1a", output=b"abc\r\n\x1a")
    run(nine, ["cat"], raw, output=raw)
    run(nine, ["cat", filename], output=raw)
    (cwd / "a").write_bytes(b"one two\n")
    (cwd / "b").write_bytes("λ\n".encode())
    run(nine, ["cat", "a", "b"], output="one two\nλ\n".encode())
    failed = run(nine, ["cat", "a", "missing", "b"], status=1, output=b"one two\n")
    if failed.stderr != b"cat: can't open missing: No such file or directory\n":
        raise RuntimeError(f"unexpected cat error {failed.stderr!r}")
    run(nine, ["wc", "-lwrbc"], b"one two\n\x80\xe2\x82", output=b"      1       3      10       2      11\n")
    run(prefix / "bin" / ("wc" + ext), ["a", "b"],
        output=b"      1       2       8 a\n      1       1       3 b\n      2       3      11 total\n")
    failed = run(nine, ["wc", "-b", "a", "missing"], status=1, output=b"      0 a\n      0 total\n")
    if failed.stderr != b"missing: No such file or directory\n":
        raise RuntimeError(f"unexpected wc error {failed.stderr!r}")
    run(nine, ["du", "-n", "a"], output=b"8\ta\n")
    run(nine, ["ls", "-p", "b", "a"], output=b"a\nb\n")
    run(nine, ["date", "-n", "0x10"], output=b"16\n")
    run(nine, ["date", "-u", "--", "-1"], output=b"Wed Dec 31 23:59:59 GMT 1969\n")
    run(nine, ["date", "-u", "--", "-5059651971"], output=b"Fri Sep  1 05:07:09 GMT 19 9\n")
    run(nine, ["date", "-u", "951782400"], output=b"Tue Feb 29 00:00:00 GMT 2000\n")
    run(nine, ["diff", "a", "b"], status=1, output="1c1\n< one two\n---\n> λ\n".encode())
    run(nine, ["cal", "2", "2000"],
        output=(b"   February 2000\n S  M Tu  W Th  F  S\n       1  2  3  4  5\n 6  7  8  9 10 11 12\n"
                b"13 14 15 16 17 18 19\n20 21 22 23 24 25 26\n27 28 29\n\n"))
    run(nine, ["cleanname", "C:/foo/../bar"], output=b"C:/bar\n")
    run(nine, ["test", "1", "=", "2"], status=1)
    run(nine, ["test", "-s", "."], status=1)
    run(nine, ["test", "9223372036854775808", "-eq", "-1"])
    run(prefix / "bin" / ("test" + ext), [filename, "-older", "0x10m"], status=1)
    bad_age = run(nine, ["test", filename, "-older", "09m"], status=1)
    if bad_age.stderr != b"test: bad time syntax, 09m\n":
        raise RuntimeError(f"wrong test diagnostic: {bad_age.stderr!r}")
    run(nine, ["basename", "-d", "C:/a b/δ"], output=b"C:/a b\n")
    for args, expected in [
        (["-d", "/foo"], b"\n"),
        (["-d", "foo"], b".\n"),
        (["abc/"], b"\n"),
        (["/a/.txt", ".txt"], b"\n"),
        ([r"C:\a\β.txt", ".txt"], "C:\\a\\β\n".encode()),
        (["-d", "a/b", "ignored"], b"a\n"),
    ]:
        run(prefix / "bin" / ("basename" + ext), args, output=expected)
    run(nine, ["cleanname", "-d/b", "--", "-x", "../a", "/../x", ""],
        output=b"/b/-x\n/a\n/x\n/b\n")
    run(prefix / "bin" / ("cleanname" + ext), ["//", "./", "../x/..", "C:/../x", "//a/b/.."],
        output=b"/\n.\n..\nx\n/a\n")
    for cmd, synopsis in [
        ("basename", "[-d] string [suffix]"),
        ("cleanname", "[-d pwd] name..."),
        ("img", "[-W winsize] [file]"),
        ("iconv", "[-u] [-c chanstr] [file]"),
    ]:
        invalid = run(nine, [cmd, "-d"], status=1)
        if invalid.stderr != f"usage: {cmd} {synopsis}\n".encode():
            raise RuntimeError(f"unexpected {cmd} usage: {invalid.stderr!r}")
    # Preserve byte values that text-mode Windows streams can transform.
    (cwd / "markers.jpg").write_bytes(b"\xff\xd8\xff\xfe\x00\x06\r\n\x1a\x00\xff\xd9")
    report = b"SOI\nCOM len=6 '\r\n\x1a\x00'\nEOI\n"
    run(nine, ["jpegdump", "markers.jpg"], output=report)
    run(prefix / "bin" / ("jpegdump" + ext), ["-t", "markers.jpg"], output=report)
    run(nine, ["statusbar", "-t", "copy"], b"1 2\n1 2\n2 2\n", status=1,
        output=b"|" + b"#"*30 + b"-"*29 + b"|  50% " + b"\b"*36 + b"#"*29 + b"| 100% ")
    rect = b"%11d %11d %11d %11d " % (-1, 5, 3, 6)
    pixels = bytes([0, 10, 26, 255])
    gray = b"%11s " % b"k8" + rect + pixels
    rgb = b"%11s " % b"r8g8b8" + rect + b"".join(bytes([v]) * 3 for v in pixels)
    packed = run(nine, ["iconv", "-c", "r8g8b8"], gray, output=None).stdout
    if not packed.startswith(b"compressed\n"):
        raise RuntimeError("iconv did not produce a compressed image")
    run(prefix / "bin" / ("iconv" + ext), ["-u"], packed, output=rgb)
    run(nine, ["uniq", "+0x1"], b"ab\ncb\nzz\n", output=b"ab\nzz\n")
    run(nine, ["read", "-n", "0x2"], b"one\ntwo\nthree\n", output=b"one\ntwo\n")
    run(nine, ["pr", "-ta2", "-w5", "-s:"], b"abc\nxyz\n123\n", output=b"abxy\n12\n")
    run(nine, ["unicode", "-t", "100000041", "", "42"], output=b"A\x00B")
    run(nine, ["strings"], b"abcdef\0" + b"123456\n", output=b"       1: abcdef\n       7: 123456\n")
    (cwd / "records").write_bytes(b"ab\nbc\n")
    run(nine, ["comm", "-", "records"], b"ab\ncd\n", output=b"\t\tab\n\tbc\ncd\n")
    run(nine, ["cmp", "records", "records", "0x1", "01"])
    sed_file = cwd / "saved lines"
    sed_file.write_bytes(b"original\n")
    run(nine, ["sed", "-n", "-e", "w saved lines", "-e", "s/a/b/w saved lines"], b"a\n")
    if sed_file.read_bytes() != b"original\na\nb\n":
        raise RuntimeError("sed did not append both writes in order")
    if ext:
        run(nine, ["cat", "NUL"])
        for device in ("NUL", "nul.txt"):
            if run(nine, ["freq", device]).stderr:
                raise RuntimeError(f"freq failed to read {device}")
        for opts in (["NUL"], ["-a", "nul.txt"]):
            result = run(nine, ["tee", *opts], raw, output=raw)
            if result.stderr or any(p.name.lower() == opts[-1].lower() for p in cwd.iterdir()):
                raise RuntimeError(f"tee mishandled null device {opts!r}: {result.stderr!r}")
        run(nine, ["cat", "nul.txt"])
        run(nine, ["wc", "-c", "NUL"], output=b"      0 NUL\n")
    # Exercise a shell escape with an installed external echo. Unit test
    # executables have no sibling commands and use rc's whatis instead.
    run(nine, ["dc"], b"200p\n!echo done\n", output=b"200\ndone\n!\n")
    run(nine, ["tee", "copied data"], raw, output=raw)
    if (cwd / "copied data").read_bytes() != raw:
        raise RuntimeError("tee changed binary data")
    run(prefix / "bin" / ("cat" + ext), ["copied data"], output=raw)
    run(nine, ["tee", "-a", "copied data"], b"tail", output=b"tail")
    if (cwd / "copied data").read_bytes() != raw + b"tail":
        raise RuntimeError("tee -a did not append")
    failed = run(nine, ["tee", "-a", "absent/out"], b"ok", output=b"ok")
    if failed.stderr != b"tee: cannot open absent/out: Bad file descriptor\n":
        raise RuntimeError(f"unexpected append error {failed.stderr!r}")
    if os.name == "nt" and not desktop:
        subprocess.run([sys.executable, str(Path(__file__).with_name("tee-interrupt.py").resolve()),
                        str(prefix / "bin" / "tee.exe")], cwd=cwd, check=True, timeout=30,
                       creationflags=subprocess.CREATE_NEW_CONSOLE)
        print("tee console interruption passed", flush=True)
    # Upstream fsize returns status 1 even when every stat succeeds.
    run(nine, ["fsize", filename, "."], status=1,
        output=f"{filename}: {len(raw)}\n.: 0\n".encode())
    (cwd / "time dir").mkdir()
    run(nine, ["touch", "-t", "-1", "untouched"])
    if (cwd / "untouched").exists():
        raise RuntimeError("touch created a file for the lib9 unchanged timestamp")
    run(nine, ["touch", "-t", "0x100000000", "time dir", "time dir/new"])
    run(nine, ["mtime", "time dir/new"], output=b" 4294967296 time dir/new\n")
    run(nine, ["touch", "-t1234567890", "time dir"])
    run(nine, ["mtime", "time dir"], output=b" 1234567890 time dir\n")
    run(nine, ["touch", "-t", "1234567890", "copied data"])
    run(nine, ["mtime", "copied data"], output=b" 1234567890 copied data\n")
    missing = run(nine, ["mtime", "missing", "copied data"], status=1,
                  output=b" 1234567890 copied data\n")
    if b"stat missing: No such file or directory" not in missing.stderr:
        raise RuntimeError(f"unexpected mtime diagnostic: {missing.stderr!r}")
    run(nine, ["rm", "copied data"])
    if (cwd / "copied data").exists():
        raise RuntimeError("rm left copied data behind")

    run(nine, ["mkdir", "-p", "nested path/a/b"])
    run(nine, ["mkdir", "-p", "nested path/a/b"])
    failure = run(nine, ["rm", "missing", "nested path"], status=1)
    if failure.stderr != (b"rm: missing: No such file or directory\n"
                         b"rm: nested path: Directory not empty\n"):
        raise RuntimeError(f"unexpected rm diagnostic: {failure.stderr!r}")
    run(nine, ["rm", "-rf", "missing", "nested path"])
    if (cwd / "nested path").exists():
        raise RuntimeError("recursive rm left directories behind")

    def packet(tag, kind, body):
        return struct.pack(">IBB", 6 + len(body), tag, kind) + body

    def counted(data):
        return struct.pack(">I", len(data)) + data

    # Keep the clipboard test offscreen even on a logged-in desktop.
    text = "α🚀\n".encode()
    area = struct.pack("<5I", 0, 0, 0, 2, 1)
    pixels = bytes.fromhex("0000ff00ff000000")
    commands = b"Jy" + area + pixels + b"vr" + area
    request = (packet(1, 14, counted(b"80x64") + counted(b"test"))
               + packet(2, 18, counted(text)) + packet(3, 16, b"")
               + packet(4, 22, counted(commands)) + packet(5, 20, struct.pack(">I", 8)))
    expected = (packet(1, 15, b"") + packet(2, 19, b"") + packet(3, 17, counted(text))
                + packet(4, 23, struct.pack(">I", len(commands))) + packet(5, 21, counted(pixels)))
    run(nine, ["devdraw"], request, output=expected)
    (cwd / "time.mk").write_bytes(b"result: source\n\techo unexpected >ran\n")
    result_file = cwd / "result"
    result_file.write_bytes(b"keep")
    os.utime(result_file, (1000000000, 1000000000))
    run(nine, ["mk", "-f", "time.mk", "-t", "-wsource"], output=b"touch(result)\n")
    if (result_file.stat().st_mtime <= 1000000000 or result_file.read_bytes() != b"keep"
            or (cwd / "ran").exists() or (cwd / "source").exists()):
        raise RuntimeError("mk -t -w changed more than the target timestamp")
    (cwd / "member.mk").write_bytes(b"all: lib.a(x.o)\n\techo $newmember\n")
    (cwd / "lib.a").write_bytes(b"!<arch>\n" + b"x.o/".ljust(16) + b"0".ljust(12)
                                 + b" " * 20 + b"0".ljust(10) + b"`\n")
    run(nine, ["mk", "-n", "-f", "member.mk"], output=b"echo x.o\n")
    run(nine, ["mk", "-e", "-n", "-f", "member.mk"],
        output=b"all(0) < lib.a(x.o)(1)\necho x.o\n")
    for charset, encoded, decoded in (("big5", b"\xa4\xa4", "中"), ("gb2312", b"\xd6\xd0", "中"),
                                      ("euc-k", b"\xb0\xa1", "\u3400")):  # Legacy KSC table uses the original Hangul block.
        run(nine, ["tcs", "-f", charset], encoded, output=decoded.encode())
    run(nine, ["tcs", "-f", "iso-2022-jp"], "日本語".encode("iso2022_jp"), output="日本語".encode())
    run(nine, ["rc", "-c", "TEMP=.; TMPDIR=.; x=here\ncat <<END\n$x\nEND\n"], output=b"here\n")
    run(nine, ["rc", "-c", "fn show { cat }; { show; echo done } <<E\ninside\nE\ncat"],
        data=b"outside\n", output=b"inside\ndone\noutside\n")
    if list(cwd.glob("rc-here-*")):
        raise RuntimeError("rc left a here document behind")
    run(nine, ["rc", "-c", "echo greeting |[1] cat"], output=b"greeting\n")
    routed = run(nine, ["rc", "-c", "cat missing |[2] cat"], status=1, output=None)
    if b"missing" not in routed.stdout or routed.stderr:
        raise RuntimeError(f"rc stderr pipe: {routed.stdout!r}, {routed.stderr!r}")
    run(nine, ["rc", "-c", "echo greeting | cat"], output=b"greeting\n")
    run(nine, ["rc", "-c", "cat | cat | cat"], raw, output=raw)
    run(nine, ["rc", "-c", "x=(a b); fn job { echo $x $1 }; job 'c d' & wait $apid"], output=b"a b c d\n")
    run(nine, ["rc", "-c", "echo 'a&b' | cat >job & wait; cat job"], output=b"a&b\n")
    run(nine, ["rc", "-c", "exit 7 & wait $apid"], status=7)
    # A custom path must override even a command installed beside rc.
    tools = cwd / "rc tools"
    tools.mkdir()
    shutil.copy2(prefix / "bin" / ("cat" + ext), tools / ("cat" + ext))
    run(nine, ["rc", "-c", "path=('rc tools'); cat | cat"], raw, output=raw)
    run(nine, ["rc", "-c", "path=(missing); cat"], status=1)
    run(nine, ["rc", "-c", "PATH='rc tools'; cat"], raw, output=raw)
    if not desktop:
        sys.dont_write_bytecode = True
        import ports
        checks += ports.exercise(prefix, runner, env, cwd, windows)
    print(f"{checks} command checks passed", flush=True)
    if not desktop:
        return
    tests = [("window-test.exe", [])]
    # A desktop-wide window manager must run in a disposable session.
    if runner or env.get("GITHUB_ACTIONS") == "true":
        tests.extend((name, ["rio.exe"]) for name in ("rio-term.exe", "rio-test.exe"))
    # The real mouse fixture needs the private 1280x800 Wine desktop.
    if runner and env.get("RIO_TEST_PRIVATE_DESKTOP") == "1":
        tests.append(("rio-term.exe", ["--mouse", "rio.exe"]))
        tests.append(("rio-test.exe", ["--reshape", "rio.exe"]))
        tests.append(("rio-test.exe", ["--live-chord", "rio.exe"]))
        tests.append(("rio-test.exe", ["--startup", "rio.exe"]))
    failures = []
    for name, args in tests:
        try:
            result = run(prefix / name, args, output=None)
        except (RuntimeError, subprocess.TimeoutExpired) as error:
            failures.append(str(error))
            continue
        sys.stdout.buffer.write(result.stdout)
        sys.stderr.buffer.write(result.stderr)
        print(f"{name} passed", flush=True)
    if failures:
        raise SystemExit("\n".join(failures))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("prefix", type=Path)
    parser.add_argument("--desktop", action="store_true", help="also open Win32 test windows")
    parser.add_argument("--host", action="store_true", help="Unix control run using native binaries")
    args = parser.parse_args()
    if args.host and (os.name == "nt" or args.desktop):
        parser.error("--host is for Unix command checks only")
    wine = not args.host and os.name != "nt"
    env = os.environ.copy()
    runner = []
    if wine:
        binary = shutil.which("wine") or shutil.which("wine64")
        if not binary:
            parser.error("wine or wine64 is required on Unix")
        runner = [binary]
        subprocess.run([binary, "--version"], check=True)
    print("Wine" if wine else "Native " + sys.platform, flush=True)
    with tempfile.TemporaryDirectory(prefix="p9-windows-") as root:
        cwd = Path(root).resolve() / "work"
        cwd.mkdir()
        if wine:
            env.update(WINEPREFIX=str(cwd.parent / "prefix"), WINEDEBUG="-all",
                       WINEDLLOVERRIDES="mscoree,mshtml,winemenubuilder.exe,winedbg.exe=")
        try:
            if wine:
                subprocess.run([binary, "wineboot", "-i"], env=env, timeout=90, check=True,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            exercise(args.prefix.resolve(), runner, env, cwd, not args.host, args.desktop)
        finally:
            server = shutil.which("wineserver") if wine else None
            if server:
                subprocess.run([server, "-w"], env=env, timeout=60, check=True)


if __name__ == "__main__":
    main()
