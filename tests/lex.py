"""Compare lex diagnostics and compile both generators' synthetic C scanners."""
from pathlib import Path
from itertools import islice, permutations
import os
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/lex"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()
commands = ((reference,), (nine, "lex"), (nine.with_name("lex"),))
trailer = """
%%
int yywrap(void) { return 1; }
int main(void) { yyin=stdin; yyout=stdout; return yylex(); }
"""


def compare(grammar, *options, scan=None, file="test.l"):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "test.l").write_text(grammar)

        def run(cmd):
            result = subprocess.run([*cmd, *options, file], cwd=root, timeout=10, capture_output=True)
            source = root / "lex.yy.c"
            stdout = result.stdout
            if "-t" in options and scan is not None:
                source.write_bytes(stdout)
                stdout = b""
            generated = source.exists()
            output = None
            if scan is not None:
                subprocess.run(["cc", "-std=c99", "lex.yy.c", "-o", "scanner"], cwd=root,
                               timeout=15, check=True)
                scanner = subprocess.run(["./scanner"], cwd=root, input=scan, timeout=5,
                                         check=True, capture_output=True)
                output = scanner.stdout, scanner.stderr
            if generated:
                source.unlink()
            return result.returncode, stdout, result.stderr, generated, output

        expected = run(commands[0])
        for cmd in commands[1:]:
            actual = run(cmd)
            assert expected == actual, (cmd, grammar, options, expected, actual)


for pattern in ("(ab/c)d", "a(b/c)d", "a(b/c|d)e", "(ab/c)|x", "a/b/c", "a/(b/c)",
                "(a/b)/c", "a/b$", "{D}c", "(xy|ab)/(cd|z)", r"a\/b", '"a/b"', "[a/]b"):
    compare("D a/b\n%%\n" + pattern + ' { printf("<%s>",yytext); }\n. ECHO;' + trailer, "-t",
            scan=b"abcde abc abde abce x xyz abcd abz a/b ab\n")

for args in ((), ("-t",), ("--",), ("-x",), ("-tz",), ("-zt",)):
    compare("", *args, file="missing")
compare("")
compare("", "-t")
compare("foo\n%%\na ;\n%%\n")
compare("%q Bad\n1test foo\nempty  \n%%\n<missing>a ;\n{unknown}b ;\n%%\n")
compare("%%\na/b/c ;\n%%\n", "-Q")
compare("%%" + trailer, "-t", scan=b"abc\nabc\n")
for grammar in ("%%\na {\n", "%%\na { /*", '%%\na { "abc', '%%\na { "abc\n', "%{\nabc\n"):
    compare(grammar)

# Counted repetition binds to the current concatenation, and the finite
# range production behaves differently from the exact and open-ended ones.
for pattern in ("ab{2}", "a[bc]{2}", "a(b){2}", "a(b{2})", "a|b{2}", "x{D}{2}",
                "a{2}b{2}", "a{2}{2}", "ab{2,3}", "ab{2,}", "a{3,1}b", "a{0}b",
                "a{0,0}b", "a{0,2}b", "a{0,}b", "a{1,}b", "a{2}+", "a{2,4}?",
                "a{010}", "a{09}b", "a{4294967295}", "a{4294967295,}", '"ab"+',
                '"ab"*b', '(a/b){2}', '(a/b){1,3}', 'a/b{2}', 'a{2}/b'):
    compare("D [0-9]\n%%\n" + pattern + ' { printf("<%s>",yytext); }\n. ECHO;' + trailer, "-t",
            scan=b"abba abab ababab aab aabaab aaaab b ab abbb abcc x11 x1x2 aa aaa aaaaaaaa\n")
compare("%%\na{0,0} ;\na{4294967295} ;\na{-1} ;\n%%\n")

# The reference expands each finite alternative separately in its
# parse tree. Check exhaustion both during ITER and on the final newline.
for pattern in ("a{501}", "a{502}", "a{501,}", "a{2147483647}", "ab{335}",
                "[ab]{502}", "(a|b){251}", "(a{20}){26}", "a{2,31}", "a{2,32}",
                "a{0,31}", "a{0,32}", "a{32,2}", "a{100,104}"):
    compare("%%\n" + pattern + " ;\n%%\n")
for size in (19, 20, 21, 22, 23):
    compare(f"%e {size}\n%%\na{{11}} ;\n%%\n", "-n")
compare("%e 1100\n%%\na{2,32} ;\n%%\n", "-n")

# A reversed range excludes the lower endpoint unless another entry
# includes it. Lex warns when a range crosses ASCII letter/digit groups.
for pattern in ("[z-a]", "[9-0]", "[a-zA-Z_]", "[A-z]", "[z-A]", "[^Z-A]", "[a-b-c]",
                "[-0-9]", "[a-]", r"[\-a]", r"[\101-\132]", r"[\]-a]", r"[\a]", r"\a"):
    compare("%%\n" + pattern + ' { printf("<%s>",yytext); }\n. ECHO;' + trailer, "-t",
            scan=b"abc xyz ABC XYZ 012389 _-]\\^\x07\n")
compare("%%\n[A-z] {\n ECHO;\n}\n[0-A] ;\n%%\n")

# The original keeps the first duplicate and charges every declaration
# against the fixed table and string pool, including both NULs.
rules = "%%\na ;\n%%\n"
for count in (39, 40, 41):
    compare("X a\n" * count + rules)
for prefix in ("%s A\n", "    int n;\n", "%{\n%}\n"):
    compare(prefix + "X a\n" * 40 + rules)
for n in (6, 7):
    compare(("X " + "a" * 27 + "\n") * 33 + "X " + "b" * n + "\n" + rules)
for n in (90, 91):
    compare("%s " + "A" * n + "\n" + rules)
compare('X a\nX b\n%%\n{X} { printf("<%s>",yytext); }\n. ECHO;' + trailer,
        "-t", scan=b"abab\n")
compare('%s ONE, TWO\n%%\n<INITIAL>a { printf("%d",ONE); BEGIN ONE; }\n'
        '<ONE>b { printf("%d",TWO); BEGIN TWO; }\n<TWO>c { BEGIN INITIAL; }\n. ECHO;' + trailer,
        "-t", scan=b"abcabc\n")

# cpyact stops at the first top-level semicolon or matching closing brace.
# A leading | or || hands the match to the next rule's action.
compare('%%\na ECHO; ECHO;\nb { ECHO; } ECHO;\nc printf(\n  ";}%s", yytext);\n'
        'd /* ; }\n */ putchar(\';\');\ne ||\nf \n |\ng printf("[%s]",yytext);\n'
        'h if (1) { ECHO; } ECHO;\ni \n ECHO;\n. ECHO;' + trailer,
        "-t", scan=b"abcdefghi!\n")
for action in ("ECHO", "/* open", 'printf("open', 'printf(\n "open\n', "putchar('a\n"):
    compare("%%\na " + action)

# Terminal states do not look ahead. Extensible matches push back the
# first nonmatching byte, including the scanner's zero EOF sentinel.
for pattern in (".", "a+", "a", "ab+"):
    compare("%%\n" + pattern + ' {printf("[%s:%d:%d:%d]",yytext,yytchar,'
            '(int)(yysptr-yysbuf),yylineno);}' + trailer, "-t", scan=b"abca\naabbaa")
compare('%%\na { int c=input(); printf("[%d:%d:%d]",c,yytchar,yylineno); }' + trailer,
        "-t", scan=b"a\na\x00ba")
compare('%%\n.+ ECHO;' + trailer, "-t", scan=b"abc\x00def")
compare('%%\na\nb ;' + trailer, "-t", scan=b"abca")
compare('%{\nint yyinput(void);\nvoid yyunput(int);\nvoid yyoutput(int);\n%}\n'
        '%%\na { int c=yyinput(); yyoutput(c); yyunput(c); output(YYNEWLINE); }\n'
        'b { yymore(); printf("%d:%d",yymorfg,YYLMAX); }\n. ECHO;' + trailer,
        "-t", scan=b"a!a\nbc")
compare('%s BODY\n%%\na { BEGIN BODY; printf("%d", (int)YYSTATE); }\n'
        '<BODY>b { BEGIN INITIAL; printf("%d", (int)YYSTATE); }' + trailer,
        "-t", scan=b"abab\n")

# Whitespace belongs to the name. An empty name hands its delimiter
# back to the pattern parser. State masks also apply at line boundaries.
for pattern in ("<INITIAL, A>x", "<INITIAL,A>x", "<,A>x", "<>x", "<INITIAL,>x",
                "<A>^x", "<INITIAL>^x", "<A>x|y", "<INITIAL>^x$", "<A>x$"):
    compare('%s A\n%%\na BEGIN A;\nb BEGIN INITIAL;\n' + pattern +
            ' { printf("[%s]",yytext); }\n. ECHO;' + trailer, "-t",
            scan=b"xxxya\nxxxybx,yx\nx\nax\nx\n>x,A>x\n")

# The 256-byte pool reuses identical, ordered, NUL-terminated lists.
names = "ABCDEFGH"
groups = list(islice(permutations(names, 5), 42))
for last in ("ABC", "ABCD", "AABC", "XXXA"):
    cases = [groups[0]] + groups + [last]
    compare("%s " + ",".join(names) + "\n%%\n" +
            "".join("<" + ",".join(group) + ">a ;\n" for group in cases) + "%%\n")
