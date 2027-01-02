"""Compare the seven pinned awk scripts under a private working directory."""
from pathlib import Path
from tempfile import TemporaryDirectory
import difflib
import os
import subprocess

plan9 = Path(os.environ.get("PLAN9", "../plan9port")).resolve()
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()
env = dict(os.environ, PLAN9=str(plan9), LC_ALL="C", winid="test")


def compare(script, files, *options):
    def run(command):
        # The installation log script writes to /dev/stdout and /dev/stderr.
        # Regular files keep those descriptors reopenable on all Unix hosts.
        with (tmp / "out").open("wb") as out, (tmp / "err").open("wb") as err:
            result = subprocess.run(
                [*command, *options, "-f", plan9 / script, *files],
                cwd=tmp, env=env, stdin=subprocess.DEVNULL,
                stdout=out, stderr=err, timeout=90,
            )
        return result.returncode, (tmp / "out").read_bytes(), (tmp / "err").read_bytes()

    status, stdout, stderr = run([plan9 / "bin/awk"])
    assert status == 0 and stdout, (script, status, stderr[:300])
    for command in ([nine, "awk"], [nine.with_name("awk")]):
        actual, out, err = run(command)
        assert status == actual, (command, script, actual, err[:300])
        for stream, want, got in [("stdout", stdout, out), ("stderr", stderr, err)]:
            if got != want:
                delta = difflib.diff_bytes(
                    difflib.unified_diff, want.splitlines(True), got.splitlines(True)
                )
                raise AssertionError((command, script, stream, b"".join(delta)[:600]))


with TemporaryDirectory() as path:
    tmp = Path(path)
    rows = ["alpha or beta", "problematico, a, ci, che", "blank", "(or)", "a(b)c"]
    (tmp / "raw").write_text("".join(f"{i}\t{rows[i % len(rows)]}\n" for i in range(5000)))
    for name in ["rev", "t", "comfix", "canonind"]:
        compare(f"src/cmd/dict/{name}.awk", ["raw"], "-F\t")
        assert not (tmp / "junk").exists()

    (tmp / "venti").write_text(
        "1234/2023 06:07:08 arena1 (5-10)\n"
        "1234/2023 06:07:08 arena1: 0 used mirrored\n"
        "1234/2023 06:07:10 arena2 (11-20)\n"
        "1234/2023 06:07:15 arena2: 120 used mirrored\n"
        "1234/2023 06:07:16 arena3 (21-30)\n"
        "1234/2023 06:07:16 arena3: extra status information\n"
    )
    compare("src/cmd/venti/srv/mirror-log.awk", ["venti"])

    (tmp / "install").write_text(
        "* Installing\n\tlog starts\ncd src/lib9; mk install\n"
        "9c file.c\nfile.c:23: error\ndiagnostic details\ncd src\n"
        "mk install\nnothing to see\n"
    )
    compare("dist/isum.awk", ["install"])

    # Keep the checker's directory traversal, source list and tools local.
    (tmp / "bin").mkdir()
    (tmp / "bin/echo").touch()
    (tmp / "lib").mkdir()
    for section in "13478":
        directory = tmp / f"man/man{section}"
        directory.mkdir(parents=True)
        (directory / "INDEX").write_text("echo echo.1\n")
    pages = []
    for name in ["cal", "comm", "cmp", "echo", "fmt", "look", "sleep", "sort"]:
        page = Path("man/man1") / (name + ".1")
        (tmp / page).write_bytes((plan9 / page).read_bytes())
        pages.append(page)
    compare("dist/checkman.awk", pages)

    # The reference includes argv[0] in diagnostics. Compare everything
    # following that path, including source location, exit status and output.
    for script in [
        'BEGIN { print "before"; if (0) print 1 > "output" }',
        'BEGIN { print 1 >> "output" }',
        'BEGIN { print 1 | "cat" }',
        'BEGIN { "cat" | getline x }',
        'BEGIN{\np="["\nprint match("a",p)\n}',
        '{p="a|"; print $0 ~ p}',
        '{p="["; gsub(p,"x")}',
        'BEGIN{p="' + '(' * 25 + 'x' + ')' * 25 + '"; print match("x",p)}',
        'BEGIN{p="' + 'x' * 512 + '"; print match("x",p)}',
        'BEGIN{p="' + 'x' * 509 + '()"; print match("x",p)}',
        'BEGIN{p="' + 'x' * 510 + r'\\x41"; print match("x",p)}',
        # Constants fail before BEGIN, even inside unreachable code.
        'BEGIN { print "before"; if (0) print "x" ~ /[/ }',
        'function unused() { return /[/ }\nBEGIN {print 1}',
        '/[/ { print $1 }',
        'BEGIN { print /[a/b]/ }',
        'BEGIN { if (0) gsub(/[/, "x", a); print 1 }',
        'BEGIN{if(0)print match("x",/[/ || 1)}',
        'BEGIN { print match("x","["); print "after" }',
        'BEGIN { print "x" !~ "["; print 1 }',
        'BEGIN { print "x" ~ "["\n}',
        'BEGIN { split("x",a,/[/); print 1 }',
        'BEGIN { print /' + 'x' * 512 + '/ }',
        'BEGIN{print 3/0}',
        'BEGIN{\nx=1\nprint x/0\n}',
        '{print 1%0}',
        '{print $-2}',
        '{x="foo"; print $x}',
        '{print $("bad")}',
        '{print $(x)}',
        '{print $($2)}',
        '{a["key"]="abc";print $(a["key"])}',
        '{print $("x" "y")}',
        'BEGIN{FS="' + 'x' * 100 + '"}{print NF}',
        '{FS="' + 'β' * 50 + '"}',
    ]:
        def check_error(command):
            result = subprocess.run(
                [*command, "-safe", script], cwd=tmp, env=env,
                input=b"1\n", capture_output=True, timeout=10,
            )
            assert result.returncode == 2 and result.stdout == b"", (command, script, result)
            assert not (tmp / "output").exists()
            return result.stderr.split(b"awk: ", 1)[-1]

        expected = check_error([plan9 / "bin/awk"])
        for command in ([nine, "awk"], [nine.with_name("awk")]):
            actual = check_error(command)
            assert expected == actual, (script, expected, actual)

    # Compare redirected file bytes too. Each invocation starts with an
    # empty directory so append, truncation and failed opens are observable.
    for script in [
        'BEGIN{x=1;print ++x > ("file" ++x);print x}',
        'BEGIN{x=1;printf "%d",++x > ("file" ++x);print x}',
        'BEGIN{print 1 > "x"; print 2 >> "x";close "x";print 3 >> "x"; print 4 > "x"}',
        'BEGIN{print "abc" > "x";print (getline y < "x"),y;close "x";print fflush("x");print "new" > "x"}',
        'BEGIN{print "a" > "/dev/stdout";print "b" >> "/dev/stdout";print "c" > "/dev/stderr"}',
        'BEGIN{print (getline y < "-"),y;getline;print NR,FNR,$0;print (getline z < "/dev/stdin"),z}',
        '{getline y < "-";print NR,FNR,$0,y}',
        'BEGIN{print (getline y < "missing"),y}',
        'BEGIN{print (getline y < "")}',
        'BEGIN{print 1 > ""}',
        'BEGIN{print (1/0) > "missing/child"}',
        'BEGIN{printf "%s",1/0 > "missing/child"}',
        'BEGIN{print "abc",1/0 > "x"}',
        'BEGIN{for(i=1;i<=18;i++)print i > ("x" i)}',
        'BEGIN{for(i=1;i<=17;i++)print i > ("x" i);print 99 >> "x1";close("x2");print 18 > "x18"}',
        'BEGIN{for(i=1;i<=17;i++)print i > ("x" i);print (getline x < "missing")}',
    ]:
        def redirected(command):
            with TemporaryDirectory(dir=tmp) as work:
                result = subprocess.run(
                    [*command, script], cwd=work, env=env, input=b"a\nb\nc\n",
                    capture_output=True, timeout=10,
                )
                stderr = result.stderr.replace(os.fsencode(plan9 / "bin/awk"), b"awk")
                files = {p.name: p.read_bytes() for p in Path(work).iterdir()}
                return result.returncode, result.stdout, stderr, files

        expected = redirected([plan9 / "bin/awk"])
        for command in ([nine, "awk"], [nine.with_name("awk")]):
            actual = redirected(command)
            assert expected == actual, (script, command, expected, actual)

    # The -f reader can span a token across files or take its source from
    # standard input. -V exits before any pending source files are opened.
    (tmp / "first").write_bytes(b"BEG")
    (tmp / "second").write_bytes(b"IN{print 73}")
    (tmp / "badre").write_bytes(b'BEGIN{\n print /a|/\n}')
    (tmp / "newline").write_bytes(b'BEGIN{print /abcdefghijk\n}')
    (tmp / "eof").write_bytes(b'/[')
    (tmp / "duplicate").write_bytes(b'function f(a,b,\n a){\n print a\n}\n')
    (tmp / "badcall").write_bytes(b'function f(x){\n return substr(x)\n}\n')
    (tmp / "badjump").write_bytes(b'function f(){\n nextfile\n}\nBEGIN{ print "before" }')
    for options in [
        ('function f(){next} BEGIN{print 1}',),
        ('function f() { if (0) nextfile } BEGIN{print 1}',),
        ('function f(){next;\nprint 1\n} BEGIN {print 1}',),
        ('BEGIN{print "before";if(0)break}',),
        ('BEGIN{if(0) continue;print "a"}',),
        ('BEGIN{break;\n print 1\n}',),
        ('BEGIN{while(0){break};break}',),
        ('BEGIN{return 5}',), ('BEGIN{return 1\n}',), ('-f', 'badjump'),
        ('BEGIN{do{if(++i<2)continue;break}while(i<3);print i}',),
        ('BEGIN{a[1]=2;for(k in a){if(k)continue;break};print k}',),
        ('BEGIN{for(i=0;i<4;i++){if(i==1)continue;if(i==3)break;print i}}',),
        ('BEGIN{print 1;next}END{print 3}',),
        ('BEGIN{getline x;nextfile}END{print 3}', 'first', 'second'),
        ('END{print 1;next;print 2}',), ('{next}END{print NR,FNR}',),
        ('{print 1/0}', '-'), ('{NR=0; print 1/0}',), ('{FNR=0; print 1/0}',),
        # Existing arrays are shared, scalar promotions are copied back
        # on normal return, and omitted locals are private.
        ('function f(a){a[1]=5;print length(b)} BEGIN{f(b);print length(b)}',),
        ('function f(a){a[1]=5;print length(b)} BEGIN{f(b);print b[1]}',),
        ('function f(a){a[1]=5;print length(b)} BEGIN{b=42;f(b);print length(b)}',),
        ('function f(a,b){a[1]=1;b[2]=2} BEGIN{f(c,c);print length(c)}',),
        ('function f(a,b){a[1]=1;b[2]=2} BEGIN{c[3]=3;f(c,c);print length(c)}',),
        ('function f(a){a[1]=5} function g(b){f(b)} BEGIN{g(c);print length(c)}',),
        ('function f(a){print length(a);a[1]=5} BEGIN{f();f()}',),
        ('function f(x){x[2]=8;exit 3} BEGIN{f(b)}END{print length(b)}',),
        ('function f(x){x[2]=8;exit 3} BEGIN{b[4]=7;f(b)}END{print length(b)}',),
        ('function f(){exit 7} {print f();print 1} END{print NR}',),
        ('function f(){exit 9} function g(){return f()} BEGIN{print "a",g()}END{print "end"}',),
        ('function f(x){return x} BEGIN{\n print f(++i,++i),i\n}',),
        ('function f(){} BEGIN{print f(++i),i}',),
        ('function f(x){return x} BEGIN{print f(' + ','.join(['1'] * 50) + ')}',),
        ('function f(x){return x} BEGIN{print f(f)}',),
        ('BEGIN{print missing()}',), ('{x=missing(++i)}',),
        ('BEGIN{x=1;x[2]=3}',), ('BEGIN{x[2]=3;print x}',),
        ('BEGIN{x[2]=3;print x+1}',),
        # Keep a live cell across side effects and resolve subscripts once.
        ('BEGIN{a[0]=4;print a[i++]++,i,a[0],a[1]}',),
        ('BEGIN{a[1,1]=4;print ++a[++i,++j],i,j,a[1,1]}',),
        ('BEGIN{i=1;a[1]=3;a[2]=9;print (a[i++] += i++),i,a[1],a[2]}',),
        ('BEGIN{i=1;a[1]=4;print (a[i++] += i),i,a[1]}',),
        ('BEGIN{i=1;a[i++]=i;print i,a[1];i+=i++;print i}',),
        ('BEGIN{a[0]="abc";print sub(/a/,"x",a[i++]),i,a[0]}',),
        ('BEGIN{a[0]="aaa";print gsub(/a/,++i,a[i++]),i,a[0]}',),
        ('BEGIN{x="a";print x (x="b");print (x==(x="c")),x}',),
        ('BEGIN{i=1;print (i==i++),i;print i+i++,i}',),
        ('BEGIN{x=1/3;CONVFMT="%.2f";print (x=="z");CONVFMT="%.5f";print x ""}',),
        ('BEGIN{x=1/3;CONVFMT="%.2f";print (x~/^0/);CONVFMT="%.5f";print x ""}',),
        ('{i=1;print $(i++)++,i,$0}',),
        ('{i=1;print gsub(/E/,"x",$(i++)),i,$0}',),
        ('BEGIN{x=1;x/=0}',), ('BEGIN{x=1;x%=0}',),
        ('BEGIN{print 1%0.1,9.9%3.3;x=1;x%=0.1;print x}',),
        # Formal declarations have a narrower grammar than call arguments.
        # The empty varlist also permits one comma before the first name.
        ('func f(,x,\n y)\n{return x+y} BEGIN{print f(3,4)}',),
        ('function f(a,a) {print a} BEGIN{print "not run"}',),
        ('function f(a,b,a) {\n print b\n}\n',),
        ('function f(a,a){\n',), ('-f', 'duplicate'), ('-f', '-', '-f', 'duplicate'),
        ('function f(){}\nfunc f(x) {print x}',),
        ('BEGIN{f[1]=0}\nfunction f(x){return x}',),
        ('function sqrt(x){return x}',), ('func f(NF){}',), ('func f(length){}',),
        ('function f(x,x+1){}',), ('func f(x,1){}',), ('func f(x[1]){}',),
        ('function f(x,){}',), ('func f(a) print a',), ('func f()',),
        # Fixed-arity calls are grammar productions. Invalid invocations
        # must fail before any BEGIN actions, even inside unused functions.
        ('BEGIN{print "before";if(0)print index("abc", /b/)}',),
        ('function f(x){return index(x,/[/)} BEGIN{print 7}',),
        ('{print index("a",(/a/)),index("a",/a/==0)}',),
        ('BEGIN{print index("a","a",3)}',), ('BEGIN{print match("a",/a/,a)}',),
        ('BEGIN{print substr("abc")}',), ('BEGIN{print substr(a,1,2,3)}',),
        ('BEGIN{print sprintf()}',), ('BEGIN{print split("x")}',),
        ('BEGIN{print split("x",x[1])}',), ('BEGIN{print split("x","a")}',),
        ('BEGIN{print sub(/x/,"y","x")}',), ('BEGIN{gsub(/x/,"y",3)}',),
        ('BEGIN{sub(/x/,"y",foo+1)}',), ('BEGIN{print sub(/x/)}',),
        ('BEGIN{print match(,x)}',), ('BEGIN{print substr(a,)}',),
        ('substr(1){print 2}',), ('-f','badcall'), ('-f','-', '-f','badcall'),
        # EOF supplies a slash. A bare newline inside a regexp is a
        # syntax error, with its own line and function context.
        ("/",), ("/BEGIN",), ("$1 ~ /BEGIN",), ("/absent",), ("/[",),
        ("-f", "eof"), ("-f", "newline"), ("-f", "-", "-f", "newline"),
        ("/abcdefghijk\n{print}",), ("/abc/\n/xyz\n",),
        ("function f(){print /abcdefghij\n}",),
        ("BEGIN{print /abcdefghij\n",), ("BEGIN{print /abc }",),
        ("BEGIN{ if (1) {print /abc } }",), ("($1 ~ /foo",),
        ('BEGIN{print match("x",/bad)}',), ('BEGIN{print match("x",/bad',),
        ('BEGIN{print /a\\\nb/;print 1/0}',),
        ("-f", "badre"), ("-f", "-", "-f", "badre"),
        ('BEGIN { print "before"; if (0) sub("[", "x", a) }',),
        ('BEGIN { if (0) split("x",a,"["); print "ok" }',),
        (), ("--",), ("-safe",), ("-d",), ("-s",), ("-F",), ("-v",), ("-f",),
        ("{print}", "missing"), ("1\n2\n", "missing"),
        ("{print}", "first", "missing"), ("BEGIN {FS=\":\"}\n1", "missing"),
        ("-fmissing",), ("-f", "missing"), ("-f", "missing", "-V"),
        ("-f", "missing", "-Z"), ("-f", "."), ("-f", "-"), ("-f", "-", "-f", "missing"),
        ("-f", "first", "-f", "second"), ("-fignored", "-"),
        ("-F", "", "{print NF}"), ("-F:", "-F", "", "BEGIN{print FS}"),
        ("-F:", "-v", "FS=,", "BEGIN{print FS}"), ("-Ft", "BEGIN{print FS}"),
        ("-v", "x=41", "BEGIN{print x+1}"), ("-v", "x==42", "BEGIN{print x}"),
        ("-v", r"x=\x41\t\a\v\101\8\000tail", "BEGIN{print x}"),
        (r"-F\x41", "BEGIN{print FS}"), ("{print x}", r"x=\x41"),
        ("-vx=42", "BEGIN{print x}"), ("-v", "bad", "BEGIN{print 1}"),
        ("-Z", "-unknown", "BEGIN{print 2}"), ("-mx1", "BEGIN{print 1}"),
        ("-mr256", "-mf", "64", "BEGIN{print 3}"),
        ('BEGIN{printf "%q %08z %+11F",42,7,1/3}',),
        ('BEGIN{printf "%*.*q",2,3,42}',),
        ('BEGIN{printf "%q"}',),
        ('BEGIN{printf "%d %d",1}',),
        ('{print sprintf("%d %d",NR)}',),
        # Check warning context, return values and side effects together.
        ('BEGIN{print atan2(),atan2(5)}',),
        ('{print atan2(1),length("abc",++i),i}',),
        ('BEGIN{print int(7,++i),i,atan2(1,1,++i),i}',),
        ('BEGIN{print fflush("never"),fflush(""),fflush("/dev/stdout"),fflush("/dev/stdin")}',),
        ('BEGIN{print "abc" > "flush";print fflush("flush");close("flush");print fflush("flush")}',),
    ]:
        def check_options(command):
            result = subprocess.run(
                [*command, *options], cwd=tmp, env=env, input=b"BEGIN{print 5}\n",
                capture_output=True, timeout=10,
            )
            stderr = result.stderr.replace(os.fsencode(plan9 / "bin/awk"), b"awk")
            return result.returncode, result.stdout, stderr

        expected = check_options([plan9 / "bin/awk"])
        for command in ([nine, "awk"], [nine.with_name("awk")]):
            actual = check_options(command)
            assert expected == actual, (command, options, expected, actual)
