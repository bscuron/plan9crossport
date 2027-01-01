"""Compare yacc diagnostics, token headers and compiled synthetic parsers."""
from pathlib import Path
import os
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/yacc"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()
commands = ((reference,), (nine, "yacc"), (nine.with_name("yacc"),))


def report(path):
    # The final table-packing and memory statistics are generator-specific.
    data = path.read_bytes()
    marker = b"conflicts reported\n"
    return data[:data.index(marker) + len(marker)]


def compare(grammar, args=("-d", "-S", "test.y"), execute=False):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "test.y").write_text(grammar)

        def run(command):
            result = subprocess.run([*command, *args], cwd=root, capture_output=True, timeout=10)
            header = output = debug = verbose = None
            if result.returncode == 0:
                header = (root / "y.tab.h").read_bytes()
                if any(arg.startswith("-D") for arg in args):
                    debug = (root / "y.debug").read_bytes()
                if "-v" in args:
                    verbose = report(root / "y.output")
                if execute:
                    subprocess.run(["cc", "-std=c99", "y.tab.c", "-o", "parser"], cwd=root,
                                   timeout=20, check=True)
                    parser = subprocess.run(["./parser"], cwd=root, capture_output=True,
                                            check=True, timeout=5)
                    output = parser.stdout, parser.stderr
            elif execute:
                raise AssertionError((command, result.stderr))
            for path in ("y.tab.c", "y.tab.h", "y.debug", "y.output", "parser"):
                (root / path).unlink(missing_ok=True)
            return result.returncode, result.stdout, result.stderr, header, debug, verbose, output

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
# Rules can be unreachable or lose every conflict after precedence.
for grammar in (
    "%%\nx: | 'a' x ;\ny: | 'c';\n",
    "%token A B C\n%nonassoc '+'\n%%\nstart : X | Y | start '+' start | start B start ;\nX: A; Y: A; dead: C;\n",
    "%%\ns: 'a' { ; } 'b' | error 'c';\n",
    "%%\ns: 'a' | 'a' | 'a' ;\n",
    "%%\ns: x 'b' | 'a' 'b'; x: 'a';\n",
):
    compare(grammar, ("-d", "-v", "-S", "test.y"))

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
            result = subprocess.run([*command, "-s", "sample", "-D4", "-v", path], cwd=tmp,
                           capture_output=True, check=True, timeout=15)
            actual = debug.read_bytes(), report(Path(tmp) / "sample.output"), result.stdout
            if command == commands[0]:
                expected = actual
            else:
                assert actual == expected, (name, command)
            debug.unlink()

# The yacc skeleton restores semantic values and error counters when a
# generated parser finishes normally. User YYACCEPT/YYABORT bypass that path.
for rules, tokens in (
    ("s: N ;", "N"),
    ("s: N ;", "'?'"),
    ("s: N { YYACCEPT; };", "N"),
    ("s: N { YYABORT; };", "N"),
    ("s: N { YYERROR; } | error { printf(\"recover %d %d\\n\", $1, yynerrs); };", "N"),
    ("s: N error N { printf(\"recover %d %d\\n\", $2, yynerrs); };", "N, '?', N"),
    ("s: expr ';' | error ';'; expr: N {puts(\"reduced\");} | N '+' N;", "N, '?', ';'"),
    ("s: expr ';' | error ';'; expr: N {puts(\"reduced\");} | N '+' N;", "N, '+', N, ';'"),
    ("s: e | error; e: N | e '<' e { puts(\"comparison\"); };", "N, '<', N, '<', N"),
):
    scanner = r"""
%%
extern int yyerrflag, yynerrs;
int yylex(void) {
    static int tokens[] = { TOKENS, 0 };
    static int i;
    yylval = i + 10;
    return tokens[i++];
}
void yyerror(char *s) { puts(s); }
int main(void) {
    int result;
    yylval=1; yyval=2; yynerrs=3; yyerrflag=4;
    result=yyparse();
    printf("%d: %d %d %d %d\n", result, yylval, yyval, yynerrs, yyerrflag);
    return 0;
}
"""
    compare(prologue + "%token N\n%nonassoc '<'\n%%\n" + rules + "\n" +
            scanner.replace("TOKENS", tokens), execute=True)

# Quoting style does not distinguish literals, but different spellings
# with the same numeric code meet only in the scanner translation tables.
for literal in (r"'\0'", r"'\00'", r"'\000'", r"'\1234'", r"'\198'", r"'\a'",
                r"'\9'", r"'\x20'", r"'\n1'", r"'\777'", r"'\101'", r"'\\'"):
    compare("%%\ns: " + literal + "\n ;\n")
    compare("%token " + literal + "\n%%\ns: ;\n")
compare("""%%\ns: "x" | 'x';\n""", ("-d", "-D4", "-S", "-v", "test.y"))
compare("""%left 'x'\n%%\ns: "x" %prec "x";\n""", ("-d", "-D4", "-S", "test.y"))
compare("%token A 57345 B 57344 C 65 D 65\n%%\ns: A | B | C | D | D;\n")
for code in (65, 57350, 1024):
    compare(prologue + f"%token A {code} B {code}\n%%\n" +
            "s: A {puts(\"first\");} | B {puts(\"last\");};\n%%\n" +
            "int yylex(void) { static int i; return i++ ? 0 : A; }\n"
            "void yyerror(char *s) { puts(s); }\nint main(void) { return yyparse(); }\n",
            execute=True)
compare(prologue + r"""%%
s: '\101' 'π' '\t' '\\' {puts("matched");};
%%
int yylex(void) { static int i, t[] = {65, 960, 9, 92, 0}; return t[i++]; }
void yyerror(char *s) { puts(s); }
int main(void) { return yyparse(); }
""", execute=True)

# Empty literals can take code zero or a private token code according
# to the last name that wrote byte two of the shared yacc token buffer.
for prefix in ("", "A", "AB", "ABC", "'x'", "'xy'", "AB C", "ABC D", "'xy' 'x'"):
    compare("%token " + prefix + " '' B\n%%\ns: ;\n")
for name in ("a", "ab", "abc"):
    compare('%%\n' + name + ': "" | \'x\';\n', ("-d", "-D4", "-S", "-v", "test.y"))
for grammar in (
    "%%\ns: 'x' %prec '+';\n", "%%\ns: 'x' %prec '';\n",
    "%left 'x'\n%right \"x\"\n%%\ns:'x';\n",
    "%token <n> 'x'\n%token <n> \"x\"\n%%\ns:;\n",
    "%token <n> 'x'\n%type <y> 'x'\n%%\ns:;\n",
):
    compare(grammar)
compare(prologue + r"""%token '' N
%%
s: "" N { puts("matched"); };
%%
int yylex(void) { static int i, t[] = {N-1, N, 0}; return t[i++]; }
void yyerror(char *s) { puts(s); }
int main(void) { return yyparse(); }
""", execute=True)

# yychar is the one-based terminal number. A default reduction with
# a competing shift makes the pending lookahead visible to the action.
for lookahead in ("0", "-1", "N", "'!'", "'?'", "1024", "57344"):
    compare(prologue + r"""%token X N HIGH 1024
%%
s: item | item N | item '!' | item HIGH ;
item: X { printf("%ld %s\n", yychar, yytokname(yychar)); } | X '.' ;
%%
int yylex(void) { static int i, t[] = {X, NEXT, 0}; return t[i++]; }
void yyerror(char *s) { puts(s); }
int main(void) { printf("result %d\n", yyparse()); return 0; }
""".replace("NEXT", lookahead), ("-d", "-S", "-D0", "test.y"), execute=True)
compare(prologue + r"""%token X
%%
s: item | item '!' {puts("shifted");} ;
item: X { printf("%ld %s\n", yychar, yytokname(yychar)); yychar=YYEOFCODE; } | X '.' ;
%%
int yylex(void) { static int i, t[] = {X, '!', 0}; return t[i++]; }
void yyerror(char *s) { puts(s); }
int main(void) { return yyparse(); }
""", execute=True)

# In argument mode YYARG precedes the prologue in the C file, but the
# header contains only the caller's structure, union and token defines.
for args in (("-a", "-d", "-S", "test.y"), ("-d", "-S", "test.y")):
    compare("%token A\n%{\nint x=A;\n%}\n%token A 100\n%%\ns:A;\n", args)
    compare("%token A\n%{\nint x=A;\n%}\n%union\n{ int n; }\n%token <n> B\n%%\ns:A B;\n", args)
    compare("%union {int n;\n", args)
compare(r"""%token A
%{
#include <stdio.h>
#ifndef YYARG
#error missing YYARG
#endif
struct Yyarg;
int yyparse(struct Yyarg *);
static int first = A;
%}
%token B
%%
%{
static int done(struct Yyarg *p) {return p->yynerrs;}
%}
s: A B { $$ = $1*10+$2; } | A error B { yyerrok; $$ = $1+$3; };
%%
int yylex(struct Yyarg *p) {
    int **cursor = p->arg;
    p->yylval++;
    return *(*cursor)++;
}
void yyerror(char *s) { puts(s); }
int main(void) {
    int input[] = {first,B,0,first,'?',B,0}, *cursor=input;
    struct Yyarg p = {0};
    p.arg = &cursor;
    for(int i=0; i<2; i++){
        int result=yyparse(&p);
        printf("%d %d %d %d %d\n", result, p.yyval, p.yylval, done(&p), p.yyerrflag);
    }
    return 0;
}
""", ("-a", "-d", "-S", "test.y"), execute=True)
