#!/bin/sh
# Compare register values, device output and page boundaries with pinned troff.
set -eu
nine=${NINE:-zig-out/bin/9}
ref=${PLAN9:-../plan9port}/bin
tmp=$(mktemp -d)
trap 'rm -f "$tmp/in" "$tmp/want" "$tmp/have"; rmdir "$tmp"' EXIT
compare(){
    "$ref/$1" <"$tmp/in" >"$tmp/want"
    "$nine" "$1" <"$tmp/in" >"$tmp/have"
    cmp "$tmp/want" "$tmp/have"
    "$(dirname "$nine")/$1" <"$tmp/in" >"$tmp/have"
    cmp "$tmp/want" "$tmp/have"
}
cat >"$tmp/in" <<'ROFF'
.nf
.di XX
hello
.sp
world
.di
Count: \n(dn x \n(dl
.XX
.da XX
Third
.di
.XX
ROFF
compare troff
compare nroff
cat >"$tmp/in" <<'ROFF'
.nf
.di AA
First
.di BB
Second
.di
.BB
Third
.di
.rn AA CC
.rm BB
.CC
.BB
ROFF
compare troff
compare nroff
python3 - >"$tmp/in" <<'PY'
print(".nf\n.di XX")
for i in range(10000):
    print("Line", i)
print(".di\n.XX")
PY
compare troff
compare nroff
cat >"$tmp/in" <<'ROFF'
.pl 8v
.de HD
Header \\n%
..
.de FT
Footer \\n%
..
.de XX
Trap
..
.de EN
End
..
.wh 0 HD
.wh -3v FT
.ch FT -2v
.nf
.it 2 XX
.em EN
line 1
line 2
line 3
line 4
line 5
line 6
line 7
line 8
ROFF
compare troff
compare nroff
cat >"$tmp/in" <<'ROFF'
.hy 1
.ll 12m
.na
see wonderful example hyphenation alphabetical
.br
.nh
see wonderful example hyphenation alphabetical
.br
.hw wond-erful
.hy 1
see wonderful example hyphenation alphabetical
ROFF
compare nroff
compare troff
# Register increments, skipped branches, definition-time versus call-time
# interpolation, format queries and title page numbers.
cat >"$tmp/in" <<'ROFF'
.pl 18
.nf
before [\gX] \n+X [\gX]
.nr X 12 3
.af X 001
\nX / \n+X / \n-X (\gX)
.af X A
.nr X 26
\nX / \n+X / \n-X (\gX)
.nr X 703 -2
.af X a
\nX / \n+X / \n-X (\gX)
.af X i
.nr X 0-99
\nX / \n+X / \n-X (\gX)
.af X I
.nr X 9999
\nX / \n+X / \n-X (\gX)
.nr XX 4 2
.if 0 .nr Y \n+(XX
.de ZZ
Copied \n+(XX and \\n+(XX now
..
.ZZ
.ZZ
.rr X XX
after [\gX][\g(XX] \n+X \n+(XX
.af % I
page=\n% (\g%)
.tl |%|Page %|%|
ROFF
compare nroff
compare troff
cat >"$tmp/in" <<'ROFF'
.pl 10v
.nf
.nr X 4 2
.if \w'a b'u>0 wide
.if !\w'has spaces'u>0 skipped \n+X
after \nX
ROFF
compare nroff
compare troff
cat >"$tmp/in" <<'ROFF'
.pl 24
.nf
.ll 14m
.nm 1
.ls 2
hello
world
.nn 2
after \n(ln

next \n(ln
foo \n(ln
.ls
.mc | 1m
.nm +2 2 2 1 4
.in 2m
help
me
.nn
hello
world
.nm
last
.mc
end
ROFF
compare nroff
compare troff
cat >"$tmp/in" <<'ROFF'
.pl 20
.ll 10m
.nf
start \n(ln ls=\n(.L
.mc *
.nm 8 1 1 0
A
.nn
skip
B
.nn 2
twice
two
next
.mc
.nm +3
more
.nm
last \n(ln
.mc !
.mc
see
no
ROFF
compare nroff
compare troff
cat >"$tmp/in" <<'ROFF'
.pl 10v
.nf
.ls 2
one \n(.L
.ls +1
two \n(.L
.ls
three \n(.L
.ls
four \n(.L
.ls 0
five \n(.L
ROFF
compare nroff
compare troff
cat >"$tmp/in" <<'ROFF'
.pl 10v
.nf
.de TR
.ls 1
trap
..
.wh 2v TR
.ls 3
one
two
three
ROFF
compare nroff
compare troff
cat >"$tmp/in" <<'ROFF'
.pl 6v
.ll 8m
.nf
.nm 1
.ls 2
.mc | 1m
.if \w'a b'u>0 wide
.nn
skip
after
ROFF
compare nroff
compare troff
# Exercise the installed section 1 macros and fonts, including page breaks,
# measured option labels, examples, nested font changes and empty paragraphs.
export PLAN9="$(cd "$ref/.." && pwd)"
# Exercise the complete typesetter pipeline, including the selected man/fonts
# mounts and spacing around an italic manual reference.
python3 tests/manual-pages.py --typeset sleep.1 cal.1 cat.1 echo.1 basename.1 cleanname.1 9term.1 ls.1 acme.1 ps.1 \
    keyboard.3 frame.3 getns.3 proto.3 srv.4 htmlroff.7
python3 tests/manual-pages.py --preview acme.1 9term.1 ps.1
for name in echo basename comm tbl calendar hget look plot sleep tail cat seq p wintext; do
    "$ref/man" -n 1 "$name" >"$tmp/want"
    "$nine" man -n 1 "$name" >"$tmp/have"
    cmp "$tmp/want" "$tmp/have"
    "$(dirname "$nine")/man" -n 1 "$name" >"$tmp/have"
    cmp "$tmp/want" "$tmp/have"
done
for name in lex fmt paint label col ssam kill ps git xd yesterday; do
    page="$PLAN9/man/man1/$name.1"
    "$ref/troff" -N -man "$page" >"$tmp/want"
    "$nine" troff -N -man "$page" >"$tmp/have"
    cmp "$tmp/want" "$tmp/have"
    "$(dirname "$nine")/troff" -N -man "$page" >"$tmp/have"
    cmp "$tmp/want" "$tmp/have"
done
cat >"$tmp/in" <<'ROFF'
.ha 0
.hy 1
.ll 16m
.na
short wonderful flower alphabet example backspaces
apply education discussion partition mapping
.br
.ht 10
short wonderful flower alphabet example backspaces
apply education discussion partition mapping
.br
.ht 9999
short wonderful flower alphabet example backspaces
apply education discussion partition mapping
ROFF
compare nroff
compare troff
# Cross-page hyphenation, conditional macros, measured tabs and translations.
python3 tests/manual-pages.py acme.1 db.1 dc.1 eqn.1 tbl.1 9p.3 allocimage.3 \
    auth.3 authsrv.3 html.3 memlayer.3 ndb.3 rsa.3 man.7 mpictures.7 ms.7 plot.7 venti.8 \
    pic.1 sort.1 tr.1 draw.3 ip.3 mousescrollsize.3 venti-file.3 getflags.8
python3 tests/manual-pages.py --compact ip.3 draw.3 getflags.8
# The fallback also works when the local section has no INDEX.
mkdir -p "$tmp/man/man1"
printf '.TH SAMPLE 1\n.SH NAME\nsample\n' >"$tmp/man/man1/sample.1"
test "$(PLAN9="$tmp" "$nine" man -w 1 sample)" = "$tmp/man/man1/sample.1"
rm "$tmp/man/man1/sample.1"
rmdir "$tmp/man/man1" "$tmp/man"
# Device mounts can be aliased or remounted after text output.
cat >"$tmp/in" <<'ROFF'
.fp 1 R LuxiSans
.fp 2 X LuxiSans-Oblique
.fp 5 L LuxiMono
.ps 9
.ft X
.nf
A short line of text
.ft R
The quick brown fox jumps over the lazy dog.
.ft L
Hello world
.fp 5 L CW
Hello world
ROFF
compare troff
cat >"$tmp/in" <<'ROFF'
.tl |left|center|right|
.tl |left side|Page %|right side|
.nf
A\X'html <B>'here\X'html </B>'
\X'html <H4>'NAME     \X'html </H4>'
ROFF
compare troff
compare nroff
# tbl draws terminal vertical rules after returning to the last baseline.
cat >"$tmp/in" <<'ROFF'
.nf
one
two
.sp -1
three
.sp -2
four
ROFF
compare nroff
# A new line length takes effect after the active line has broken.
cat >"$tmp/in" <<'ROFF'
.na
.ll 6n
one
.ll +6n
two three four five
.br
.ll
plain
longer
.ll 12n
new line
.br
.ll 12n
one
.ll 5n
two three four five six
ROFF
compare nroff
compare troff
# A zero-width character after spaces keeps those columns in the measure.
cat >"$tmp/in" <<'ROFF'
.ll 24n
.ad r
abc
.br
abc   \&
.br
abc \| \| \| \| \|\&
.br
.ad c
abc   \&
.br
abc \| \| \| \| \|\&
.br
.na
abc \| \| \| \| \|\&
ROFF
compare nroff
# Traps interrupt absolute spacing, then fire again when the same
# location is crossed after returning to a saved page mark.
cat >"$tmp/in" <<'ROFF'
.pl 12v
.de XX
trap \\n(nl / \\n(.t
..
.wh 4v XX
.nf
start \n(nl/\n(.d/\n(.v/\n(.p/\n(.t
.mk AA
.sp |6v
middle \n(AA
.rt \n(AAu
back
.mk
next
.rt
again
.sp 3v
end
ROFF
compare nroff
compare troff
cat >"$tmp/in" <<'ROFF'
.pl 12v
.de XX
top
..
.wh 0 XX
.nf
one
.sp |4v-1v
two
.rt -1v
three
.sp -10v
back
.sp 20u
a
.sp 21u
b
.sp 60u
c
.sp 61u
d
ROFF
compare nroff
compare troff
# .ne preserves partial lines even at an exact fit. A trap can append
# words to the same paragraph, or break the line itself.
cat >"$tmp/in" <<'ROFF'
.pl 8v
.de XX
trap
.br
..
.wh 4v XX
top
.br
one
.ne 3v
two
.br
ROFF
compare nroff
compare troff
cat >"$tmp/in" <<'ROFF'
.pl 8v
.de XX
trap
..
.wh 4v XX
top
.br
one
.ns
.ne 4v
two
.br
ROFF
compare nroff
compare troff
cat >"$tmp/in" <<'ROFF'
.pl 8v
.de XX
trap
.br
..
.wh 4v XX
top
.br
one
.ne 4v
two
.br
ROFF
compare nroff
compare troff
# The first need starts the page. Subsequent needs can advance to
# another page and run its header without breaking the pending line.
cat >"$tmp/in" <<'ROFF'
.pl 8v
.de HD
header
..
.wh 0 HD
.ne 10v
one
.ne 10v
two
.br
ROFF
compare nroff
compare troff
cat >"$tmp/in" <<'ROFF'
.pl 8v
.bp
.ne 10v
end
.br
ROFF
compare nroff
compare troff
# Traps during ejection can share a line. An unbroken line carries to
# the following page and joins the header, but only once at EOF.
cat >"$tmp/in" <<'ROFF'
.pl 8v
.de HD
head
..
.wh 0 HD
.de MM
middle
..
.wh 2v MM
.de XX
trap
..
.wh 4v XX
top
.br
ROFF
compare nroff
compare troff
cat >>"$tmp/in" <<'ROFF'
.bp
after
.br
ROFF
compare nroff
compare troff
# A break within a trap prints the partial line at the trap position.
# Only text after that break carries to the next page.
cat >"$tmp/in" <<'ROFF'
.pl 8v
.de MM
middle
..
.wh 2v MM
.de XX
trap
.br
more
..
.wh 4v XX
top
.br
ROFF
compare nroff
compare troff
# With no explicit break, the final flush itself reaches the trap.
cat >"$tmp/in" <<'ROFF'
.pl 8v
.de MM
middle
..
.wh 1v MM
.de XX
trap
..
.wh 4v XX
top
ROFF
compare nroff
compare troff
# Even when .bp is the last request, the new page runs its traps.
cat >"$tmp/in" <<'ROFF'
.pl 8v
.de HD
head
..
.wh 0 HD
.de XX
trap
..
.wh 4v XX
top
.br
.bp
ROFF
compare nroff
compare troff
# Nested diversions have independent marks. Reverse motion is recorded
# in the diversion, and affects its height before it is replayed.
cat >"$tmp/in" <<'ROFF'
.pl 15v
.nf
.di XX
a
.mk
b
.di ZZ
p
.mk
q
.rt
r
.di
.rt
.ZZ
.mk ZZ
s
.rt \n(ZZu
t
.rt -1v
u=\n(.d
.di
dn=\n(dn
.XX
done
ROFF
compare nroff
compare troff
# Returning above a fired diversion trap changes the distance register
# but only another .dt can enable the macro again.
cat >"$tmp/in" <<'ROFF'
.pl 15v
.nf
.de YY
hit
..
.di XX
a
.dt 2v YY
b
.rt 0
x=\n(.t
y
z
.dt 4v YY
.sp 5v
.dt 6v YY
.dt
c=\n(.d remaining=\n(.t
.di
dn=\n(dn
.XX
done
ROFF
compare nroff
compare troff
# .ne can reach a diversion trap in the middle of a filled line.
cat >"$tmp/in" <<'ROFF'
.pl 10v
.de YY
hit
..
.di XX
.dt 2v YY
one
.ne 3v
two
.br
three
.br
.di
.nf
dn=\n(dn
.XX
end
ROFF
compare nroff
compare troff
# A saved diversion is also a valid trap macro.
cat >"$tmp/in" <<'ROFF'
.pl 10v
.nf
.di YY
hook
.di
.di XX
.dt 2v YY
a
b
c
.di
.XX
ROFF
compare nroff
compare troff
# A missing diversion trap macro does not interrupt line spacing.
cat >"$tmp/in" <<'ROFF'
.pl 15v
.nf
.di XX
.dt 2v YY
.ls 3
a
b
.ls 1
.di
dn=\n(dn
.XX
end
ROFF
compare nroff
compare troff
# Refill between saved lines, leaving their internal motions fixed even
# when one saved line is wider than the new measure.
cat >"$tmp/in" <<'ROFF'
.pl 15v
.nh
.nf
.di XX
one two three
four five six
.di
.ll 8n
.fi
.na
pre
.XX
post
.br
ROFF
compare nroff
compare troff
# Preserve saved word markers, leading spaces and sentence spacing
# when joining lines. Replaying twice must leave saved glyphs intact.
cat >"$tmp/in" <<'ROFF'
.pl 15v
.nf
.di XX
one  two   three
  four five
six!
seven
.di
.ll 60n
.fi
.na
pre
.XX
post
.br
.XX
.br
ROFF
compare nroff
compare troff
# Refill an adjusted diversion at a new measure and indentation.
cat >"$tmp/in" <<'ROFF'
.pl 15v
.nh
.ll 12n
.di XX
one two three
four five six
.br
.di
.ll 11n
.in 1n
.fi
.ad b
pre
.XX
post
.br
ROFF
compare nroff
compare troff
# Saved vertical motions are blank input lines in fill mode, including
# reverse motion. Centering counts only the nonempty lines.
cat >"$tmp/in" <<'ROFF'
.pl 12v
.nf
.di XX
one
.sp -1v
two
.sp 3v
three
.di
.ll 20n
.fi
.ce 2
.XX
third
.br
ROFF
compare nroff
compare troff
# movword reuses the original exception points after every line break.
# The first and last syllable restrictions refer to the full word.
cat >"$tmp/in" <<'ROFF'
.pl 30v
.na
.ll 5n
.hw ab-cd-ef-gh-ij-kl-mn-op
.hy 1
abcdefghijklmnop
.br
.hy 12
abc (abcdefghijklmnop). end
.br
ROFF
compare nroff
compare troff
# Even a measure narrower than the first syllable must make progress.
# Explicit break points remain active under .nh.
cat >"$tmp/in" <<'ROFF'
.pl 30v
.na
.ll 3n
.nh
one-two-three-four
.br
exa\%mple\%exa\%mple
.br
ab\(emcd\(emef\(emgh
.br
ROFF
compare nroff
compare troff
cat >"$tmp/in" <<'ROFF'
.pl 30v
.na
.hy 1
.ll 7n
abc extraordinarily end
.br
.ll 5n
alphabetical
.br
ROFF
compare nroff
compare troff
# .hy 2 can defer the initial split until the next page.
cat >"$tmp/in" <<'ROFF'
.pl 2v
.nf
x
.fi
.na
.ll 6n
.hw ab-cd-ef-gh-ij-kl-mn-op
.hy 2
x abcdefghijklmnop
.br
ROFF
compare nroff
compare troff
# A trap with text continues a pending word before reading its own
# input. The trap can also change the measure for that word.
cat >"$tmp/in" <<'ROFF'
.pl 15v
.de YY
hit
.br
..
.wh 1v YY
.na
.ll 6n
.hw ab-cd-ef-gh-ij-kl-mn-op
.hy 1
x abcdefghijklmnop end
.br
ROFF
compare nroff
compare troff
cat >"$tmp/in" <<'ROFF'
.pl 15v
.de YY
.ll 20n
hit
..
.wh 1v YY
.na
.ll 6n
.hw ab-cd-ef-gh-ij-kl-mn-op
.hy 1
x abcdefghijklmnop end
.br
ROFF
compare nroff
compare troff
# .sp breaks off just one more fragment before spacing.
cat >"$tmp/in" <<'ROFF'
.pl 15v
.de YY
.sp
hit
..
.wh 1v YY
.na
.ll 6n
.hw ab-cd-ef-gh-ij-kl-mn-op
.hy 1
x abcdefghijklmnop end
.br
ROFF
compare nroff
compare troff
# An interrupted word inside a diversion uses the same continuation.
cat >"$tmp/in" <<'ROFF'
.pl 12v
.de YY
hit
.br
..
.di XX
.dt 1v YY
.na
.ll 6n
.hy 2
ab-cd-ef-gh-ij-kl-mn-op
.br
.di
.nf
.XX
ROFF
compare nroff
compare troff
# A second trap can take over the same remainder while the first
# macro is still reading its input.
cat >"$tmp/in" <<'ROFF'
.pl 15v
.de YY
.br
a
..
.de ZZ
b
..
.wh 1v YY
.wh 2v ZZ
.na
.ll 6n
.hw ab-cd-ef-gh-ij-kl-mn-op
.hy 1
x abcdefghijklmnop end
.br
ROFF
compare nroff
compare troff
# .sv and .os do not break filled lines. The default is one device
# unit. Successful releases clear the accumulated amount.
cat >"$tmp/in" <<'ROFF'
.pl 8v
one
.sv 2v
.sv
.os
next=\n(.d
.br
end
.br
ROFF
compare nroff
compare troff
# Before the first page, nl is -1 and no page header has been issued.
cat >"$tmp/in" <<'ROFF'
.pl 8v
.sv 2v
next=\n(.d
.br
end
.br
ROFF
compare nroff
compare troff
# Space that does not fit accumulates until .os can release it,
# including an exact fit on the next page.
cat >"$tmp/in" <<'ROFF'
.pl 8v
.nf
top
middle
.sv 7v
.sv 1v
.bp
.os
.os
end=\n(.d
ROFF
compare nroff
compare troff
# A trap can release saved space and complete the page ejection.
cat >"$tmp/in" <<'ROFF'
.pl 12v
.de YY
.os
hit
.br
..
.wh 4v YY
.nf
top
.sv 8v
.bp
.os
end=\n(.d
ROFF
compare nroff
compare troff
# Diversions preserve the basic unit in their height and on replay.
cat >"$tmp/in" <<'ROFF'
.pl 8v
.nf
.di XX
top
.sv
next=\n(.d
.di
dn=\n(dn
.XX
end=\n(.d
ROFF
compare nroff
compare troff
# Three environments retain separate partial lines. Returning from the
# same environment still pops one entry off the stack.
cat >"$tmp/in" <<'ROFF'
.pl 12v
one
.ev 1
two
.ev 1
.ev
.ev 2
three
.br
.ev
next
.br
.ev
end
.br
.ev
ROFF
compare nroff
compare troff
# Formatting and input traps belong to the current environment, but
# register and string definitions are shared.
cat >"$tmp/in" <<'ROFF'
.pl 15v
.de YY
hit
.br
..
.it 2 YY
.in 2n
one
.ev 1
.nr ZZ 4
.ds XX yes
.nf
other
.ev
three\n(ZZ\*(XX
.br
.ev 1
last
.ev
end
.br
ROFF
compare nroff
compare troff
# A page trap may enter an environment with its own text buffers while
# the caller's partly hyphenated word remains suspended.
cat >"$tmp/in" <<'ROFF'
.pl 12v
.de YY
.ev 1
.nf
header
.ev
..
.wh 1v YY
.na
.ll 7n
.hw ab-cd-ef-gh-ij-kl-mn-op
.hy 1
x abcdefghijklmnop end
.br
ROFF
compare nroff
compare troff
# Vertical spacing and its previous value follow the active environment.
cat >"$tmp/in" <<'ROFF'
.pl 14v
.nf
.vs 20p
.ev 1
.nf
first
.ev
second
.vs
third
.ev 1
last
.ev
ROFF
compare nroff
compare troff
# The tenth saved environment fits. Out-of-range indices and a further
# push end input with status 040 and flush the active environment.
for index in 3 -1 overflow; do
    {
        printf '.pl 4v\nabc\n'
        if [ "$index" = overflow ]; then
            for i in 1 2 3 4 5 6 7 8 9 10 11; do printf '.ev 1\n'; done
        else
            printf '.ev %s\n' "$index"
        fi
        printf 'ignored\n'
    } >"$tmp/in"
    for tool in nroff troff; do
        status=0
        "$ref/$tool" <"$tmp/in" >"$tmp/want" 2>/dev/null || status=$?
        test "$status" = 32
        status=0
        "$nine" "$tool" <"$tmp/in" >"$tmp/have" 2>/dev/null || status=$?
        test "$status" = 32
        cmp "$tmp/want" "$tmp/have"
    done
done
# The initial device font comes from the environment that began the
# page, even if a second environment emits its line first.
cat >"$tmp/in" <<'ROFF'
.pl 8v
.ft B
.ps 14
one two
.ev 1
other
.br
.ev
three
.br
ROFF
compare troff
compare nroff
# .pn affects the first page before output and the next page thereafter.
# It survives empty requests, and a numbered .bp overrides it.
cat >"$tmp/in" <<'ROFF'
.pl 5v
.pn 9
.nf
first \n%
.pn +4
.pn
still \n%
.bp
second \n%
.pn 8
.bp -2
third \n%
.pn -40
.bp
zero \n%
.bp
one \n%
ROFF
compare troff
compare nroff
# Changing or disabling the .tl marker leaves the % register and
# its number format in place. A repeated page number still runs traps.
cat >"$tmp/in" <<'ROFF'
.pl 4v
.pn 5
.pc @
.af % i
.de HD
.tl |@|%|@|
..
.wh 0 HD
.nf
first \n%
.pn 5
second
third
fourth \n%
.pc
.tl |@|%|@|
.pc %
.tl |@|%|@|
ROFF
compare troff
compare nroff
# The page register is zero until output starts. .pn ignores units,
# .ns suppresses an unnumbered break, and .bp in a diversion is ignored.
cat >"$tmp/in" <<'ROFF'
.pl 6v
.pn 7i
.nr X \n%
.tl |\n%|%|%|
.nf
before \nX
.di ZZ
.bp 5
.di
.ns
.bp
same \n%
.ns
.bp +2
next \n%
ROFF
compare troff
compare nroff
# A request immediately following the last line of the page sees the
# new number. The relative change applies to the page after that.
cat >"$tmp/in" <<'ROFF'
.pl 2v
.pn 5
.nf
one
two
.pn +3
three \n%
four
five \n%
ROFF
compare nroff
compare troff
# Page lists are consumed in order. Skipped pages still run traps,
# but no later request executes once the last selected page is ejected.
cat >"$tmp/in" <<'ROFF'
.pl 4v
.nr X 0 1
.de HD
head \\n% count \\n+X
..
.wh 0 HD
.nf
first
second
third
fourth
.bp
fifth
.bp
sixth
ROFF
for list in 1 2-3 1,3- 2+4 -2 3,1 6; do
    for mode in '' -N -a; do
        "$ref/troff" $mode -o"$list" <"$tmp/in" >"$tmp/want"
        "$nine" troff $mode -o"$list" <"$tmp/in" >"$tmp/have"
        cmp "$tmp/want" "$tmp/have"
    done
done
# Page numbering may jump; ranges are matched by page number, not count.
printf '.pl 5v\n.pn 5\n.nf\nfive\n.bp 8\neight\n.bp\nnine\n' >"$tmp/in"
for list in 1 5,9 5-8 6-9 8-; do
    "$ref/nroff" -o"$list" <"$tmp/in" >"$tmp/want"
    "$nine" nroff -o"$list" <"$tmp/in" >"$tmp/have"
    cmp "$tmp/want" "$tmp/have"
done
# Terminal manual pages are numbered when headers and footers are added.
for list in 1,3-4 2- 20; do
    "$ref/troff" -N -man -o"$list" "$PLAN9/man/man1/acme.1" >"$tmp/want"
    "$nine" troff -N -man -o"$list" "$PLAN9/man/man1/acme.1" >"$tmp/have"
    cmp "$tmp/want" "$tmp/have"
done
# Read-only horizontal registers expose device units even though the
# terminal formatter stores positions and lengths in columns.
cat >"$tmp/in" <<'ROFF'
.pl 8v
.nf
initial \n(.o \n(.i \n(.l
.po 5m
.in 3m
.ll 20m
set \n(.o \n(.i \n(.l
.po +1m
.in +2m
.ll +6m
relative \n(.o \n(.i \n(.l
.ev 1
.nf
inner \n(.o \n(.i \n(.l
.ev
outer \n(.o \n(.i \n(.l
ROFF
compare nroff
compare troff
# The two control characters belong to the environment. The second
# requests a nonbreaking operation even if both characters coincide.
cat >"$tmp/in" <<'ROFF'
.pl 10v
.cc !
!c2 ?
one
?br
two
!br
!ev 1
.nf
inner
.ev
!c2 !
three
!br
four
!c2
!br
!cc
.nf
!br
'br
last
ROFF
compare nroff
compare troff
# Macro terminators still start with a literal dot after .cc changes.
# Character extraction and the request body both respect UTF-8 widths.
cat >"$tmp/in" <<'ROFF'
.pl 10v
.ccé
éde XX
macro
..
éam XX
again
..
éig
ignored
..
éds ZZ hello
éif 1 énf
éXX
.br
\*(ZZ
étr xy
x
écc
ébr
ROFF
compare nroff
compare troff
# Spaces after the control character do not force early expansion of a
# skipped branch, and a conditional may change the control itself.
cat >"$tmp/in" <<'ROFF'
.pl 6v
.nr X 0 1
.if 1 .cc !
!   if 0 !nr Y \n+X
!   nf
value \nX
!   cc
.nf
restored
ROFF
compare nroff
compare troff
# The escape character is global even across environment switches.
# .eo makes backslashes literal, and .ec without an argument resets it.
cat >"$tmp/in" <<'ROFF'
.pl 12v
.nf
.nr X 12
.ec !
!nX \nX !! !e !q !\ !-
.ev 1
.nf
!nX \nX
.eo
.ev
\nX !nX \\ \e \"literal
.ec
\nX
ROFF
compare nroff
compare troff
# Copy mode resolves single escapes at definition time. Double escapes
# survive for expansion when the macro or string is invoked.
cat >"$tmp/in" <<'ROFF'
.pl 9v
.nf
.nr X 12
.ec !
.de XX
!!nX !nX !!$1 !fBbold!fP
..
.ds ZZ !!nX
.nr X 42
.XX foo
!*ZZ
.ec
.XX foo
\*(ZZ
ROFF
compare nroff
compare troff
# A UTF-8 escape can introduce a measured label, comment or inline
# font selection, and is itself printable.
cat >"$tmp/in" <<'ROFF'
.pl 8v
.nf
.ecé
.é" comment
.if éw'a b'u>0 measured
éé ée éq
éfBboldéfP
.ec
done
ROFF
compare nroff
compare troff
# A concealed newline joins text, pairs print literally, and the
# printable escape in a macro is resolved under the caller's setting.
cat >"$tmp/in" <<'ROFF'
.pl 10v
.nf
.ec !
one!
two!
three
four!!
five
.de XX
saved !e
..
.XX
.ec
.XX
.eo
end\
literal
ROFF
compare nroff
compare troff

# tmac.an .I and .B separate six slots, including missing arguments.
# Font changes in the last occupied slot leave no word behind (mntgen.4).
cat >"$tmp/in" <<'ROFF'
.TH UNIT 1
.SH NAME
.I service \fR
file.
.br
.B service \fR
file.
.br
.I first.
second
.br
.B one two three four five six.
seven
ROFF
"$ref/troff" -N -man <"$tmp/in" >"$tmp/want"
"$nine" troff -N -man <"$tmp/in" >"$tmp/have"
cmp "$tmp/want" "$tmp/have"
"$(dirname "$nine")/troff" -N -man <"$tmp/in" >"$tmp/have"
cmp "$tmp/want" "$tmp/have"
