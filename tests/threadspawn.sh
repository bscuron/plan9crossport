#!/bin/sh
# Compare child status, descriptor ownership, shared offsets and cwd with C.
set -eu
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/ref.c" <<'C'
#include <u.h>
#include <libc.h>
#include <thread.h>

static int
spawn(char *command, char *dir, int output)
{
    int files[3], pid;
    char *args[] = {"sh", "-c", command, nil};

    files[0] = open("/dev/null", OREAD);
    files[1] = files[2] = output;
    pid = threadspawnd(files, "/bin/sh", args, dir);
    assert(pid > 0);
    return pid;
}

void
threadmain(int argc, char **argv)
{
    int first, second, fd, files[3], pid;
    char *args[] = {"missing", nil};
    char buf[32];
    Waitmsg *msg;

    threadwaitchan();
    first = spawn("exit 7", nil, open("/dev/null", OWRITE));
    second = spawn("exit 0", "missing-p9-child-directory", open("/dev/null", OWRITE));
    msg = procwait(second);
    assert(msg->pid == second && strcmp(msg->msg, "") == 0);
    free(msg);
    msg = procwait(first);
    assert(msg->pid == first && strcmp(msg->msg, "7") == 0);
    assert(msg->time[0]+msg->time[1] == msg->time[2]);
    free(msg);

    fd = create("output", OWRITE, 0600);
    files[0] = open("/dev/null", OREAD);
    files[1] = files[2] = fd;
    assert(threadspawn(files, "./missing", args) == -1);
    close(files[0]);
    assert(write(fd, "start ", 6) == 6);
    pid = spawn("cat input; printf ' err' >&2", "sub", fd);
    msg = procwait(pid);
    assert(msg->pid == pid && strcmp(msg->msg, "") == 0);
    fd = open("output", OREAD);
    assert(read(fd, buf, sizeof buf) == 15);
    assert(memcmp(buf, "start local err", 15) == 0);
    threadexitsall(nil);
}
C
mkdir "$tmp/sub"
printf local >"$tmp/sub/input"
cc -I"$PLAN9/include" "$tmp/ref.c" -L"$PLAN9/lib" -lthread -l9 -lm -lpthread -o "$tmp/ref"
(cd "$tmp" && timeout 15 ./ref)
cat >"$tmp/await.c" <<'C'
#include <signal.h>
#include <u.h>
#include <libc.h>

static void
check(char *command, char *expected)
{
    char record[128], *end;
    int pid, n, i;
    ulong field[4];

    pid = fork();
    assert(pid >= 0);
    if(pid == 0){
        if(command == nil){
            signal(SIGTERM, SIG_DFL);
            raise(SIGTERM);
            _exit(127);
        }
        execl("/bin/sh", "sh", "-c", command, (char*)nil);
        _exit(127);
    }
    n = awaitfor(pid, record, sizeof record);
    assert(n > 0 && n == strlen(record));
    end = record;
    for(i = 0; i < 4; i++){
        field[i] = strtoul(end, &end, 10);
        assert(*end++ == ' ');
    }
    assert(field[0] == pid && field[1]+field[2] == field[3]);
    if(strcmp(end, expected)) sysfatal("cmd=%s record=[%s] expected=[%s]", command, record, expected);
}

void
main(void)
{
    check("exit 0", "''");
    check("exit 7", "7");
    check(nil, "'signal: kill'");
    exits(nil);
}
C
cc -I"$PLAN9/include" "$tmp/await.c" -L"$PLAN9/lib" -l9 -lm -lpthread -o "$tmp/await"
timeout 15 "$tmp/await"
zig test src/thread.zig -lc --test-filter threadspawn --test-no-exec -femit-bin="$tmp/port"
timeout 25 "$tmp/port"
