#!/bin/sh
# Offline differential checks against the installed libhtml and lib9.
set -eu
plan9=${PLAN9:-../plan9port}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/probe.c" <<'PROBE'
#include <u.h>
#include <libc.h>
#include <draw.h>
#include <html.h>

void *emalloc(ulong n) { return mallocz(n, 1); }
void *erealloc(void *p, ulong n) { return realloc(p, n); }

Item *
reference(uchar *data, int n, int charset, int plain, Docinfo **doc)
{
    Rune src[] = {'s', 0};
    return parsehtml(data, n, src, plain ? TextPlain : TextHtml, charset, doc);
}

Item *successor(Item *i) { return i->next; }
int itemtag(Item *i) { return i->tag; }
uint itemstate(Item *i) { return i->state; }
int fontid(Item *i) { return ((Itext*)i)->fnt; }
Rune *itemtext(Item *i) { return ((Itext*)i)->s; }
int spacerkind(Item *i) { return ((Ispacer*)i)->spkind; }
PROBE
cc -I"$plan9/include" -c "$tmp/probe.c" -o "$tmp/probe.o"
cp "$plan9/lib/lib9.a" "$tmp/lib9.a"
ar d "$tmp/lib9.a" main.o
zig test -lc "$tmp/probe.o" "$plan9/lib/libhtml.a" "$tmp/lib9.a" \
    --dep html -Mroot=tests/htmlcharset.zig -Mhtml=src/html.zig
