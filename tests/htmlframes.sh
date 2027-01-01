#!/bin/sh
# Compare serialized documents from the installed libhtml and the Zig port.
set -eu
plan9=${PLAN9:-../plan9port}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/probe.c" <<'PROBE'
/* Offline metadata probe for the installed plan9port libhtml. */
#include <u.h>
#include <libc.h>
#include <draw.h>
#include <html.h>

void *emalloc(ulong n) { return mallocz(n, 1); }
void *erealloc(void *p, ulong n) { return realloc(p, n); }

static void
frames(Kidinfo *k, int depth)
{
    int i;
    for(; k; k=k->next){
        print("kid %d %d %S %S %d %d %d %d rows", depth, k->isframeset,
            k->src, k->name, k->marginw, k->marginh, k->framebd, k->flags);
        for(i=0; i<k->nrows; i++)
            print(" %d", k->rows[i].kindspec);
        print(" cols");
        for(i=0; i<k->ncols; i++)
            print(" %d", k->cols[i].kindspec);
        print("\n");
        frames(k->kidinfos, depth+1);
    }
}

static void
document(char *input, int inspect)
{
    Docinfo *d;
    Item *i;
    Iimage *img;
    Anchor *a;
    i = parsehtml((uchar*)input, strlen(input), toStr((uchar*)"source", 6, UTF_8),
        TextHtml, UTF_8, &d);
    if(inspect){
        printitems(i, "items");
        fprint(2, "valid %d\n", validitems(i));
        return;
    }
    print("doc %S %S %S %d %d %d %d %d %S\n", d->base, d->doctitle, d->refresh,
        d->mediatype, d->scripttype, d->hasscripts, d->frameid, d->target, targetname(d->target));
    print("background %d %S %S\n", d->background.color, d->background.image,
        d->backgrounditem ? d->backgrounditem->imsrc : nil);
    for(img=d->images; img; img=img->nextimage)
        print("image %S %d\n", img->imsrc, img->align);
    for(a=d->anchors; a; a=a->next)
        print("target %d %S\n", a->target, targetname(a->target));
    for(; i; i=i->next)
        if(i->tag == Itexttag)
            print("text %ud [%S]\n", i->state, ((Itext*)i)->s);
    frames(d->kidinfo, 0);
}

void
main(int argc, char **argv)
{
    int i, inspect;
    inspect = argc > 1 && strcmp(argv[1], "--items") == 0;
    for(i=1+inspect; i<argc; i++)
        document(argv[i], inspect);
    exits(nil);
}
PROBE
cc -I"$plan9/include" "$tmp/probe.c" -L"$plan9/lib" -lhtml -l9 -lm -o "$tmp/original"
zig build-exe -lc --dep html -Mroot=tests/htmlframes.zig -Mhtml=src/html.zig -femit-bin="$tmp/port"

check() {
    "$tmp/original" "$@" >"$tmp/expected" 2>&1
    "$tmp/port" "$@" >"$tmp/actual"
    diff -u "$tmp/expected" "$tmp/actual"
}

check '<title> A &amp; B </title>before<frameset rows="20%,*" cols="100 2*"><frame src=" a b " scrolling=no noresize><frame src=c name=x scrolling=yes frameborder=0 marginwidth=3 marginheight=4><frameset cols="*,*"><frame src=y></frameset></frameset>after'
check '<frameset><frame></frameset>'
check '<frameset rows="10,20"><frame name=one><frame name=two><frame name=too_many></frameset>'
check 'a<frameset><frame src=x><frame name=Y>incomplete'
check '<frameset rows="1in,2.54cm" cols="3*,0,*,30%"><frame name=top scrolling=auto><frame src=test noresize=0></frameset>'
check '<base href=alt target=Panel><meta http-equiv=Refresh content="5; URL=next &amp; more"><meta http-equiv=content-script-type content=text/javascript><script>unused</script><body bgcolor=green background=" b g "><img src=x><a href=l target=panel>abc</a><a href=q target=_blank>q</a>'
check '<base target=X><a href=x target="">Q</a><a href=y>Y</a>'
check '<title>a<!--x--> b</title><body background=X>ok'
check '<title>t<b>bold</b></title><meta http-equiv=content-script-type content=javascript><script>x</script>after'
check '<meta http-equiv=content-script-type content=JScript1.1><frame src=w>out'
check '<noframes>x</noframes>y<noscript>z</noscript><iframe src=foo>text</iframe><nobr>abcd</nobr>'
check '<noframes><meta http-equiv=refresh content=x><a href=x target=t>hidden</a><img src=foo><title>hidden</title></noframes>after'
check '<noframes><body>body fallback</body></noframes>end'

# One process per group, preserving named frame targets across parses.
check '<base target=Panel><a href=a target=left>x</a><a href=b target=right>y</a>' \
      '<base target=right><a href=c target=Panel>z</a><a href=d target=panel>q</a>' \
      '<base target=panel><a href=e target=_self>t</a><a href=f target=left>u</a>'
check '<base target=a><a href=x target=b><a href=x target=c><a href=x target=d>' \
      '<base target=e><a href=x target=f><a href=x target=g><a href=x target=h>' \
      '<base target=h><a href=x target=a>reused</a>'

check --items '' '<b>Hi</b> a&nbsp;b<hr size=4 width=20%><img src=x alt=q align=right ismap><br clear=all><ol><li>x<li>y</ol>'
check --items '<form><input type=submit><select name=test></select><textarea>abc</textarea></form><table width=2*><tr><td>a<td>b</table>'
check --items '<table align=left><tr><td>q</table>after' '<hr size=0 width=2*><img src=x align=center usemap=#local><span>X</span>'
check --items '<img src=x width=12345>' '<hr size=12345><img src=x>' '<table border=99999><tr><td>X</table>'
check --items '<table><tr><td><img src=x width=99999></table>' '<a name=x href=y>A</a><div align=right>Z</div>'
check --items "<img src=$(printf '%02200d' 0)>"
check --items "<img src=$(printf '%01987d' 0)αβ>"
