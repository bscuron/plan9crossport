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
trap 'rm -f "$tmp/ref" "$tmp/out" "$tmp/referr" "$tmp/err" "$tmp/d/.hidden" "$tmp/d/α.txt" "$tmp/d/δ.txt" "$tmp/d/abc.txt" "$tmp/d/sub/file" "$HOME/lib/profile"; rmdir "$HOME/lib" "$tmp/d/sub" "$tmp/d" "$tmp"' EXIT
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
