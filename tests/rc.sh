#!/bin/sh
set -eu
bin=$(cd "${1:-zig-out/bin}" && pwd)
tmp=$(mktemp -d)
trap 'rm -f "$tmp/ref" "$tmp/out" "$tmp/d/.hidden" "$tmp/d/α.txt" "$tmp/d/δ.txt" "$tmp/d/abc.txt" "$tmp/d/sub/file"; rmdir "$tmp/d/sub" "$tmp/d" "$tmp"' EXIT
mkdir -p "$tmp/d/sub"
touch "$tmp/d/.hidden" "$tmp/d/α.txt" "$tmp/d/δ.txt" "$tmp/d/abc.txt" "$tmp/d/sub/file"
cd "$tmp/d"
for script in 'echo *' 'echo [α-δ].txt' 'echo [~a]*.txt' 'echo ?.txt' 'echo *.missing' 'echo */f*' 'echo ./s*/file' 'echo s*/' 'echo $* $#*' 'x=*.txt; echo $#x $x' "echo '*.txt' '?' '*'" 'for(i in *.txt) echo $i' '~ α ? && echo yes' '~ a [c-a] && echo yes' "~ a '*' || echo literal"; do
    "$PLAN9/bin/rc" -c "$script" one two >"$tmp/ref"
    "$bin/rc" -c "$script" one two >"$tmp/out"
    cmp "$tmp/ref" "$tmp/out" || { echo "$script"; exit 1; }
    "$bin/9" rc -c "$script" one two >"$tmp/out"
    cmp "$tmp/ref" "$tmp/out"
done
unset termprog prompt home
export HOME="$tmp/d"
mkdir "$HOME/lib"
echo 'fromprofile=loaded' > "$HOME/lib/profile"
trap 'rm -f "$tmp/ref" "$tmp/out" "$tmp/referr" "$tmp/err" "$tmp/input" "$tmp/d/.hidden" "$tmp/d/α.txt" "$tmp/d/δ.txt" "$tmp/d/abc.txt" "$tmp/d/sub/file" "$HOME/lib/profile"; rmdir "$HOME/lib" "$tmp/d/sub" "$tmp/d" "$tmp"' EXIT
script='echo $home $#ifs $#prompt $0 $fromprofile; flag l && echo login; echo $path(1)'
"$PLAN9/bin/rc" -l -c "$script" >"$tmp/ref"
"$bin/rc" -l -c "$script" >"$tmp/out"
cmp "$tmp/ref" "$tmp/out"
session='x=hello
fn hi {
echo $x
}
hi
flag i && echo interactive
exit
'
printf '%s' "$session" | "$PLAN9/bin/rc" -i >"$tmp/ref" 2>"$tmp/referr"
printf '%s' "$session" | "$bin/9" rc -i >"$tmp/out" 2>"$tmp/err"
cmp "$tmp/ref" "$tmp/out"
cmp "$tmp/referr" "$tmp/err"
script='path=(/bin /usr/bin)
. $PLAN9/bin/9.rc
echo $path
. $PLAN9/bin/u.rc
echo $path
echo $*
if(~ a a)
    echo match
for(i in a b)
    echo $i'
"$PLAN9/bin/rc" -c "$script" arg >"$tmp/ref"
"$bin/9" rc -c "$script" arg >"$tmp/out"
cmp "$tmp/ref" "$tmp/out"
script='. ./lib/profile a b; echo $*'
echo 'echo $#* $0 $*' > "$HOME/lib/profile"
"$PLAN9/bin/rc" -c "$script" outer >"$tmp/ref"
"$bin/rc" -c "$script" outer >"$tmp/out"
cmp "$tmp/ref" "$tmp/out"
script='for(i in α.txt other z foo){
    switch($i){
    case [α-δ].txt *.md
        echo text $i
        echo case
    case other xxx
        switch($i){case other; echo nested; case *; echo bad}
    case z
    case *
        echo fallback $i
    }
}
switch(a b){case a; echo bad; case a?b; echo joined}
switch(){case *; echo empty}
switch(a){case z; echo bad}'
"$PLAN9/bin/rc" -c "$script" >"$tmp/ref"
"$bin/rc" -c "$script" >"$tmp/out"
cmp "$tmp/ref" "$tmp/out"
for script in 'false; echo bad' '~ a b; echo bad' 'false && echo bad; echo ok' \
    'true && false; echo bad' 'false || echo ok' 'if(false) echo bad; echo ok' \
    'while(false) echo bad; echo ok' '! true; echo ok' '! false; echo bad' \
    'false | true; echo ok' 'true | false; echo bad' 'for(i in a b){false; echo bad}'; do
    expected=0
    actual=0
    "$PLAN9/bin/rc" -ec "$script" >"$tmp/ref" || expected=$?
    "$bin/rc" -ec "$script" >"$tmp/out" || actual=$?
    test "$expected" = "$actual" && cmp "$tmp/ref" "$tmp/out" || { echo "$script"; exit 1; }
done
script='false | true; echo $status; true | false; echo $status; true | true; echo $status'
"$PLAN9/bin/rc" -c "$script" >"$tmp/ref"
"$bin/rc" -c "$script" >"$tmp/out"
cmp "$tmp/ref" "$tmp/out"

# Use the installed Acme helper definitions with a stand-in control file.
script='. $PLAN9/lib/acme.rc
fn winctl {echo $*}
winname example
windump /tmp test
windump - -
windel sure
windel no'
"$PLAN9/bin/rc" -c "$script" >"$tmp/ref"
PLAN9="$bin/.." "$bin/rc" -c "$script" >"$tmp/out"
cmp "$tmp/ref" "$tmp/out"
PLAN9="$bin/.." "$bin/9" rc -c "$script" >"$tmp/out"
cmp "$tmp/ref" "$tmp/out"

# Descriptor syntax errors occur while reading the line, before any command
# on it runs. Compare both the lexer and the parser's follow-up diagnostic.
compare_redirect() {
    expected=0
    "$PLAN9/bin/rc" "$@" < "$tmp/input" >"$tmp/ref" 2>"$tmp/referr" || expected=$?
    for mode in direct launcher; do
        actual=0
        if test "$mode" = direct; then
            "$bin/rc" "$@" < "$tmp/input" >"$tmp/out" 2>"$tmp/err" || actual=$?
        else
            "$bin/9" rc "$@" < "$tmp/input" >"$tmp/out" 2>"$tmp/err" || actual=$?
        fi
        test "$expected" = "$actual" && cmp "$tmp/ref" "$tmp/out" && cmp "$tmp/referr" "$tmp/err" ||
            { echo "redirect comparison failed for $mode $*" >&2; exit 1; }
    done
}
: > "$tmp/input"
for script in '>[a]' 'echo >[]' 'echo >[' 'echo >>[01x]' 'echo <[0=1' \
    'echo <<[x]' 'echo <>[x]' 'echo > ^' 'echo >[1=-1]' 'echo >[2=1=0]' "echo >['x]" 'echo |[2=] cat' \
    'echo |[a]' 'echo >' 'echo >[2] ;' 'echo > >>[2]out' 'echo > | cat' \
    'echo > >[a]' 'if(true){echo >[x]}' 'true || echo >[a]' \
    'echo before
echo skipped; echo >[a]
echo after'; do
    compare_redirect -c "$script"
done
printf 'echo before\necho >[1=2\n' > "$tmp/input"
compare_redirect
compare_redirect "$tmp/input"
printf 'echo >' > "$tmp/input"
compare_redirect
printf 'echo >[bad]\necho recovered\nexit\n' > "$tmp/input"
compare_redirect -i

# The lexer reads documents after a complete input line. All substitutions
# on that line see the same environment, including in nested commands.
: > "$tmp/input"
compare_redirect -c 'x=(one two)
x=later; /bin/cat <<[0]E; /bin/cat <<B
$x $x^suffix $* $1 $02 $3 $$ $missing^tail
$x.foo $x/bar $#x $"x α$x €$x
E
$x $1
B
/bin/cat <<C
$x
C' alpha beta
compare_redirect -c '/bin/cat <<A <<B | /bin/cat
ignored
A
chosen
B'
compare_redirect -c 'x=`{/bin/cat <<X}
alpha beta
X
/bin/echo $#x $x'
compare_redirect -c '/bin/cat <<E & wait
_rc_here
$$
E'
compare_redirect -c '/bin/cat <<EOF
unfinished'
compare_redirect -c '/bin/cat <<$x
bad'
compare_redirect -c "/bin/cat <<a'b'
bad"
# A group shares its input offset, and a nested redirect temporarily
# overrides that input. The caller still sees its original stdin.
printf 'outer\n' >"$tmp/input"
compare_redirect -c '{ /bin/cat <<A; /bin/cat; /bin/cat } <<B; /bin/cat
inner
A
group
B'
compare_redirect -c '<<E { /bin/cat | /bin/cat }; /bin/cat
pipeline
E'
compare_redirect -c 'fn readit { /bin/echo $1; /bin/cat }
readit function <<A; eval /bin/cat <<B; /bin/cat
first
A
second
B'
compare_redirect -c 'shift <<A; /bin/echo $*
unused
A
cd / <<B; /bin/pwd
unused
B' one two
compare_redirect -c 'x=value
{ whatis x; /bin/cat } <<E >[1=2]; whatis x
body
E'
compare_redirect -c 'if (/bin/true) { /bin/cat } <<E
conditional
E'
cat >"$tmp/input" <<'SCRIPT'
x=replaced
/bin/cat <<'a'' b'
$x $$ | ; # { } ' >[x]
a' b
/bin/cat <<''
empty tag

/bin/cat <<E
E trailing
 E
E
/bin/echo after
SCRIPT
compare_redirect
compare_redirect "$tmp/input"
compare_redirect -i
printf '/bin/cat <<E\nfirst\npartial' > "$tmp/input"
compare_redirect
compare_redirect -i
# The C implementation processes full 4096-byte chunks independently.
{
    printf 'x=yes\n/bin/cat <<E\n'
    printf '%04095d$x\n' 0
    printf '%04094d$xx\n' 0
    printf 'abc\000hidden\nE\n'
} > "$tmp/input"
compare_redirect
rm -f "$tmp/input"
