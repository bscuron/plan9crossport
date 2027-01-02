"""Compare hoc command output and parser diagnostics with installed Plan 9."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

reference = Path(os.environ["PLAN9"]).resolve() / "bin/hoc"
tools = Path(sys.argv[1]).resolve() / "bin"
cases = [
    "proc p() print 11\nprint p()",
    "proc p() print 11\nx=p()",
    "proc p() print 11\np()+1",
    "proc p(x) print x\nif(1) p(2)",
    "proc p(x) print x\nfunc f() return p(1)",
    "proc p(x) if(x>0) { print x p(x-1) }\np(3)",
    "func f() return 1\nf",
    "func f() return 1\nf=2",
    "func f() return 1\n++f",
    "func f(x) return x\nf()",
    "func f(x) return x\nproc f(x) print x\nf(7)",
    "func f(x) return x\nfunc g(f) return f",
    "func f() return g()\nfunc g() return 2\nf()",
    "func f(x) if(x<2) return 1 else return x*f(x-1)\nf(5)",
    "sin()", "sin(1,2)", "sin=3", "read(x+1)", "undefined()",
    "return 8", "if(0) return 7", "if(0) {\nreturn 7\n}",
    "proc p() return 8\np()", "func f() print 1\nf()",
    "func f(sin) return sin", "func sin(x) return x",
    "p+=3\np", "i-=2\ni", "i*=2\ni", "i/=4\ni", "i%=2\ni",
    "x=1\nx/=0\nx", "x/=0\nx", "int(2e10)", 'print "unclosed',
    "q=3\nfunc f(q,q) return q\nf(1,2)\nq",
    "func f(n) if(n<=0) return 1 else return f(n-1)+1\nf(98)",
    "func f(n) {\nif(n<=0) return 1\nreturn n+(2+(3+f(n-1)))\n}\nf(93)",
    "func f(n) {\nfor(i=0;i<=5;i++) if(i==n) return 2*i\nreturn 1\n}\nf(3)\nf(10)",
    "func f(n) {\nwhile(n>0) {\nif(n==7)return n\nn--\n}\nreturn n\n}\nf(10)\nf(1)",
    "proc p(n) if(n) p(n-1) else print 99\np(98)",
    "func f(n) {\nif(n) return f(n-1)\nreturn 1/0\n}\nf(98)",
    "w=1\nw/=0\nabs(w)\nsin(w)\ncos(w)\ntan(w)",
    "w=0\nw/=0\natan(w)\ntanh(w)\nabs(w)",
    "w=-0\nw\nsin(w)\nsqrt(w)\n0*(-1)", "sqrt(-1)", "log(0)",
    "x" * 99 + "=7\n" + "x" * 99, "x" * 100 + "=7", "print " + "y" * 100,
    'print "' + 's' * 99 + '"', 'print "' + 's' * 100 + '"',
    'print "' + r'\t' * 99 + '"', 'print "' + r'\t' * 100 + '"',
    'print "' + 'α' * 50 + '"', 'print "head\0tail"',
    'func f() {\nprint "' + 's' * 100 + '"\n}', 'print "' + 's' * 99,
    "print 42,unknown()", "print 42,1/0",
]


# A name can change type after the referring body has been compiled.
# Active formals temporarily hide that change, including in nested calls.
for definition in ("func x() return 2", "proc x() print 2"):
    for expression in ("x", "++x", "x--", "x=3", "x+=1", "x-=1", "x*=3", "x/=2", "x%=2"):
        cases.append(f"x=1\nfunc f() return {expression}\n{definition}\nf()")
    cases.append(f"func f() return x\n{definition}\nf()")
    cases.append(f"func f() return x=1/0\n{definition}\nf()")
    cases.append(f"func f() return x+=4\nfunc g(x) return f()\n{definition}\ng(4)\nx()\nf()")


# Test both sides of the yacc stack limit independently of the VM stacks.
for prefix, left, right, suffix, limit in (
    ("", "(", ")", "", 147), ("", "!", "", "", 148),
    ("", "1^", "", "", 74), ("", "x=", "", "", 74),
    ("", "sin(", ")", "", 74), ("", "{", "}", "", 74),
    ("", "if(0) ", "", "", 37), ("print 1,", "(", ")", "", 144),
    ("func f() return ", "(", ")", "", 140), ("if(", "(", ")", ") 1", 145),
):
    for n in (limit - 1, limit):
        cases.append(prefix + left * n + "1" + right * n + suffix)


# Empty blocks and control statements still push closing symbols,
# including the empty "end" production following each branch.
for left, right, body, limit in (
    ("{", "}", "{ }", 73),
    ("{", "}", "if(0) 1 else 2", 70),
    ("while(0) ", "", "if(0) 1 else 2", 35),
    ("if(1) 0 else ", "", "0", 21),
    ("if(1) 0 else ", "", 'print "x"', 21),
    ("if(1) 0 else ", "", "if(0) 1 else 2", 20),
    ("!", "", "x=1", 146),
    ("1^", "", "x=1", 73),
    ("!", "", "++x", 147),
    ("!", "", "x++", 147),
):
    for n in (limit - 1, limit):
        cases.append("x=1\n" + left * n + body + right * n)


for expr in ("!x=1", "1^x=1", "1+x=2", "-x=2", "1+x=2*3", "2*y+=3",
             "3+x=y=4", "1+x=2+y=3", "(x)=3", "x++=3"):
    cases.append("x=4\ny=4\n" + expr + "\nx\ny")


for count in (72, 73):
    cases.append("func f(" + ",".join(f"x{i}" for i in range(count)) + ") return x0")


# hoc's 2000-word instruction pool counts operands, STOPs and all
# definitions, including function bodies superseded by later definitions.
for prefix, unit, suffix, boundary in (
    ("", "1+", "1", 666), ("x=", "1+", "1", 665),
    ("print ", "1,", "1", 666), ("print ", '"a",', '"a"', 999),
    ("{\n", "1\n", "}", 667), ("x=1\n", "x+", "x", 499),
    ("", "sin(1)+", "1", 400), ("{", "if(0) 1 ", "}", 223),
    ("func f() return ", "1+", "1\nf()", 665),
    ("", "func f() return 1\n", "1+2", 499),
):
    for n in (boundary - 1, boundary, boundary + 1):
        cases.append(prefix + unit * n + suffix)


def run(exe, args, data):
    result = subprocess.run([exe, *args], cwd=cwd, text=True, input=data,
                            capture_output=True, timeout=5)
    err = result.stderr.replace(str(exe) + ":", "hoc:")
    return result.returncode, result.stdout, err


def check(args, data=""):
    expected = run(reference, args, data)
    for exe, prefix in ((tools / "hoc", []), (tools / "9", ["hoc"])):
        actual = run(exe, prefix + args, data)
        if actual != expected:
            raise AssertionError((args, data, exe, expected, actual))


with tempfile.TemporaryDirectory() as cwd:
    for program in cases:
        check([], program + "\n9\n")
    for args in (["-e", "bad()", "-e", "7"], ["-ebad()"], ["-e", "1/0"], ["-e"]):
        check(args)
    Path(cwd, "first").write_text("x=3\nprint p()\nx=4\n")
    Path(cwd, "second").write_text("x\n")
    check(["first", "second"])
    print("hoc calls, definitions and diagnostic comparisons passed")
