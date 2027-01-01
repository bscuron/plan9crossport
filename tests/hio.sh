#!/bin/sh
# Repeat the Hio and HTTP formatting fixtures against the pinned libhttpd archive.
set -eu
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/ref.c" <<'C'
#include <u.h>
#include <libc.h>
#include <httpd.h>

void
main(void)
{
    static Hio src, out;
    Hio *body;
    HFields te = {"CHUNKED", nil, nil};
    HSPairs param = {"k", "v", nil};
    HFields invalid = {"chunked", &param, nil}, chain = {"identity", nil, &te};
    static char pad[Hsize-1];
    char *dump;
    char reply[] = "Content-Length: 3\r\n\r\nabc1\r\nx\r\n2\r\nyz\r\n0\r\n\r\n";
    char data[] = "3;ext\r\na\0b\r\n2\ncd\n0\r\nZ";
    char httpfmtreply[] = "[Thu, 01 Jan 1970 00:00:00 GMT][     a%20%][&lt;&a   ] %3bb%25 x&amp;y 42\n";
    char buf[100];
    int fd, i;

    fd = create("data", ORDWR, 0600);
    assert(write(fd, data, sizeof data-1) == sizeof data-1);
    seek(fd, 0, 0);
    assert(hinit(&src, fd, Hread) == 0);
    assert(hbodypush(&src, 99, &invalid) == nil);
    assert(hbodypush(&src, 99, &chain) == nil);
    body = hbodypush(&src, 99, &te);
    assert(body != nil);
    for(i=0; i<5; i++)
        assert(hgetc(body) == "a\0bcd"[i]);
    assert(hgetc(body) == -1 && !hiserror(body));
    assert(hbuflen(&src, src.pos) == 1);
    assert(hgetc(&src) == 'Z');
    free(body);
    assert(hload(&src, "r a\200b\200\200c") == 0);
    dump = hunload(&src);
    assert(strcmp(dump, "r a\200b\200\200c") == 0);
    for(i=0; i<5; i++)
        assert(hgetc(&src) == (uchar)"a\0b\200c"[i]);
    hclose(&src);

    assert(hinit(&out, create("out", OWRITE, 0600), Hwrite) == 0);
    hwrite(&out, "abc", 3);
    hlflush(&out);
    hxferenc(&out, 1);
    hputc(&out, 'x');
    hflush(&out);
    hflush(&out);
    hwrite(&out, "yz", 2);
    hclose(&out);
    fd = open("out", OREAD);
    assert(read(fd, buf, sizeof buf) == sizeof reply-1);
    assert(memcmp(buf, reply, sizeof reply-1) == 0);
    close(fd);

    assert(hinit(&out, create("formatted", OWRITE, 0600), Hwrite) == 0);
    hxferenc(&out, 1);
    memset(pad, 'a', sizeof pad);
    assert(hwrite(&out, pad, sizeof pad) == sizeof pad);
    assert(hbuflen(&out, out.pos) == 1);
    assert(hprint(&out, "%s", "λ!") == 0);
    assert(hbuflen(&out, out.pos) == Hsize-3);
    hclose(&out);
    fd = open("formatted", OREAD);
    assert(read(fd, buf, 6) == 6 && memcmp(buf, "7fff\r\n", 6) == 0);
    seek(fd, sizeof pad, 1);
    assert(read(fd, buf, sizeof buf) == 15);
    assert(memcmp(buf, "\r\n3\r\nλ!\r\n0\r\n\r\n", 15) == 0);
    close(fd);
    assert(hinit(&out, create("httpfmt", OWRITE, 0600), Hwrite) == 0);
    fmtinstall('D', hdatefmt);
    fmtinstall('U', hurlfmt);
    fmtinstall('H', httpfmt);
    assert(hprint(&out, "[%40.5D][%10.5U][%-9.6H] %U %H %d\n", (ulong)0, "a %", "<&", "λ%", "x&y", 42) == 0);
    hclose(&out);
    fd = open("httpfmt", OREAD);
    assert(read(fd, buf, sizeof buf) == sizeof(httpfmtreply)-1);
    assert(memcmp(buf, httpfmtreply, sizeof(httpfmtreply)-1) == 0);
    close(fd);
    exits(nil);
}
C
cc -I"$PLAN9/include" "$tmp/ref.c" -L"$PLAN9/lib" -lhttpd -lbin -l9 -lm -lpthread -o "$tmp/ref"
(cd "$tmp" && timeout 10 ./ref)
zig test src/httpd.zig -lc --test-filter Hio
