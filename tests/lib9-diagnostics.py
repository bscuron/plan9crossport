"""Compare lib9's bounded diagnostics in isolated children and private logs."""
import os
from pathlib import Path
import re
import subprocess as sp
import tempfile

reference = r"""
#include <u.h>
#include <libc.h>
#include <errno.h>
static void flushed(void){ write(1, "exit", 4); }
void main(int argc, char **argv){
    atexit(flushed);
    werrstr("bad input");
    argv0 = argv[1][0] ? argv[1] : nil;
    if(strcmp(argv[1], "log") != 0)
        sysfatal("read: %r %s", argv[2]);
    syslog(0, "one", nil);
    werrstr("bad input");
    syslog(0, "one", "read: %r");
    syslog(0, "two", "%s", argv[2]);
    errno = EINTR;
    syslog(0, "one", "last %d %r", 7);
    exits(nil);
}
"""
probe = r"""
const std = @import("std");
const plan9 = @import("plan9");
fn flushed() void { _ = std.c.write(1,"exit",4); }
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (!plan9.termination.p9atexit(flushed)) unreachable;
    var reg: plan9.format.Registry = .{};
    try reg.werrstr("bad input", &.{});
    if (!std.mem.eql(u8, args[1], "log"))
        plan9.diagnostics.sysfatal(init.io, &reg, if (args[1].len == 0) null else args[1],
            "read: %r %s", &.{.{ .str = args[2] }});
    var logs: plan9.diagnostics.Syslog = .{.root = ".", .host = "fixture"};
    logs.syslog(init.io, &reg, false, "one", null, &.{});
    try reg.werrstr("bad input", &.{});
    logs.syslog(init.io, &reg, false, "one", "read: %r", &.{});
    logs.syslog(init.io, &reg, false, "two", "%s", &.{.{.str=args[2]}});
    reg.systemError(null);
    std.c._errno().* = @backingInt(std.c.E.INTR);
    logs.syslog(init.io, &reg, false, "one", "last %d %r", &.{.{.int=7}});
    logs.deinit(init.io);
    plan9.termination.exits(null);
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
    (tmp / "log").mkdir()
    logs = [tmp / "log" / entry for entry in ("one", "two")]
    env.update(PLAN9=name, sysname="fixture")
    for mode, text in [("", "file"), ("dir/tool", "龍" * 400), ("log", "龍" * 400)]:
        results = []
        for exe in ("check", "probe"):
            for path in logs:
                path.write_bytes(b"old\n")
            p = sp.run([tmp / exe, mode, text], cwd=tmp, env=env, capture_output=True,
                       timeout=5, start_new_session=True)
            assert p.returncode == (mode != "log") and p.stdout == b"exit", p
            contents = [re.sub(rb"fixture [A-Z][a-z]{2} [ 0-9][0-9] \d\d:\d\d:\d\d ",
                               b"fixture ", path.read_bytes()) for path in logs]
            if mode == "log":
                assert contents[0] == b"old\nfixture read: bad input\nfixture last 7 interrupted\n", contents[0]
            results.append((p.stderr, contents))
        assert results[0] == results[1], mode
    print("lib9 fatal status, handlers, prefixes, logging and UTF-8 bounds passed")
