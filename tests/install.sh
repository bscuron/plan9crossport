#!/bin/sh
# Test a normal installation on a filesystem that supports hard links.
set -eu
prefix=${1:-zig-out}
ext=${2:-}
cmp proto/allproto "$prefix/proto/allproto"
for name in wc ndbmkhosts venti/readifile venti/reseal venti/cmparenas venti/printmap venti/printindex venti/printarenas disk/mkfs upas/marshal upas/list upas/token upas/unvf upas/deliver jpegdump 9term sam; do
    test "$prefix/bin/$name$ext" -ef "$prefix/bin/9$ext"
done
if [ -z "$ext" ]; then
    test "$("$prefix/bin/echo" hello)" = hello
    test "$("$prefix/bin/9" echo hello)" = hello
fi
for file in src/data/* src/data/index/*; do
    test -f "$file" || continue
    cmp "$file" "$prefix/lib/${file#src/data/}"
done
for file in src/amspell src/brspell src/troff/hyphen.tex; do
    cmp "$file" "$prefix/lib/${file##*/}"
done
