#!/bin/sh
# Compare search order against rc without changing the caller's PATH.
set -eu
bin=$(cd "${1:-zig-out/bin}" && pwd)
tmp=$(mktemp -d)
trap 'rm -f "$tmp"/one/cat "$tmp"/one/9.rc "$tmp"/two/cat "$tmp"/ref "$tmp"/out; rmdir "$tmp/one" "$tmp/two" "$tmp"' EXIT
cd "$tmp"
mkdir one two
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
