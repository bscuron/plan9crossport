#!/bin/sh
# Check high-volume substitutions, pattern-space bounds, and diagnostics.
set -eu
nine=${NINE:-zig-out/bin/9}
ref=${PLAN9:-../plan9port}/bin
tmp=$(mktemp -d)
trap 'rm -f "$tmp/in" "$tmp/want" "$tmp/err" "$tmp/got" "$tmp/goterr"; rmdir "$tmp"' EXIT
compare(){
    cmd=$1; shift
    expected=0
    "$ref/$cmd" "$@" <"$tmp/in" >"$tmp/want" 2>"$tmp/err" || expected=$?
    for path in "$nine" "$(dirname "$nine")/$cmd"; do
        actual=0
        if test "$path" = "$nine"; then
            "$path" "$cmd" "$@" <"$tmp/in" >"$tmp/got" 2>"$tmp/goterr" || actual=$?
        else
            "$path" "$@" <"$tmp/in" >"$tmp/got" 2>"$tmp/goterr" || actual=$?
        fi
        test "$expected" = "$actual"
        cmp "$tmp/want" "$tmp/got"
        cmp "$tmp/err" "$tmp/goterr"
    done
}
printf 'ok\na\n' >"$tmp/in"
compare sed 's/(a)/\2/'
compare sed 's/(b)?a/\1/'
compare sed 's/(a)/\0\1 \& & \\ \q/'
compare sed p "$tmp/absent"
printf 'abc\nbaaa\n日本\n\n' >"$tmp/in"
compare sed 's/a*/X/g'
compare sed 's/(a)?/X/g'
python3 - >"$tmp/in" <<'PY'
print("日" * 8300)
print("X" * 8191)
print("Y" * 8192)
print("Z" * 10000, end="")
PY
compare sed -n p
python3 - >"$tmp/in" <<'PY'
for i in range(1000):
    print("abc aaaab " * 50)
PY
compare sed -n '/abc/s/(a+)(b)/\2\1/gp'
python3 - >"$tmp/in" <<'PY'
print("a")
for i in range(2000):
    print("abc aaaab " * 5)
print(".\n1,$s/(a+)(b)/\\2\\1/g\n1,$p\nQ")
PY
compare ed -

# grep accepts edge dashes in classes and handles complements differently
# from sed and ed. Compare selected bytes across 16 KiB read boundaries.
printf 'a\nabc\n*\nfoo\n-\n🐈\n🐉\n' >"$tmp/in"
for pattern in '*' '[-a]' '[a-]' '[a-z-]' '[^-]' '[^-x]' '[--]' '^.$' '^🐈$' '[🐈-🐘]' 'abc\'; do
    compare grep "$pattern"
done
python3 - >"$tmp/in" <<'PY'
for n in [0, 1, 16383, 16384, 16385, 100000]:
    print("x" * n)
    print("A" * 16384 + "B" * 16384 + "C" * 16384 + "tail")
print("Q" * 100000 + "tail", end="")
PY
compare grep -n 'tail$'
compare grep -n B
compare grep -iv 'tail$'
compare grep -c '^A'
