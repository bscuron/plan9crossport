"""Compare lib9 exit order, per-process registrations and status in private children."""
import os
from pathlib import Path
import subprocess as sp
import tempfile

reference = r"""
#include <u.h>
#include <libc.h>
#include <bio.h>
static Biobuf writer;
static void a(void){ write(1, "A", 1); }
static void b(void){ write(1, "B", 1); }
static void d(void){ write(1, "D", 1); }
static void e(void){ write(1, "E", 1); }
static void c(void){
    write(1, "C", 1);
    atexitdont(b);
    atexit(d);
    atexit(e);
}
void main(int argc, char **argv){
    int i;
    atexit(a);
    switch(argv[1][0]){
    case 'o':
        atexit(b); atexit(a); atexit(c);
        atexitdont(a);
        atexit(e); atexit(a);
        exits("");
    case 'f':
        for(i=1; i<33; i++)
            if(!atexit(a)) exits("early");
        if(atexit(b)) exits("late");
        atexitdont(a);
        atexit(b);
        exits("failure");
    case 'p':
        if(fork()==0){
            atexit(b);
            exits(nil);
        }
        waitpid();
        exits(nil);
    case 'b':
        Binit(&writer, 1, OWRITE);
        Bputc(&writer, 'X');
        atexit(b);
        exits(nil);
    case 'x':
        _exits("17");
    case 's':
        _exits(nil);
    }
}
"""

probe = r"""
const std = @import("std");
const plan9 = @import("plan9");
const term = plan9.termination;
extern "c" fn fork() c_int;
fn a() void { _ = std.c.write(1,"A",1); }
fn b() void { _ = std.c.write(1,"B",1); }
fn d() void { _ = std.c.write(1,"D",1); }
fn e() void { _ = std.c.write(1,"E",1); }
fn c() void {
    _ = std.c.write(1,"C",1);
    term.p9atexitdont(b);
    add(d);
    add(e);
}
fn add(f: term.Handler) void {
    if (!term.p9atexit(f)) unreachable;
}
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    add(a);
    switch (args[1][0]) {
        'o' => {
            add(b); add(a); add(c);
            term.p9atexitdont(a);
            add(e); add(a);
            term.exits("");
        },
        'f' => {
            for (1..33) |_| add(a);
            if (term.p9atexit(b)) unreachable;
            term.p9atexitdont(a);
            add(b);
            term.exits("failure");
        },
        'p' => {
            const pid = fork();
            if (pid == 0) {
                add(b);
                term.exits(null);
            }
            if (pid < 0 or std.c.waitpid(pid,null,0) != pid) unreachable;
            term.exits(null);
        },
        'b' => {
            var writer = plan9.bio.Writer.init(init.io, .stdout());
            try writer.putc('X');
            add(b);
            term.exits(null);
        },
        'x' => term._exits("17"),
        's' => term._exits(null),
        else => unreachable,
    }
}
"""

plan9 = Path(os.environ.get("PLAN9", "../plan9port")).resolve()
with tempfile.TemporaryDirectory() as name:
    tmp = Path(name)
    (tmp / "check.c").write_text(reference)
    (tmp / "probe.zig").write_text(probe)
    env = dict(os.environ, PLAN9=str(plan9))
    sp.run([plan9 / "bin/9c", "check.c"], cwd=tmp, env=env, check=True)
    sp.run([plan9 / "bin/9l", "-o", "check", "check.o"], cwd=tmp, env=env, check=True)
    sp.run(["zig", "build-exe", "-lc", "--dep", "plan9", f"-Mroot={tmp}/probe.zig",
            "-Mplan9=src/plan9.zig", f"-femit-bin={tmp}/probe"], check=True)
    for mode, status, out in [
        ("order", 0, b"CADE"), ("full", 1, b"B"), ("pid", 0, b"BA"),
        ("bio", 0, b"BXA"), ("x", 1, b""), ("success", 0, b""),
    ]:
        for exe in ("check", "probe"):
            p = sp.run([tmp / exe, mode], cwd=tmp, stdout=sp.PIPE, timeout=5)
            assert (p.returncode, p.stdout) == (status, out), (mode, exe, p)
    print("lib9 exit handlers, cancellation, slot reuse, fork, bio ordering and status passed")
