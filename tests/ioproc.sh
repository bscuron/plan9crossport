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
    NetConnInfo *meta;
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
    assert(iodial(io, "unix!data", "tcp!127.0.0.1!0", nil, nil) < 0);
    assert(iodial(io, argv[1], "unix!data", nil, nil) < 0);
    assert(iodial(io, "tcp!*!1", "invalid", nil, nil) < 0);
    fd = iodial(io, argv[1], "udp!127.0.0.1!0", nil, nil);
    assert(fd >= 0);
    meta = getnetconninfo(nil, fd);
    assert(meta != nil && atoi(meta->lserv) != 0);
    assert(strcmp(meta->raddr, argv[1]) == 0);
    freenetconninfo(meta);
    ioclose(io, fd);
    assert(iodial(io, argv[2], argv[2], nil, nil) < 0);
    fd = iodial(io, argv[2], "udp!127.0.0.1!0", nil, nil);
    assert(fd >= 0);
    assert(iowrite(io, fd, "ok", 2) == 2);
    ioclose(io, fd);
    closeioproc(io);
    threadexitsall(nil);
}
C
cc -I"$PLAN9/include" "$tmp/ref.c" -L"$PLAN9/lib" -lthread -l9 -lm -lpthread -o "$tmp/ref"
(cd "$tmp" && python3 - <<'PYTHON'
import socket
import subprocess
with socket.socket() as tcp, socket.socket(type=socket.SOCK_DGRAM) as udp:
    tcp.bind(('127.0.0.1', 0))
    tcp.listen()
    udp.bind(('127.0.0.1', 0))
    udp.settimeout(3)
    subprocess.run(['./ref', f'tcp!127.0.0.1!{tcp.getsockname()[1]}',
                    f'udp!127.0.0.1!{udp.getsockname()[1]}'], check=True, timeout=10)
    assert udp.recv(16) == b'ok'
PYTHON
)
zig test src/thread.zig -lc --test-filter ioproc --test-no-exec -femit-bin="$tmp/port"
timeout 20 "$tmp/port"
