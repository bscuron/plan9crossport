#!/bin/sh
# Optional exact output checks against the installed diagram tools.
set -eu
: "${PLAN9:?set PLAN9 to a built plan9port tree}"
nine=${NINE:-zig-out/bin/9}
tmp=$(mktemp -d)
trap 'rm -f "$tmp/input" "$tmp/ref" "$tmp/got" "$tmp/points" "$tmp/shapes"; rmdir "$tmp"' EXIT

compare_diagram() {
    command_name=$1
    shift
    "$PLAN9/bin/$command_name" "$@" <"$tmp/input" >"$tmp/ref"
    "$nine" "$command_name" "$@" <"$tmp/input" >"$tmp/got"
    if ! cmp -s "$tmp/ref" "$tmp/got"; then
        echo "$command_name $* produced different output for" >&2
        cat "$tmp/input" >&2
        diff -u "$tmp/ref" "$tmp/got" >&2
        exit 1
    fi
}

check_pictures() {
    for renderer in pic svgpic tpic; do
        compare_diagram "$renderer"
    done
}

while IFS= read -r picture; do
    printf '.PS\n%s\n.PE\n' "$picture" >"$tmp/input"
    check_pictures
done <<'PICTURES'
arc
arc cw
arc up
arc left cw
arc to 2,0
arc from 1,0 to 0,-1 at 0,0
arc from 0,0 to 2,0 rad 1
arc cw ->
arc cw <- from 1,0 to 0,1 at 0,0
A: arc cw; line from A.start to A.end
arc at 1,1
arc rad 0 from 0,0 to 2,0
arc <-> cw from 0,0 to 1,1 rad 1
A: arc; line from A.ne to A.sw
arc from 1,1 to 2,2 cw; arc; arc cw
arc -> from 0,1 to 1,0 at 0,0
box; box; line from 1st box.n to 2nd box.s
A: box; B: circle; line from top of A to right of B
A: box; B: circle at 2,1; line from (A,B) to (B,A)
box; box; box; arrow from 2nd last box.n to last box.n
A: box; B: circle at 2,1; arrow from .3<A,B> to .9<A,B>
box; box; box; arrow from last last box.n to last box.n
A: box; B: circle at 2,1; line from (A.e,B.n) to (B,A)
A: line from 0,0 to 1,1; arrow from A.n to A.s
A: box; B: circle; line from A.ne.x,A.ne.y to B.x,B.y
A: box; B: box wid A.width ht A.height
Z: [ A: box; B: circle ]; line from Z.A.n to Z.B.s
A: box; Z: [ A: circle ]; line from A.w to Z.A.e
A: box; Z: [ B: circle; C: box ] with .B.e at A.e; arrow from A.w to Z.C.n
Z: [ A: box; B: circle ] at 2,2; line from last [].A.n to first [].B.s
Z: [ h=1; A: box ht h ]; box ht Z.h
Z: [ A: box; B: circle ] with .nw at 2,2; line from Z.A.ne to Z.B.sw
circle sprintf("%g+%g=%g",1,2,3)
box sprintf("Load %.1f%%", 12.5) above
A: box; sprintf("height=%g", A.height) at A.n
box sprintf("%+04.1f %.3e",1.2,3.4)
A: circle; B: box; line from A to B sprintf("width=%g", B.wid) above
if !(1>2) && (2+2==4) then {box} else {circle}
if sprintf("%g",1) == "1" then {box} else {ellipse}
foo = bar = 1; box wid foo ht bar
box sprintf("%g %g %g",2^3^2,-2^2,7.7%2.1)
for i=1 to 3 do {box; i=i+1}
for i=1 to 3 do {if i%2 == 0 then {box} else {circle}}
print "hello"; print 3/7; print -0.0; print sprintf("x=%g",2)
print min(2,3); print (3+4),5; print (1+3)*5; print 3<5; print Here
A: box; B: circle; print .5<A,B>; print (A,B); print A+(1,2); print A.w.x
A: box; print top of A; print A.ne; print last box; print A.wid+A.ht
A: line right 1 then up 1; print A; print A.ne; print A.c; print A.start; print A.end; print A.x
A: move right 2; print A; print A.c; print A.start; print A.end; print A.x
A: [ foo=3; B: circle ]; print A.foo; print A.B; print A.B.e
for i=1 to 3 do {print i}
foo=3; boxht=7; boxwid=4; reset boxht; print boxht; print boxwid; reset; print foo; print boxwid
scale=2; reset boxht, circlerad; print boxht; print boxwid; reset scale; print scale; print boxwid; print circlerad
scale=3; [ scale=2; print boxwid; box ]; print boxwid; print scale
PICTURES

printf '1,2 "hello, world"\n3 4 "cool"\n' >"$tmp/points"
printf 'define icon @box "first"\ncircle "second"@\nicon\n' >"$tmp/shapes"
printf '.lf 72    chapter.roff\n.PS\ninclude "%s"\n.PE\n.lf 12\n.PS\ncircle\n.PE\n' "$tmp/shapes" >"$tmp/input"
check_pictures
printf '.PS\ninclude "%s" through {box $3 at $1,$2}\n.PE\n' "$tmp/points" >"$tmp/input"
check_pictures
printf '.lf 72    chapter.roff\n.G1\ninclude "%s" through {$3 at $1,$2}\n.G2\n.lf 12\n.G1\n.lf 300 foo\n.ps 14\n1 2\n.G2\n' "$tmp/points" >"$tmp/input"
compare_diagram grap -l
cat >"$tmp/input" <<'GRAPH'
.G1
define icon @circle@
.ds V icon
pic box "first"; circle; arrow
1 2
.G2
GRAPH
compare_diagram grap -l
printf '.PS\ncopy "%s"\n.PE\n' "$tmp/shapes" >"$tmp/input"
check_pictures
printf '.PS\ncopy "%s" thru {box $3 at $1,$2}\n.PE\n' "$tmp/points" >"$tmp/input"
check_pictures
cat >"$tmp/input" <<'PICTURE'
.PS
copy thru {box $3 at $1,$2} until "end"
1,2 "red, yellow"
end extra
circle
.PE
PICTURE
check_pictures
printf '.PS\n.ps 14\nline dotted .1 right .2\n.PE\n.PS\nbox dashed\n.PE\n' >"$tmp/input"
compare_diagram tpic
printf '.PS 4 5\nbox dashed\n.PE\n' >"$tmp/input"
compare_diagram tpic
printf '.G1\ncopy "%s" thru {$3 at $1,$2}\n.G2\n' "$tmp/points" >"$tmp/input"
compare_diagram grap -l
cat >"$tmp/input" <<'GRAPH'
.G1
coord A x 0,10 y 0,20
coord B x 0,100 y 0,200
draw A dashed
draw B dotted
next A at A 1,2
next B at B 30,40
next A at A 3,4
next B at B 40,50
.G2
GRAPH
compare_diagram grap -l
cat >"$tmp/input" <<'GRAPH'
.G1
coord A x 1,100 y 1,100
coord B x 1,10 y 1,10
a=0.3
ticks right in a at A 10,20 at B 1,2
grid x from A 10 to 30 by 10 from B 1 to 3
.G2
GRAPH
compare_diagram grap -l
cat >"$tmp/input" <<'GRAPH'
.G1
frameht=3; framewid=6
coord x 0,10 y 0,10
graph First
draw dashed
1 2
2 4
graph Second with .sw at First.se + (0.5,0)
1 2
.G2
.G1
1 2
.G2
.G1
draw solid
.G2
GRAPH
compare_diagram grap -l
printf '.G1\ndraw sprintf("x=%%g",5) dashed\n1 2\n2 4\n.G2\n' >"$tmp/input"
compare_diagram grap -l
printf '.G1\nprint frameht+framewid\nprint sprintf("n=%%g",2)\nprint ticklen\n.G2\n' >"$tmp/input"
"$PLAN9/bin/grap" -l <"$tmp/input" >"$tmp/ref" 2>"$tmp/points"
"$nine" grap -l <"$tmp/input" >"$tmp/got" 2>"$tmp/shapes"
cmp "$tmp/ref" "$tmp/got"
cmp "$tmp/points" "$tmp/shapes"
while IFS= read -r statement; do
    printf '.G1\ncoord x 0,100 y 0,100\n%s\n.G2\n' "$statement" >"$tmp/input"
    compare_diagram grap -l
done <<'GRAPH'
coords x 0,20 y 0,30; 1 2
tick top from 1 to 5 step 2
gridlines y tick off from 1 to 3
gridline x dotted at 2,4
grids left at 10,20
labels top "aliased"
for i=1 to 5 step 2 do {next at i,i}
for i=1 to 3 do {next at i,i; i=i+1}
ticks top in sqrt(0.01) at 1,2
+ 1 - 2, + 3
1 2 # trailing comment
frame ht frameht+1 wid framewid*2
line from (1+2),3 to 4,5
plot 3 "%.1f" size + 2 at 1,2
plot 3 sprintf("v=%g",6) at 1,2
ticks left at 1 sprintf("A%g",2),3 "x"
ticks top from 1 to 2 sprintf("x%g",3)
ticks bottom at 1,2 at 3,4
ticks bottom at 2 "hi",4,6 at 7,8
ticks top at 1,2 bottom at 5,6
ticks left from 2 to 4 by 1 bottom at 3,6
ticks bottom in .2 at 1,2 out .3 at 4,5
ticks top in (1/10) at 1,2
ticks top down .2 at 3,4 up .1 at 5,6
ticks left off bottom at 0,1
ticks bottom left off
grid x dotted .05 at 1,2 dashed 0 at 2,3
grid x dotted from 1 to 3 y dashed at 4 "Y",5 "other"
grid x ticks off from 2 to 4 y from 5 to 6
grid ticks off x from 2 to 4
grid x up .5 at 2 "X" down .25 at 5 "Y"
grid bottom right .3 from 1 to 3
ticks bottom from 10 to 2 by - 2 "%.1f"
ticks right from 64 to 1 by / 2 "r=%g"
ticks bottom from 10 to 80 by * 2
ticks left at 5 "first", 10, 15 "X=%.2f"
grid x dotted from 0 to 20 by 5
grid y ticks off dashed from 0 to 20 by 5
grid y dashed at 5 "ABC", 6, 7 "Y=%g"
label top "hi" above "there" ljust size + 2 "test" down 0.4
label left "a" width 1
plot sprintf("x=%.1f, y=%g",1.2,3) at 5,10
ticks top left 0.4 up 0.1 from 0 to 2
if 1<2 && 2<=2 then {1 2} else {2 4}
if "a" == "b" then {1 2} else {3 4}
for i=1 to 3 do {if i%2 == 0 then {next at i, i} else {next at i,2*i}}
GRAPH
printf '1 2 3 4 5\n2 3 4 5 6\n' >"$tmp/input"
compare_diagram graph -o 4 -p rbrg
