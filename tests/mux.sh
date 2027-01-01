#!/bin/sh
# Force both muxrpcstart calls to return before the transport accepts a
# write, then deliver replies in reverse order over unbuffered channels.
set -eu
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/mux.c" <<'C'
#include <u.h>
#include <libc.h>
#include <thread.h>
#include <mux.h>

typedef struct Packet Packet;
struct Packet {
    int tag;
    int value;
};
static Channel *sent, *incoming;

static int
settag(Mux *m, void *packet, uint tag)
{
    ((Packet*)packet)->tag = tag;
    return 0;
}

static int
gettag(Mux *m, void *packet)
{
    return ((Packet*)packet)->tag;
}

static int
writepacket(Mux *m, void *packet)
{
    sendp(sent, packet);
    return 0;
}

static void*
readpacket(Mux *m)
{
    return recvp(incoming);
}

static Packet*
finish(Muxrpc *r)
{
    void *packet = nil;
    while(!muxrpccanfinish(r, &packet))
        sleep(1);
    return packet;
}

void
threadmain(int argc, char **argv)
{
    Mux m = {0};
    Packet a = {0,41}, b = {0,42}, c = {0,43};
    Packet *first, *second, *third;
    Muxrpc *r1, *r2, *r3;

    sent = chancreate(sizeof(void*), 0);
    incoming = chancreate(sizeof(void*), 0);
    m.gettag = gettag;
    m.settag = settag;
    m.recv = readpacket;
    m.send = writepacket;
    m.mintag = 3;
    m.maxtag = 7;
    muxinit(&m);
    muxprocs(&m);
    r1 = muxrpcstart(&m, &a);
    r2 = muxrpcstart(&m, &b);
    first = recvp(sent);
    second = recvp(sent);
    if(first != &a || second != &b || a.tag != 3 || b.tag != 4)
        sysfatal("send order or tags");
    sendp(incoming, second);
    sendp(incoming, first);
    if(finish(r1)->value != 41 || finish(r2)->value != 42)
        sysfatal("reply dispatch");
    r3 = muxrpcstart(&m, &c);
    third = recvp(sent);
    if(third->tag != 4)
        sysfatal("tag reuse");
    sendp(incoming, third);
    if(finish(r3)->value != 43)
        sysfatal("third reply");
    threadexitsall(nil);
}
C
cc -I"$PLAN9/include" "$tmp/mux.c" -L"$PLAN9/lib" -lmux -lthread -l9 -lm -lpthread -o "$tmp/reference"
timeout 10 "$tmp/reference"
zig test src/mux.zig -lc --test-no-exec -femit-bin="$tmp/port"
timeout 10 "$tmp/port"
