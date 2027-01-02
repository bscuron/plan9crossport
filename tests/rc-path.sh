#!/bin/sh
# Compare search order against rc without changing the caller's PATH.
set -eu
bin=$(cd "${1:-zig-out/bin}" && pwd)
tmp=$(mktemp -d)
trap 'rm -f "$tmp"/redirect/* "$tmp"/one/cat "$tmp"/one/9.rc "$tmp"/two/cat "$tmp"/ref "$tmp"/out; rmdir "$tmp/one" "$tmp/two" "$tmp/redirect" "$tmp"' EXIT
cd "$tmp"
mkdir one two redirect
for dir in one two; do
    printf '#!/bin/sh\necho "%s $*"\n' "$dir" > "$dir/cat"
    chmod +x "$dir/cat"
done
echo 'tag=private' >one/9.rc
for script in \
    'path=(one two); cat a b' \
    'path=(two one); cat x | /bin/cat' \
    'path=(one); path=(two) cat temp; cat permanent' \
    'PATH=two:one; cat abc; /bin/echo $path $PATH' \
    'PATH=:one::; /bin/echo $#path $path $PATH' \
    'path=(one /bin); . 9.rc; echo $tag' \
    'path=(one two); cd two; ./cat here' \
    'path=(); cd one; cat empty' \
    'path=(one); exec cat end'
do
    "$PLAN9/bin/rc" -c "$script" >ref
    "$bin/9" rc -c "$script" >out
    cmp ref out || { echo "$script"; cat ref out; exit 1; }
done
for script in \
    'cdpath=(missing .); cd two; /bin/pwd' \
    'cdpath=(missing one); cd .; /bin/pwd' \
    'cdpath=(missing); cd /; /bin/pwd' \
    'home=two; cdpath=(missing); cd; /bin/pwd' \
    'home=(); cd; echo $status' \
    'cd one two; echo $status' \
    'cd nonexistent; echo $status' \
    'fn cd {builtin cd $1}; cd one; /bin/pwd' \
    'fn cd {echo overridden}; cd; fn cd; cd one; /bin/pwd' \
    'builtin; echo $status'
do
    "$PLAN9/bin/rc" -c "$script" >ref 2>&1
    "$bin/rc" -c "$script" >out 2>&1
    cmp ref out || { echo "$script"; cat ref out; exit 1; }
done
for script in \
    'path=(two one); whatis cat cd shift . flag whatis' \
    'x=(abc xyz); whatis x' \
    "x=('foo bar' 'abc''def' '' '*'); whatis x" \
    'fn cd {builtin cd $1}; whatis cd; fn cd; whatis cd' \
    'whatis missing-command; echo $status'
do
    "$PLAN9/bin/rc" -c "$script" >ref 2>&1
    "$bin/rc" -c "$script" >out 2>&1
    cmp ref out || { echo "$script"; cat ref out; exit 1; }
done
for launcher in 9 9.rc; do
    root=$tmp/plan
    original=/bin:$root/bin:/usr/bin
    result=$(PLAN9=$root PATH="$original" "$bin/$launcher" rc -c 'echo $PLAN9 $PATH')
    test "$result" = "$root $root/bin:$original"
    result=$(PLAN9=$root PATH="$root/bin:$original" "$bin/$launcher" rc -c 'echo $PATH')
    test "$result" = "$root/bin:$original"
done

# rc attaches bracketed file descriptors to the arrow, even without
# surrounding spaces. Keep the two output streams distinct for comparison.
cd redirect
cat >both <<'EOF'
#!/bin/sh
printf 'out\n'
printf 'err\n' >&2
EOF
chmod +x both
for script in \
    '/bin/echo err >[1=2]' \
    '>[1=2] /bin/echo prefix' \
    './both >[2=1]' \
    './both >[2]log >[1=2]' \
    './both >[1=2] >[2]log' \
    './both >[2=1] >log' \
    './both >log >[2=1]' \
    './both >[2]log; ./both >>[2]log' \
    './both >[2=1] | /bin/cat' \
    './both|[2]/bin/cat >log' \
    './both |[02]
        /bin/cat >log' \
    './both |[1] /bin/cat >log' \
    './both |[0=2] /bin/cat >log' \
    './both >[2]log |[2] /bin/cat' \
    './both >[1=2] |[2] /bin/cat >log' \
    './both >[1=2] >log |[2] /bin/cat' \
    './both |[2] /bin/cat | /bin/cat >log' \
    '/bin/echo msg | /bin/cat >[1=2] |[2] /bin/cat >log' \
    "/bin/sh -c 'echo from-zero >&0' |[2=0] /bin/sh -c 'cat <&2'" \
    "/bin/sh -c 'echo from-zero >&0' |[0] /bin/cat" \
    "/bin/sh -c 'echo from-two >&2' |[1=2] /bin/sh -c 'cat <&1 >&2'" \
    'x=`{./both |[2] /bin/cat}; /bin/echo $x' \
    'x=`{./both |[2] /bin/cat >log}; /bin/echo $x' \
    './both >[2=1] >log | /bin/cat' \
    'x=hello; whatis x >log; builtin whatis x >>log; whatis x' \
    'x=hello; whatis x >[1=]; whatis x >[1=2]' \
    'x=hello; { whatis x; /bin/cat; /bin/echo end } <<E >log; whatis x
input
E' \
    '{ /bin/cat <both; /bin/cat } >log <<E
group
E' \
    '{ x=`{/bin/cat}; /bin/echo $x } <<E >log
captured
E' \
    'fn readit { /bin/cat }; readit <<E >log
fromdoc
E' \
    './both >[2=]' \
    'x=`{./both >[2=1]}; /bin/echo $x' \
    '/bin/echo hi >[1]log; /bin/cat <[0]log >[1=2]'
do
    : >log
    ref_status=0
    "$PLAN9/bin/rc" -c "$script" >ref 2>ref.err || ref_status=$?
    mv log ref.log
    for mode in direct launcher; do
        : >log
        out_status=0
        if test "$mode" = direct; then
            "$bin/rc" -c "$script" >out 2>out.err || out_status=$?
        else
            "$bin/9" rc -c "$script" >out 2>out.err || out_status=$?
        fi
        test "$ref_status" = "$out_status" && test ! -e '[1=2]' &&
            cmp ref out && cmp ref.err out.err && cmp ref.log log ||
            { echo "$mode $script"; exit 1; }
    done
done

# rc uses the external echo even without a redirect in the rc script.
script="x=(a b); fn show { echo \$1^'!' }; for(i in \$x) show \$i; if (~ \$2 b*) echo \$#x \$x(2) 'it''s'"
PATH="$PLAN9/bin:$PATH" "$PLAN9/bin/rc" -c "$script" a bee >ref
"$bin/rc" -c "$script" a bee >out
cmp ref out

# A read-only stdout must yield echo's diagnostic and successful exit.
# Exercise installed aliases and a standalone 9 without sibling commands.
PATH="$PLAN9/bin:$PATH" "$PLAN9/bin/rc" -c 'echo hello' 1<both 2>ref.err
grep -q '^echo: write error:' ref.err
"$bin/rc" -c 'echo hello' 1<both 2>out.err
cmp ref.err out.err
cp "$bin/9" ./9
./9 rc -c 'echo hello' 1<both 2>out.err
cmp ref.err out.err

# Compare simple builtins, Xerror1 recovery and exec in each pipe stage.
printf '#!/bin/sh\nexit 3\n' >fail
cat >showstatus <<'END'
#!/bin/sh
printf '<%s>\n' "${status-unset}"
END
chmod +x fail showstatus
for script in \
    'exec; echo unreachable' \
    'empty=(); $empty; echo unreachable' \
    'exec ./missing; echo after $status' \
    'flag z; exec ./missing; echo after $status' \
    'exec ./missing && echo retained' \
    'builtin exec ./missing' \
    'exec ./fail; echo unreachable' \
    'exec /bin/echo err >[1=2]; echo unreachable' \
    'builtin exec /bin/echo err >[1=2]; echo unreachable' \
    'exec /bin/echo hi | /bin/cat; echo after' \
    '/bin/echo hi | exec /bin/cat; echo unreachable' \
    './fail | exec /bin/cat; echo unreachable' \
    'status=bad; echo $#status $status' \
    'status=bad' \
    'status=025' \
    'status=0x10; exit' \
    'status=300' \
    'status=256 || echo failed' \
    'status=(); echo $#status $status' \
    'status=(one two); echo $#status $status' \
    'status=(0 bad) && echo true' \
    'status=(bad 0) || echo false' \
    'status=(one two); flag z +; echo $#status $status' \
    'flag z; status=ok echo $status; echo after-$status' \
    'status=(a b); ./showstatus' \
    'status=(); ./showstatus' \
    'exit 7 8' \
    'exit -3' \
    'x=(a b c); echo $x (1 2) $x(1 2)' \
    'x=(a b c); echo $x(2)z $x(2) z $x(2)^z $x(2) ^ z' \
    'x=(a b c); echo $x(2-3)^! pre$x(1-2)suf' \
    'x=(a b c); echo $x(1-2)^$x(2-3) $x(1)$x(3)' \
    'x=(a b c); echo $x(1)^(q r) $x^(q)' \
    'x=(a b c); y=$x(1-2)^z; echo $#y $y' \
    'x=(a b c); y=pre$x(1-2)suf; echo $#y $y' \
    'x=(a b c); y=$x(2)^q echo $y' \
    'x=(a b c); ~ $x(2)z bz && echo match' \
    'x=(a b c); echo $x(3) ^$x(1) $x(2)^ z' \
    'x=(a b c); echo $x(2)z & wait' \
    'echo $*(2-3) $*(3-) $*(4 2 2 1)' \
    'echo $*(1-2 2-4 3-99)' \
    'echo $*(0 0-2 2-1 5- -2 -1 +2 invalid 1-a)' \
    'echo $*(02 1tail 3-4tail 1x-3 0x2)' \
    'indices=(1 3- 2); echo $*($indices)' \
    'x=(a b c d); y=$x(2-3); echo $#y $y' \
    'x=(a b c d); y=$x(3-) echo $y; echo $#y' \
    'x=(a b c d); y=$x(2-1); echo $#y' \
    'x=(a b c d); ~ $x(2-4) b*d && echo span' \
    'x=(a b c d); echo $x() $x(2-3) $x(1)' \
    'echo $#1 $#4 $#5 $#*' \
    'x=(a b); ~ $x a*b && echo two' \
    'x=(a b); ~ $x(1 2) a*b && echo words' \
    '~ (a b) a b || echo no' \
    '~ (a b) (a*b c) && echo list' \
    '~ () * && echo empty' \
    'x=(); ~ $x * && echo empty' \
    '~ `{echo a b} a*b && echo ok' \
    '~ (α β) ??? && echo runes' \
    "status='0|0' && echo true" \
    "status='0|1' || echo false" \
    "~ (a b) 'a b' && echo joined" \
    "~ () '' && echo empty" \
    'flag z; x=foo' \
    'flag z; x=foo && echo unreachable; echo $status' \
    'flag z; path=(/bin); /bin/echo $status' \
    'flag z; x=foo echo $status' \
    'flag z; fn f { echo $status }; f' \
    'fn f { echo $status }; flag z; f' \
    'flag z; fn old; echo $status' \
    'flag z; eval x=y; echo $status' \
    'eval; echo unreachable' \
    'flag z; x=`{echo hi}; echo $status $x' \
    'x=`{flag z}; echo $status' \
    'x=`{exit 3}; echo $status' \
    '~ a b; echo $status' \
    '! ~ a a; echo $status' \
    '! flag z; echo $status' \
    'if (~ a b) echo unreachable; echo $status' \
    'flag z; echo $status; flag z +; flag zoo; echo $status; flag z -; flag z; echo $status' \
    'flag z; flag z +; echo $status; flag z && echo enabled' \
    'flag c; echo $status; flag c -; flag c || echo $status' \
    "flag ''; echo \$status" \
    'shift; echo $*; shift 1suffix; echo $*; shift -1; echo $#*' \
    'shift 09; echo $*; shift 0x2; echo $*; shift invalid; echo $*' \
    'shift 1 2; echo $status $*' \
    'fn f {shift; echo $*}; f x y; echo $*' \
    'flag z; flag z +' \
    'flag wrong +; echo unreachable' \
    'flag z invalid; echo unreachable' \
    'flag; echo unreachable' \
    'whatis; echo unreachable'
do
    ref_status=0
    # Use the same argv[0] for the usage diagnostics.
    PATH="$PLAN9/bin:$PATH" rc -c "$script" a b c d >ref 2>ref.err || ref_status=$?
    out_status=0
    PATH="$bin:$PATH" rc -c "$script" a b c d >out 2>out.err || out_status=$?
    test "$ref_status" = "$out_status" && cmp ref out && cmp ref.err out.err || { echo "$script"; cat ref out ref.err out.err; exit 1; }
done

# In interactive mode a usage error skips the rest of this input line only.
unset termprog prompt home
session='flag; echo unreachable
echo $status
exit'
printf '%s\n' "$session" | HOME="$tmp" PATH="$PLAN9/bin:$PATH" rc -i >ref 2>ref.err
printf '%s\n' "$session" | HOME="$tmp" PATH="$bin:$PATH" rc -i >out 2>out.err
cmp ref out
cmp ref.err out.err
