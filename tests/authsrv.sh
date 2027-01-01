#!/bin/sh
# Only synthetic byte arrays. No auth server or system configuration.
set -eu
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/record.c" <<'C'
#include <u.h>
#include <libc.h>
#include <authsrv.h>

void
main(void)
{
    Ticketreq req;
    char raw[142], result[142];
    int i;
    for(i=0; i<142; i++)
        raw[i] = i;
    convM2TR(raw, &req);
    assert(memcmp(req.chal, raw+77, 8) == 0);
    memset(result, 255, sizeof result);
    assert(convTR2M(&req, result) == 141);
    raw[28] = raw[76] = raw[112] = raw[140] = 0;
    assert(memcmp(raw, result, 141) == 0 && (uchar)result[141] == 255);
    assert(nvcsum("", 0) == 9 && nvcsum("\377\002", 2) == 10);
    exits(nil);
}
C
cc -I"$PLAN9/include" "$tmp/record.c" -L"$PLAN9/lib" -lauthsrv -l9 -lm -lpthread -o "$tmp/record"
"$tmp/record"
zig test src/authsrv.zig -lc
