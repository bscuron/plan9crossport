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
