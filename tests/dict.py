"""Exercise different dictionary formats using synthetic records."""
import os
from pathlib import Path
import struct
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/dict"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def run(command, *args, stdin=b""):
    p = subprocess.run([*command, *args], input=stdin, capture_output=True,
                       env=dict(os.environ, dictpath=str(root)), timeout=10)
    return p.returncode, p.stdout, p.stderr.replace(os.fsencode(reference), b"dict")


def compare(name, *args, stdin=b""):
    options = ("-d", name, *args)
    expected = run([reference], *options, stdin=stdin)
    for command in ([nine, "dict"], [nine.with_name("dict")]):
        actual = run(command, *options, stdin=stdin)
        assert actual == expected, (command, options, expected[0], actual[0],
                                    expected[1][:200], actual[1][:200], expected[2], actual[2])


def exercise(name, index):
    compare(name, "-k")
    for command in ("#0p", "#0h", "#0r", "#0+p", "#0-p", "#0+-p", "#0++-p", "#0++p", "#0+++p", "/.*/H", "/.*/P", "/.*/R", "/.*/A"):
        compare(name, "-c", command)
    check_index(name, index)


def check_index(name, index):
    for command in ([nine, "mkindex"], [nine.with_name("mkindex")]):
        actual = run(command, "-d", name)
        assert actual == (0, index, b""), (command, actual, index)


def world(head, pronunciation, definition):
    return struct.pack(">HHH", len(head), len(pronunciation), len(definition)) + head + pronunciation + definition


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)

    # Option errors list the catalog on stdout, with availability based
    # on both files. Key printing precedes operand-count validation.
    def compare_options(*args):
        status, output, error = run([reference], *args)
        expected = status, output.replace(os.fsencode(reference), b"dict", 1), error
        for command in ([nine, "dict"], [nine.with_name("dict")]):
            actual = run(command, *args)
            assert actual == expected, (command, args, expected, actual)

    compare_options("two", "words")
    compare_options("-d", "missing", "-d", "re")
    (root / "re").write_bytes(b"cat\tanimal\ndog\tcanine\n")
    compare_options("-d")
    (root / "reindex").write_bytes(b"cat\t0\ndog\t11\n")
    for options in (("-c",), ("-D?",), ("-d", "re", "one", "two"),
                    ("-c", "#0p", "dog"), ("-k", "one", "two"),
                    ("-k", "-c", "#0a", "word"), ("--", "dog"), ("dog/a",)):
        compare_options(*options)
    compare("re", stdin=b"/.*/A\n4294967297a\n999999999999999999999999999a\n#18446744073709551616a\n")
    compare("re", "-c", "#0é")

    # Unlike dict, mkindex defaults to OED, requires no index file and
    # ignores unknown flags and operands. Values checked with mkindex.c.
    (root / "oed2").write_bytes(b"<e><hw>alpha</hw></e>")
    (root / "pgw").write_bytes(b"<p><hw>beta</hw></p>")
    for command in ([nine, "mkindex"], [nine.with_name("mkindex")]):
        for args in ((), ("-k", "-Z"), ("-c", "noop")):
            assert run(command, *args) == (0, b"0\talpha \n", b"")
        assert run(command, "-kdpgw", "extra") == (0, b"0\tbeta \n", b"")
        for args, name in ((("-d",), b"<nil>"), (("-d", "missing", "-d", "pgw"), b"missing")):
            assert run(command, *args) == (1, b"", b"mkindex: unknown dictionary: " + name + b"\n")
        env = os.environ.copy()
        env.pop("dictpath", None)
        p = subprocess.run(command, cwd=root, capture_output=True, env=env, timeout=10)
        assert (p.returncode, p.stdout, p.stderr) == (0, b"0\talpha \n", b"")

    (root / "pgw").write_bytes(b"<p><hw>beta&unknown;</hw></p>")
    for command in ([nine, "mkindex"], [nine.with_name("mkindex")]):
        assert run(command, "-Ddpgw") == (0, "0\tbeta� \n".encode(), b"mkindex: spec 0 29 unknown\n")

    first = b"*Lcaf#e1 *S1 +warm< #a1#a2#a3#a4#a5 #c5 #o2 #e4\nmore words\n"
    second = b"*Ltea*S2 #q2 #a6 " + b"word " * 18 + b"\n"
    (root / "thesaurus").write_bytes(first + second + b"*Lend *B\n")
    (root / "thesindex").write_text(f"cafe\t0\ntea\t{len(first)}\n")
    exercise("thesaurus", f"0\tcafé\n{len(first)}\ttea\n{len(first)+len(second)}\tend\n".encode())

    folder = root / "world/sansdata"
    folder.mkdir(parents=True)
    first = world(b"caf\x82", b" \xb1 ", b"\xfbhidden\xfc\x10visible\x01\n")
    second = world(b"\xfe\x82\xa0\xff\xff", b"", b" \xff\x81\x43\xff\xff \xfe\xef\xfc")
    book = folder / "sandic24.dat"
    book.write_bytes(first + second)
    (folder / "ceindex").write_text(f"cafe\t0\nkana\t{len(first)}\n")
    exercise("ce", f"0\tcafé\n{len(first)}\tあ\n".encode())

    # Cover all single-byte symbols and both dictionaries' row/cell maps,
    # including entries that differ from tcs and undefined pairs.
    pairs = bytes(c for high in [*range(0x81, 0xa0), *range(0xe0, 0xf0)]
                  for low in range(0x40, 0xfd) if low != 0x7f for c in (high, low))
    for text in (bytes(range(0xfb)), b"\xfe" + pairs, b"\xff" + pairs):
        book.write_bytes(world(b"x", b"", text))
        compare("ce", "-c", "#0p")

    # All six French, Spanish and Italian directions share the >tag< format.
    first = b">H<cafe>ac<>X<food >[<hidden>]< >AA< >oe< >~~< >bad<\n"
    second = b">H<n>TI<o>X<>B<bold>I<italic>R< >{<omit>]< >Di<>AC<\n"
    for name in ("fe", "ef", "se", "es", "ie", "ei"):
        (root / name).write_bytes(first + second + b">H<end>X<\n")
        (root / (name + "index")).write_text(f"cafe\t0\nno\t{len(first)}\n")
        compare(name, "-c", "/.*/P")
    exercise("fe", f"0\tcafé\n{len(first)}\tño\n{len(first)+len(second)}\tend\n".encode())
    compare("fe", "-D", "-c", "#0p")
    letters = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
    accents = b" ".join(bytes([c]) + b">" + tag + b"<" for c in letters
                        for tag in (b"AC", b"GR", b"CI", b"UM", b"TI", b"CE"))
    (root / "fe").write_bytes(b">H<" + accents + b">X<>~<>EL<>supe<>supo<>OE<\n>H<end>X<\n")
    compare("fe", "-c", "#0h")
    compare("fe", "-c", "#0p")

    # German uses font switches, numeric symbols and overstruck accents.
    first = b"\x05h\x06gru^:\x90\x05p\x06hello \x93 \xba1\xba \xba333\xba\r"
    second = b"\x05h\x06bach\x05p\x06stream\r"
    for name in ("ge", "eg"):
        (root / name).write_bytes(first + second)
        (root / (name + "index")).write_text(f"bach\t{len(first)}\ngruss\t0\n")
        compare(name, "-c", "/.*/P")
    exercise("ge", f"0\tgrüß\n{len(first)}\tbach\n".encode())
    numbers = [1, 4, 7, 11, 69, 114, *range(340, 357), 384, 445, "0x45", "010"]
    specials = b"".join(b"\xba" + str(n).encode() + b"\xba" for n in numbers)
    accents = b" ".join(bytes([c, 94, mark]) for c in letters for mark in b"/\\:,~^")
    symbols = bytes(c for c in range(256) if c not in (5, 6, 0xba))
    (root / "ge").write_bytes(b"\x05h\x06" + accents + b"\x05p\x06" + specials + symbols + b"\r")
    compare("ge", "-c", "#0h")
    compare("ge", "-c", "#0p")

    # Robert's big-endian pointer records refer to separate text streams.
    # Citation offsets in the definition itself are little endian.
    folder = root / "robert"
    folder.mkdir()
    compare("robert", "-k")
    first = b"\xc9caf\x82\xcc\nDrink \xd34 \xd4n\n\xc8\x02\0\0\0 1.1. post.\n"
    second = b"tea\nleaves"
    (folder / "_pointers").write_bytes(struct.pack(">IHIHI", 0, 5, 0, len(first), 0)
                                      + struct.pack(">IHIHI", 5, 0, len(first), len(second), 0))
    (folder / "_index").write_text("cafe\t0\ntea\t16\n")
    compare("robert", "-c", "#0h")
    (folder / "defs.rob").write_bytes(first + second)
    compare("robert", "-c", "#0h")
    compare("robert", "-c", "#0r")
    (folder / "etym.rob").write_bytes(b"java\n")
    compare("robert", "-c", "#0p")
    (folder / "cits.rob").write_bytes(b"XXquote\xc8")
    (folder / "_phon").write_bytes(b"one\ntwo\nlast")
    compare("robert", "-k")
    for command in ("#0p", "#0r", "#0+p", "#0+-p", "/.*/H", "/.*/P", "/.*/R", "/.*/A"):
        compare("robert", "-c", command)
    compare("robert", "-D", "-c", "#0p")
    check_index("robert", "0\tcafé\n16\ttea\n".encode())

    first = b"1\naim\x82\nTenses$"
    (folder / "flex.rob").write_bytes(first + b"2\nvoir\nrest$")
    (folder / "_flexindex").write_text(f"aime\t0\nvoir\t{len(first)}\n")
    exercise("robertv", f"0\t\naimé\n{len(first)}\t\nvoir\n".encode())
    (folder / "flex.rob").write_bytes(bytes(range(256)).replace(b"$", b"") + b"$")
    compare("robertv", "-c", "#0p")
    compare("robertv", "-D", "-c", "#0p")

    # OED entries are bounded by start tags, even without line breaks.
    first = (b"<e st=obs><hw>cafe&acu.</hw><hm>2</hm> <pr><ph>k&f@:</ph></pr>"
             b"<etym><gk>Abg<su>4</su>d</gk></etym><s1 num=A st=ali>coffee"
             b"<s3 num=3>drink<s7a num=b>cup<sgk num=t>tea&par.&ffilig.&and.</e>")
    second = (b"<ve st=xref><hw>tea</hw><hw>te&aacu.</hw><p>H<in>2</in>O"
              b"<frac><nu>1</nu><dn>2</dn></frac><table cols=2><col>a<col>b</table></ve>")
    (root / "oed2").write_bytes(first + second)
    (root / "oed2index").write_text(f"cafe\t0\ntea\t{len(first)}\n")
    exercise("oed", f"0\tcafé \n{len(first)}\ttea teá \n".encode())
    (root / "oed2").write_bytes(b"<e st=bad><hw>abc</hw><s4 attr=x><other>&bogus.</gk></e>")
    compare("oed", "-D", "-c", "#0p")
    symbols = bytes(c for c in range(128) if c not in b"<&")
    (root / "oed2").write_bytes(b"<e>" + b"".join(
        b"<" + tag + b">" + symbols + b"</" + tag + b">"
        for tag in (b"hw", b"ph", b"gk", b"in", b"su")) + b"</e>")
    compare("oed", "-c", "#0p")

    # AHD uses absolute byte positions, and NL followed by a 2 tag
    # marks a record boundary. A final NL alone is the fallback.
    folder = root / "ahd"
    folder.mkdir()
    first = (b"%@2@%caf\x82%@EH@% 50% off\n\x85\x89\x8a\xa4\xf8\xf9\n"
             b"%@a@b@%" + b"word " * 110 + b"%@NL@%\n")
    second = b"%@2@%tea%@EH@% leaves%@" + b"x" * 80 + b"@%end"
    book = first + second + b"%@NL@%"
    (folder / "DICT.DB").write_bytes(bytes(c ^ ((i >> 1) & 255) for i, c in enumerate(book)))
    (folder / "index").write_text(f"cafe\t0\ntea\t{len(first)}\n")
    exercise("ahd", f"0\tcafé\n{len(first)}\ttea\n{len(first)+len(second)}\t\n".encode())
    compare("ahd", "-D", "-c", "#0+r")

    # The reference locates a folded literal prefix by seeking to the
    # following line, so the first index row is only read for empty prefixes.
    (root / "re").write_bytes(b"Cat\tfeline\nDog\tcanine\nPig\tswine\nlast\tincomplete")
    (root / "reindex").write_text("Cat\t0\ncat\t0\nDog\t11\nDoggy\t11\nPig\t22\nZed\t999\nΑ\t11\nα\t22\n")
    for command in ("/Cát/H", "!Cat!H", "!cat!H", "/Dog/", "/Dog/Pextra", "++a", "#0",
                    "/cat|dog/A", "/Zed/A", "/dog$xx/a", "/Α/A", "/α/A", "#0+++p",
                    "#0++++p", "#0++-p", "/[/H", "/(/p", "/" + "a" * 297 + "/p"):
        compare("re", "-c", command)
    compare("re", "-DD", "-c", "/dog/A")
    (root / "reindex").write_text("Cat\t0\ncat\t0\nDog\t11\nDoggy\t11\nPig\t22\n")
    compare("re", stdin=b"/dog/H\n/zzz/H\np\n/dogX*/H\np\n/dog[xy]/H\np\n")
    compare("re", stdin=b"/.*/H\n2p\np\n.+p\n.-a\n10a\n/cat\n\n/cat/H")
    compare("re", stdin=b"/.*/H\n/[/\np\n")
    (root / "reindex").write_text("cat\t0suffix\ndog\t11\n" + "x" * 200 + "\t10\n")
    compare("re", "-c", "/.*/A")

    # Movie tags print in a fixed order. Repeated credits split on the
    # last underscore, with a special case for people playing themselves.
    movie = root / "movie"
    movie.mkdir()
    first = (b"$$\nTI First   title\n continued\nAN ignored\nTX First paragraph\n"
             b" with continuation\nCA Captain_Smith_Jane Doe\nCO Canada\n"
             b"CA Sam_Himself\nCA Ada_Herself\nCR Effects_Artist\n"
             b"AW Prize_Winner\nAU Novel_Writer\nAU Screenplay_Author\n"
             b"RD 1998\nMP PG\nRT 96 min\nBW C\nVD Tape\nCN Camera\n"
             b"DR One\nDR Ignored\nPR Two\nAB Summary\nNT Note\n"
             b"CR Uncredited\nTX Second   paragraph\n")
    second = b"$$\nTI Second\nBW bw\nCA Plain Name\nTX " + b"word " * 20 + b"\n"
    (movie / "data").write_bytes(first + second + b"$$\nTI Last\n")
    heads = f"0\tFirst title continued\n{len(first)}\tSecond\n{len(first)+len(second)}\tLast\n".encode()
    for name, index in (("movie", "movtindex"), ("movied", "movdindex"), ("moviea", "movaindex")):
        (root / index).write_text(f"first\t0\nsecond\t{len(first)}\n")
        compare(name, "-c", "/.*/P")
        check_index(name, heads)
    # The C formatter can crash after the last complete record. Keep
    # address comparisons within records that have a following marker.
    def exercise_tagged(name):
        compare(name, "-k")
        for command in ("#0p", "#0h", "#0r", "#0+p", "#0+h", "#0+r", "/.*/H", "/.*/P", "/.*/R", "/.*/A"):
            compare(name, "-c", command)

    exercise_tagged("movie")

    # Slang retains the space before each next tag and treats unknown
    # two-letter tags as continuations, even in raw mode.
    first = (b"me fir@st\npr pro\nps noun\nnu 1\nla old\ndf foo  bar\n"
             b"  baz\nzz xyz\nex example\ndx other\net source\nxr see\nxx end\n")
    second = b"me second\n continued\ndf " + b"more  " * 18 + b"\n"
    (root / "slang").write_bytes(first + second + b"me last\n")
    (root / "slangindex").write_text(f"first\t0\nsecond\t{len(first)}\n")
    exercise_tagged("slang")
    check_index("slang", f"0\tfirst \n{len(first)}\tsecond continued \n{len(first)+len(second)}\tlast\n".encode())
    compare("slang", "-D", "-c", "#0p")

    # Roget joins words across bracketed annotations, including suffixes
    # immediately after a closing bracket. Numeric xrefs are suppressed.
    first = (b"1. Red [archaic note]eye {label} Cat -- N. Red ,red; tea &c (blue bird) 45.\n"
             b"   more ;a\nAdj. red &c see 23. More &c (small bird)\t12!\n")
    second = ("2.\tGreen words 12 *note café -- Green .tea\n\n  wrapped\tline\n"
              "Verb. " + "é" * 29 + " same\n").encode()
    third = b"3. End -- x\n"
    (root / "roget").write_bytes(first + second + third)
    (root / "rogetindex").write_text(f"green\t{len(first)}\nred\t0\n")
    # The original mkindex emits concatenated offset/headword pairs here.
    exercise("roget", f"0\tRedeyeCat{len(first)}\tGreenwordscafé{len(first)+len(second)}\tEnd".encode())
    compare("roget", "-c", "#0+r")
    compare("roget", "-c", "#0++++a")
    (root / "roget").write_bytes(b"1. head -- entry\n2. incomplete -- last")
    for cmd in ("#0p", "#0+a", "#0++a"):
        compare("roget", "-c", cmd)

    # Webster uses the OED's accent and expansion rules, with semicolons.
    first = (b"<p><hw>Cafe&acute;</hw> <hw>&ffilig;ne</hw><sn>1</sn>"
             b"<u>ref</u><BR>other<br>same<blockquote>q</blockquote>"
             b"<col>more&par;&and; &ifilig;&ifflig; &unknown;</p>\n")
    second = (b"<p>{<hw>n&tilde;o</hw>}<b>bold</b><p>text\n"
              b"\xc1\x7f>\tQ&acute; t&hacek; &aonq; &alenis; &es; &frL;</p>\n")
    last = b"<p><hw>end</hw><sn num=2>no closing tag"
    (root / "pgw").write_bytes(first + second + last)
    (root / "pgwindex").write_text(f"cafe\t0\nno\t{len(first)}\n")
    exercise("pgw", f"0\tCafé ffine \n{len(first)}\tño \n{len(first)+len(second)}\tend \n".encode())
    compare("pgw", "-D", "-c", "/.*/P")
    compare("pgw", "-D", "-c", "#0++h")
    compare("pgw", "-c", "#0++++a")
    for text in (b"&eacute;" * 59 + b" &and;", b"\x80" * 50 + b" wrap",
                 b"<<p><hw>not a boundary</hw><p><p><hw>nor this</hw>"):
        (root / "pgw").write_bytes(b"<p><hw>start</hw>" + text + b"</p>" + last)
        compare("pgw", "-c", "#0p")
        compare("pgw", "-c", "#0r")
        compare("pgw", "-c", "#0+a")
    for end in (b"&acuteX", b"<unknown", b"&" + b"a" * 1001 + b";tail"):
        (root / "pgw").write_bytes(b"<p><hw>cafe" + end)
        compare("pgw", "-D", "-c", "#0h")

    # The four Brdline tag readers test the first fragment at offset+1.
    # Probe addresses only, since a missing header leaves no printable record.
    for name, path, marker in (("thesaurus", "thesaurus", b"*L"),
                               ("fe", "fe", b">H<"), ("slang", "slang", b"me "),
                               ("movie", "movie/data", b"$$")):
        for data in (b"x" + marker + b"one\n", b"x\n" + b"a" * 8191 + b"\n",
                     b"x\n" + b"a" * 8192 + b"\n", b"x\n" + marker + b"b" * 8192 + b"\n"):
            (root / path).write_bytes(data + marker + b"end\n")
            compare(name, "-c", "#0+a")

    # Roget skips one fragment and returns the start of an unread line.
    for size in (8191, 8192):
        for prefix in (b"1", b"1. head -- body\n"):
            (root / "roget").write_bytes(prefix + b"a" * size + b"\n2. test -- last\n")
            compare("roget", "-c", "#0+a")
        (root / "re").write_bytes(b"x" + b"a" * size + b"\nend\n")
        compare("re", "-c", "#0+a")

    # German consumes mismatching font bytes before resuming its scan.
    for tail in (b"tail\rfooter", b"tail\x05h\x06other\r"):
        (root / "ge").write_bytes(b"\x05h\x06first\x05\x05h\x06" + tail)
        compare("ge", "-c", "#0+a")

    # Bgetrune canonicalizes malformed bytes before even the case-sensitive
    # comparisons. A truncated final rune consumes the remaining bytes.
    (root / "reindex").write_bytes(b"a\t0\nb\t1\nz\t2\n\x80\t3\n\xff\t4\n")
    compare("re", stdin=b"!\xff!A\n!\x80!A\n/\xff/A\n!.!A\n")
    for query in ("!�!A", "/�/A", "!�.*!A", "/.*/A"):
        compare("re", "-DD", "-c", query)
    for tail in (b"\xff\n", b"\xe3\t", b"\xff\t4\n", b"\x80\t42\xff\n"):
        (root / "reindex").write_bytes(b"a\t0\nb\t1\nz\t2\n" + tail)
        compare("re", "-DD", "-c", "!�!A")
        compare("re", "-c", "/.*/A")

    # Fieldlen counts runes including the separator, while Plen counts
    # pattern bytes. Embedded NUL ends the key, not the physical field.
    for size in (199, 200):
        (root / "reindex").write_bytes(b"a\t1\n" + "日".encode() * size + b"\t7\n")
        compare("re", "-DD", "-c", "/日.*/A")
        compare("re", "-c", "/.*/A")
    (root / "reindex").write_bytes("a\t1\nCafé\t9\ncafe\0ignored\t4\nЯ\t11\nя\t12\n日\t13\n".encode())
    for query in ("/CAFE/A", "!Café!A", "/café.*/A", "/Я/A", "/я/A", "/日/A"):
        compare("re", "-DD", "-c", query)

    # Follow nonzero offsets into the auxiliary streams, including two
    # consecutive citation pointers and their printable debug labels.
    folder = root / "robert"
    (folder / "etym.rob").write_bytes(b"xxnote\n")
    (folder / "cits.rob").write_bytes(b"XXquote\xc8other\nquote2\xc8")
    for text in (b"head\n\xc8\x02\0\0\0 123. \xc8\x08\0\0\0 2. and more\n",
                 b"head\n" + b"".join(bytes([prefix, b]) for prefix in (0xd3, 0xd4)
                                      for b in range(256) if b != 0xc8)):
        (folder / "defs.rob").write_bytes(b"abc" + text)
        (folder / "_pointers").write_bytes(struct.pack(">IHIHI", 2, 5, 3, len(text), 0))
        for cmd in ("#0h", "#0p", "#0r"):
            compare("robert", "-D", "-c", cmd)

    # Robert pointer arithmetic is independent of the available bytes.
    # Avoid asking the original to decode a short or missing pointer.
    (root / "robert/_pointers").write_bytes(b"x" * 33)
    for cmd in ("#0+++a", "#15+a", "#31+a", "#32+a", "#47-a", "#63-a",
                "#1024++a", "#9223372036854775807+a", "#18446744073709551615+a"):
        compare("robert", "-c", cmd)
    compare("robert", stdin=b"#16+a\n.+a\n.-a\n.-a\n")

    # Languages of the World advances by all declared lengths, but only
    # the bytes available after the header are printed by getentry.
    book = root / "world/sansdata/sandic24.dat"
    for lengths in ((3, 4, 8), (3, 65535, 65535)):
        book.write_bytes(struct.pack(">HHH", *lengths) + b"one")
        for cmd in ("#0+a", "#0++a", "#0p", "#0r", "#0h", "#4+a"):
            compare("ce", "-c", cmd)
        check_index("ce", b"0\tone\n")
    book.write_bytes(world(b"ok", b"", b"") + struct.pack(">HHH", 3, 0, 17) + b"two")
    compare("ce", stdin=b"#0+a\n.p\n.a\n#0++a\n.-a\n")
    check_index("ce", b"0\tok\n8\ttwo\n")

    # OED gettag keeps auxiliary values in positional slots across entries.
    # The fifth key is discarded but its value still writes to slot four.
    first = b"<e><hw>one</hw><s1 num=4 st=obs>test<s1 num st>more</e>"
    second = b"<e><hw>two</hw><s1 num st>again<s1 num=3=7 st=ali>last</e>"
    (root / "oed2index").write_text(f"one\t0\ntwo\t{len(first)}\n")
    (root / "oed2").write_bytes(first + second)
    compare("oed", "-D", "-c", "/.*/P")
    compare("oed", "-D", stdin=b"#0p\n.+p\n.-p\n")
    for text in (b"<s1 num=4 cols=1 cols=2 st=obs cols=ali>test</e>",
                 b"<s1 num=red\0blue st=obs>abc<sn num=1==A>def</e>",
                 b"<s3 num=010>eight<s7n num=" + "字".encode() * 23 + b">wrap</e>",
                 b"<s1 num=" + b"x" * 1001 + b">end</e>",
                 b"<s1 a=" + b"x" * 1001 + b">end</e>",
                 b"<gk>" * 21 + b"ab" + b"</gk>" * 22 + b"</e>",
                 b"<hw>tea&parX", b"<hw>tea&badX", b"<hw>tea<unknown"):
        (root / "oed2").write_bytes(b"<e>" + text)
        compare("oed", "-D", "-c", "#0p")
        compare("oed", "-D", "-c", "#0h")

    # A missing TI leaves the numbered prefix pending. An empty TI flushes
    # that prefix. Their differing columns affect wrapping of the next title.
    title = b"b" * 53 + b" wrap"
    second = b"$$\nTI " + title + b"\n"
    for first, head in ((b"$$\nTX blank title\n", b""),
                        (b"$$\nTI\nTX desc\n", b"\n"),
                        (b"$$\nTI Begin\0stop\nTX next\n", b"Begin\0stop TX next\n"),
                        (b"$$\nTI name\nTX text\0tail\nAB desc\nTX two\n", b"name\n"),
                        (b"$$\nTI name\nCA\nCA role_actor\nTX\nTX two\n", b"name\n")):
        (root / "movie/data").write_bytes(first + second + b"$$\n")
        (root / "movtindex").write_text(f"first\t0\nsecond\t{len(first)}\n")
        for cmd in ("#0p", "#0h", "/.*/H", "/.*/P", "/.*/R"):
            compare("movie", "-c", cmd)
        check_index("movie", b"0\t" + head + f"{len(first)}\t".encode() + title
                    + f"\n{len(first)+len(second)}\t".encode())

    # NUL stops the search for more tags, but soutpiece still prints the
    # remaining field bytes. Unknown tag names go through lib9 formatting.
    for first in (b"me some\0one\ndf rest\n", b"me other\ndf a\0b\nzz unknown\nex end\n",
                  b"me third\n\xffx ignored\ndf word\n", b"me more\nx\0 unknown\nxx end\n"):
        (root / "slang").write_bytes(first + b"me end\n")
        for cmd in ("#0p", "#0r", "#0h"):
            compare("slang", "-D", "-c", cmd)

    # An unclosed pronunciation inhibits output until a closing tag or
    # headword command clears it, even across records and raw commands.
    second = b">H<two>X< hidden >bad< >]< after >bad<\n"
    for first in (b">H<one>X< first >[<hidden\n", b">H<one>X< >{<hidden>bad<\n",
                  b">H<one>X< >[<first >[<second>]< next\n"):
        (root / "fe").write_bytes(first + second + b">H<end>X<\n")
        (root / "feindex").write_text(f"one\t0\ntwo\t{len(first)}\n")
        compare("fe", "-D", "-c", "/.*/P")
        compare("fe", "-D", stdin=b"#0p\n.+r\n.p\n#0p\n.+h\n.r\n")
        compare("fe", "-D", stdin=b"#0p\n.+h\n#0p\n#0++h\n")

    # Reading again after a failed seek can crash the C reader. Check
    # that an empty headword resets inhibition and the port can recover.
    first = b">H<one>X< >[<hidden\n"
    (root / "fe").write_bytes(first + second + b">H<end>X<\n")
    for command in ([nine, "dict"], [nine.with_name("dict")]):
        result = run(command, "-d", "fe", stdin=b"#0p\n#0++h\n#0r\n")
        assert result == (0, b"*one.   **" + first + b"\n*", b"dict: couldn't seek to entry\n"), result

    # The tagged Collins reader consumes the final byte without adding
    # it to an unfinished tag. Diagnostic text uses a 1000-byte buffer.
    for tail in (b">ac", b">bad", b">[", b">" + b"z" * 1003 + b"<rest"):
        (root / "fe").write_bytes(b">H<one>X< a" + tail + b"\n>H<end>X<\n")
        compare("fe", "-D", "-c", "#0p")

    # German unknown numeric symbols use lib9 string formatting before
    # the escape is emitted one byte at a time.
    unknown = (b"\xff", b"\x80x", b"\xa0\xe1", b"\x80", "é".encode(), b"\0")
    (root / "ge").write_bytes(b"\x05h\x06test" + b" ".join(
        b"\xba" + name + b"\xba" for name in unknown) + b" end\r")
    for cmd in ("#0h", "#0p", "#0r"):
        compare("ge", "-c", cmd)
