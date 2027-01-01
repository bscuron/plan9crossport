#!/bin/sh
# Check the same counts and data as the Ioproc tests in src/ioproc.zig.
set -eu
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/ref.c" <<'C'
#include <u.h>
#include <libc.h>
#include <thread.h>

void
threadmain(int argc, char **argv)
{
    Ioproc *io;
    int fd;
    char buf[16], packets[] = "\005\0\0\0a\006\0\0\0bc";

    io = ioproc();
    assert(ioopen(io, "missing", OREAD) < 0);
    fd = create("data", OWRITE, 0600);
    assert(iowrite(io, fd, "a\0bxyz", 6) == 6);
    ioclose(io, fd);
    fd = ioopen(io, "data", OREAD);
    assert(ioread(io, fd, buf, 2) == 2);
    assert(ioreadn(io, fd, buf+2, 7) == 4);
    assert(memcmp(buf, "a\0bxyz", 6) == 0);
    assert(ioread(io, fd, buf, 9) == 0);
    assert(ioreadn(io, fd, buf, 9) == 0);
    ioclose(io, fd);
    iosleep(io, 0);

    fd = create("messages", OWRITE, 0600);
    assert(iowrite(io, fd, packets, 11) == 11);
    ioclose(io, fd);
    fd = ioopen(io, "messages", OREAD);
    assert(ioread9pmsg(io, fd, buf, 16) == 16);
    assert(memcmp(buf, packets, 5) == 0);
    assert(ioread9pmsg(io, fd, buf, 16) == 16);
    assert(memcmp(buf, packets+5, 6) == 0);
    assert(ioread9pmsg(io, fd, buf, 16) == 16);
    ioclose(io, fd);
    closeioproc(io);
    threadexitsall(nil);
}
C
cc -I"$PLAN9/include" "$tmp/ref.c" -L"$PLAN9/lib" -lthread -l9 -lm -lpthread -o "$tmp/ref"
(cd "$tmp" && timeout 10 ./ref)
zig test src/thread.zig -lc --test-filter ioproc --test-no-exec -femit-bin="$tmp/port"
timeout 20 "$tmp/port"
