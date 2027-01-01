#!/bin/sh
# Repeat src/hio.zig fixtures against the pinned libhttpd archive.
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
    char *dump;
    char reply[] = "Content-Length: 3\r\n\r\nabc1\r\nx\r\n2\r\nyz\r\n0\r\n\r\n";
    char data[] = "3;ext\r\na\0b\r\n2\ncd\n0\r\nZ";
    char buf[100];
    int fd, i;

    fd = create("data", ORDWR, 0600);
    assert(write(fd, data, sizeof data-1) == sizeof data-1);
    seek(fd, 0, 0);
    assert(hinit(&src, fd, Hread) == 0);
    body = hbodypush(&src, 99, &te);
    assert(body != nil);
    for(i=0; i<5; i++)
        assert(hgetc(body) == "a\0bcd"[i]);
    assert(hgetc(body) == -1 && !hiserror(body));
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
    exits(nil);
}
C
cc -I"$PLAN9/include" "$tmp/ref.c" -L"$PLAN9/lib" -lhttpd -l9 -lm -lpthread -o "$tmp/ref"
(cd "$tmp" && timeout 10 ./ref)
zig test src/hio.zig -lc --test-filter Hio
