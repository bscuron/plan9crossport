#!/bin/sh
set -eu
bin=${1:-zig-out/bin}
tmp=$(mktemp -d)
trap 'rm -f "$tmp/ref" "$tmp/src" "$tmp/file" "$tmp/legacy" "$tmp/out"; rmdir "$tmp"' EXIT
export PATH="$PLAN9/bin:$PATH"
cat > "$tmp/file" <<'SAMPLE'
<a href="../man1/awk.html"><i>awk</i>(1)</a>
<a href="../man1/grep.html">grep</a> and <a href="../man3/rune.html">rune</a>
<a href="../man2/open.html">open</a>
https://9fans.github.io/plan9port/unix
SAMPLE
cp "$tmp/file" "$tmp/ref"
perl "$PLAN9/dist/fixurls" "$tmp/ref"
cp "$tmp/file" "$tmp/out"
"$bin/9" dist/fixurls "$tmp/out"
cmp "$tmp/ref" "$tmp/out"
# The Unix script hardcodes the original installation prefix.
sed 's:/usr/local/plan9/:$ENV{PLAN9}/:g' "$PLAN9/unix/man/fixurls" >"$tmp/legacy"
cp "$tmp/file" "$tmp/ref"
perl "$tmp/legacy" "$tmp/ref"
"$bin/unix/fixurls" "$tmp/file"
cmp "$tmp/ref" "$tmp/file"
printf 'See %s/src/cmd/echo.c. Missing %s/man/absent and %s/lib.\n' "$PLAN9" "$PLAN9" "$PLAN9" > "$tmp/src"
perl "$PLAN9/dist/addsrclinks" "$tmp/src" >"$tmp/ref"
"$bin/dist/addsrclinks" <"$tmp/src" >"$tmp/out"
cmp "$tmp/ref" "$tmp/out"
"$bin/9" dist/addsrclinks "$tmp/src" >"$tmp/out"
cmp "$tmp/ref" "$tmp/out"
