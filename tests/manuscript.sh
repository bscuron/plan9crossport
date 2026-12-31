#!/bin/sh
# Terminal manuscript pagination, numbered headings and display macros.
set -eu
nine=${NINE:-zig-out/bin/9}
ref=${PLAN9:-../plan9port}/bin/troff
tmp=$(mktemp -d)
trap 'rm -f "$tmp/in" "$tmp/want" "$tmp/have"; rmdir "$tmp"' EXIT
compare() {
    "$ref" -N -ms <"$tmp/in" >"$tmp/want"
    "$nine" troff -N -ms <"$tmp/in" >"$tmp/have"
    cmp "$tmp/want" "$tmp/have"
    "$(dirname "$nine")/troff" -N -ms <"$tmp/in" >"$tmp/have"
    cmp "$tmp/want" "$tmp/have"
}
python3 - >"$tmp/in" <<'PY'
print(".PP\n.nf")
for i in range(10000):
    print("line", i)
PY
compare
cat >"$tmp/in" <<'ROFF'
.ds LH Report
.ds RH Draft
.ds LF Private
.ds RF Page %
.ds CF Revision 3
.LP
Introduction
.bp
.PP
Second page
.bp
.PP
Third page
ROFF
compare
cat >"$tmp/in" <<'ROFF'
.ND
.TL
The title
.AU
An author
.AI
A laboratory
.AB
A short abstract.
.AE
.NH
Introduction
.PP
Initial text.
.NH 2
Section
.IP tag 8
First item
.IP next
Second item
.RS
.PP
Indented text
.RE
.LP
Next paragraph
.DS C
short
longer line
.DE
.LP
End
ROFF
compare
cat >"$tmp/in" <<'ROFF'
.LP
A
.B "first word" , (
and
.I "second words" .
end
.PP
.B
bold!
.PP
normal
ROFF
compare
