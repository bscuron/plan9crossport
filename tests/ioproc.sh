#!/bin/sh
# Check the same counts and data as the Ioproc tests in src/ioproc.zig.
set -eu
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/ref.c" <<'C'
#include <u.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <libc.h>
#include <thread.h>

static void
checkrecvfd(Ioproc *io)
{
    int s[2], f[2], fd;
    char byte = 'K';
    struct iovec iov = { &byte, 1 };
    struct msghdr msg;
    struct cmsghdr *h;
    union { char data[CMSG_SPACE(sizeof(int))]; struct cmsghdr aligned; } control;

    assert(pipe(s) == 0 && pipe(f) == 0);
    assert(fcntl(f[0], F_SETFL, O_NONBLOCK) == 0);
    assert(fcntl(f[0], F_SETFD, FD_CLOEXEC) == 0);
    memset(&msg, 0, sizeof msg);
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = control.data;
    msg.msg_controllen = CMSG_LEN(sizeof(int));
    h = CMSG_FIRSTHDR(&msg);
    h->cmsg_level = SOL_SOCKET;
    h->cmsg_type = SCM_RIGHTS;
    h->cmsg_len = CMSG_LEN(sizeof(int));
    memmove(CMSG_DATA(h), f, sizeof(int));
    assert(sendmsg(s[0], &msg, 0) == 1);
    fd = iorecvfd(io, s[1]);
    assert(fd >= 0);
    assert((fcntl(fd, F_GETFL) & O_NONBLOCK) != 0);
    assert((fcntl(fd, F_GETFD) & FD_CLOEXEC) == 0);
    close(fd);
    close(s[0]); close(s[1]);
    close(f[0]); close(f[1]);
}

void
threadmain(int argc, char **argv)
{
    Ioproc *io;
    int fd;
    NetConnInfo *meta;
    char buf[16], packets[] = "\005\0\0\0a\006\0\0\0bc";

    io = ioproc();
    checkrecvfd(io);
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
zig test src/thread.zig -lc --test-filter ioproc --test-filter 'lib9 recvfd' --test-no-exec -femit-bin="$tmp/port"
timeout 20 "$tmp/port"
