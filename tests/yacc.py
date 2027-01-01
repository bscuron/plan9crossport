"""Compare yacc diagnostics, token headers and compiled synthetic parsers."""
from pathlib import Path
import os
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/yacc"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()
commands = ((reference,), (nine, "yacc"), (nine.with_name("yacc"),))


def compare(grammar, args=("-d", "-S", "test.y"), execute=False):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "test.y").write_text(grammar)

        def run(command):
            result = subprocess.run([*command, *args], cwd=root, capture_output=True, timeout=10)
            header = output = debug = None
            if result.returncode == 0:
                header = (root / "y.tab.h").read_bytes()
                if any(arg.startswith("-D") for arg in args):
                    debug = (root / "y.debug").read_bytes()
                if execute:
                    subprocess.run(["cc", "-std=c99", "y.tab.c", "-o", "parser"], cwd=root,
                                   timeout=20, check=True)
                    parser = subprocess.run(["./parser"], cwd=root, capture_output=True,
                                            check=True, timeout=5)
                    output = parser.stdout, parser.stderr
            elif execute:
                raise AssertionError((command, result.stderr))
            for path in ("y.tab.c", "y.tab.h", "y.debug", "parser"):
                (root / path).unlink(missing_ok=True)
            return result.returncode, result.stdout, result.stderr, header, debug, output

        expected = run(commands[0])
        for command in commands[1:]:
            actual = run(command)
            assert expected == actual, (grammar, args, command, expected, actual)


for grammar in (
    "", "%token A\n", "%FOO A\n%%\ns:A;\n", "%{ int n;\n", "%%\n", "%%\nx A;\n",
    "%token A\n%%\nA:A;\n", "%%\ns:q w;\n", "%%\ns:a;\na:s;\n",
    "%left A\n%right A\n%%\ns:A;\n", "%type a\n%%\ns:;\n", "%start 3\n%%\na:;\n",
    "%%\ns: %prec A;\n", "%%\ns: %prec ;\n", "%%\ns: %prec s;\n",
    "%%\ns: { $$=$1; };\n", "%%\ns: { $$=$X; };\n", "%%\ns: { $$=2;\n",
    "%token A B\n%%\ns:A { $$=$B; };\n", "%token A\n%%\ns:A { $$=$A#2; };\n",
    "%token A\n%%\ns:A { $$=$A#z; };\n", "%type <n> s\n%%\ns:;\n",
    "%type <n> s\n%%\ns:'x';\n", "%type <n> s\n%%\ns:'x' {$$=$1;};\n",
    "%token <n> A\n%type <n> s\n%%\ns:A {$$=$0;};\n", "%%\ns: /* bad\n",
    "%%\ns:'a;\n", "%token A-B\n%%\ns:A-B;\n",
    "%0 A\n%< '+'\n%> '*'\n%2 '~'\n%%\ns: A | s '+' s | '~' s %= '*' ;\n",
):
    compare(grammar)
for args in ((), ("-k",), ("absent",)):
    compare("", args)

prologue = r"""\{
#include <stdio.h>
int yyparse(void);
int yylex(void);
void yyerror(char *);
int answer;
\}
"""
trailer = r"""
%%
int yylex(void) {
    static int i;
    if (i == 2) return 0;
    yylval = ++i;
    return N;
}
void yyerror(char *s) { puts(s); }
int main(void) {
    if (yyparse()) return 1;
    printf("%d\n", answer);
    return 0;
}
"""
compare(prologue + "\\ToKen N 0101\n\\\\\npair: N N = answer = $N*10+$N#2;\n" + trailer,
        execute=True)
compare(prologue + "%0 N\n%%\ns: N N = { /* ; */ answer = $N#2*10+$N; }\n" + trailer,
        execute=True)

# Compare debug token/state tables separately from verbose reports.
for level in (0, 1, 2, 3, 4, "TRACE_LEVEL"):
    grammar = prologue + "%token N\n%%\ns: list ; list: list N | N;\n" + trailer
    compare(grammar.replace("int answer;", "#define TRACE_LEVEL 4\nint answer;"),
            ("-d", "-S", "-D", str(level), "test.y"), execute=True)

for body, tokens in (
    ("%left '+'\n%%\ne: N | e '+' e | '(' e ')';", "N, '+', N"),
    ("%%\ns: 'a' 'b' | ;", "'a', 'b'"),
    ("%%\ns: 'a' { ; } 'b';", "'a', 'b'"),
    ("%%\ns: N | error N;", "'x', N"),
):
    scanner = """
%%
int yylex(void) {
    static int tokens[] = { TOKENS, 0 };
    static int i;
    return tokens[i++];
}
void yyerror(char *s) { puts(s); }
int main(void) { return yyparse(); }
"""
    compare(prologue + "%token N\n" + body + scanner.replace("TOKENS", tokens),
            ("-d", "-S", "-D4", "test.y"), execute=True)

# Check state numbering and closure order on larger grammars too.
for name in ("eqn/eqn", "pic/picy", "tpic/picy", "lex/parser", "awk/awkgram", "grap/grap"):
    path = reference.parent.parent / "src/cmd" / (name + ".y")
    if not path.is_file():
        continue
    with tempfile.TemporaryDirectory() as tmp:
        debug = Path(tmp) / "sample.debug"
        for command in commands:
            subprocess.run([*command, "-s", "sample", "-D4", path], cwd=tmp,
                           capture_output=True, check=True, timeout=15)
            if command == commands[0]:
                expected = debug.read_bytes()
            else:
                assert debug.read_bytes() == expected, (name, command)
            debug.unlink()
