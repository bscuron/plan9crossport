#!/bin/sh
# Check manual preview dispatch without a desktop or a real browser.
set -eu
nine=${NINE:-zig-out/bin/9}
export PLAN9=${PLAN9:-../plan9port}
export PLAN9_DISPLAY=offscreen
tmp=$(mktemp -d)
trap 'rm -f "$tmp"/man-*.html "$tmp/want" "$tmp/have" "$tmp/url" "$tmp/man/man1/sample.1"; rmdir "$tmp/man/man1" "$tmp/man" "$tmp"' EXIT
mkdir -p "$tmp/man/man1"
"$nine" man -t 1 echo | "$nine" proof >"$tmp/want"
"$nine" man -p 1 echo >"$tmp/have"
test -s "$tmp/want"
cmp "$tmp/want" "$tmp/have"
"$nine" man -t 1 echo | "$nine" tr2post | "$nine" page >"$tmp/want"
"$(dirname "$nine")/man" -P 1 echo >"$tmp/have"
test -s "$tmp/want"
cmp "$tmp/want" "$tmp/have"
# macOS web(1) always delegates to open(1).
if test "$(uname)" != Darwin; then
    export BROWSER=/bin/echo
    "$nine" man -h 1 echo >"$tmp/url"
    grep '/man/man1/echo.html$' "$tmp/url"
    export PLAN9="$tmp" TMPDIR="$tmp"
    printf '.TH SAMPLE 1\n.SH NAME\nsample manual\n.SH "SEE ALSO"\n.MR echo 1 ,\n.HR https://example.org doc .\n' >"$tmp/man/man1/sample.1"
    "$nine" man -h 1 sample >"$tmp/url"
    grep '/man-.*\.html$' "$tmp/url"
    "$nine" man -t 1 sample | "$nine" troff2html >"$tmp/want"
    cmp "$tmp/want" "$tmp"/man-*.html
    grep 'sample manual' "$tmp"/man-*.html
    grep '<p><font size=+1><b>SEE ALSO' "$tmp"/man-*.html
    grep '<a href="../man1/echo.html"><i>echo</i>(1)</a>,' "$tmp"/man-*.html
    grep '<a href="https://example.org">doc</a>\.' "$tmp"/man-*.html
fi
