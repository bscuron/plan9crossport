"""Compare process-exit flushing with installed libbio in private child processes."""
import os
from pathlib import Path
import subprocess as sp
import tempfile

reference = r"""
#include <u.h>
#include <libc.h>
#include <bio.h>
static Biobuf writers[22];
static uchar area[12];

void main(void) {
    int i;
    for(i=0; i<21; i++)
        Binit(&writers[i], 1, OWRITE);
    /* The registration order is independent of the first write. */
    for(i=20; i>=0; i--)
        Bputc(&writers[i], 'A'+i);
    Bterm(&writers[1]);
    Bflush(&writers[2]);
    Bprint(&writers[2], "%s", "c");
    Bwrite(&writers[0], "a", 1);
    Binits(&writers[21], 1, OWRITE, area, sizeof area);
    Bwrite(&writers[21], "1234567", 7);
    Bprint(&writers[21], "%s:%04d", "λ", 42);
    Bterm(&writers[19]);
    Biobuf *f = Bopen("owned", OWRITE);
    Bwrite(f, "owned bytes", 11);
    exits(nil);
}
"""

probe = r"""
const std = @import("std");
const bio = @import("bio");

fn produce(io: std.Io) !void {
    var writers: [21]bio.Writer = undefined;
    for (&writers) |*w| w.* = bio.Writer.init(io, .stdout());
    var i: usize = writers.len;
    while (i != 0) {
        i -= 1;
        try writers[i].putc(@intCast('A' + i));
    }
    try writers[1].term();
    try writers[2].flush();
    _ = try writers[2].print("%s", &.{.{.str = "c"}});
    var moved = writers[0];
    writers[0] = undefined;
    try moved.write("a");
    var area: [12]u8 = undefined;
    var external = try bio.Writer.inits(io, .stdout(), &area);
    try external.write("1234567");
    _ = try external.print("%s:%04d", &.{.{.str = "λ"}, .{.int = 42}});
    try writers[19].term();
    var owned = try bio.Writer.open(io, .cwd(), "owned");
    try owned.write("owned bytes");
}

pub fn main(init: std.process.Init) !void {
    try produce(init.io);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2) bio.flushAtExit();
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
    expected = sp.check_output([tmp / "check"], cwd=tmp)
    assert expected == "BC1234567TAaλ:0042cDEFGHIJKLMNOPQRS".encode(), expected
    assert (tmp / "owned").read_bytes() == b"owned bytes"
    sp.run(["zig", "build-exe", "-lc", "--dep", "bio", f"-Mroot={tmp}/probe.zig",
            "-Mbio=src/bio.zig", f"-femit-bin={tmp}/probe"], check=True)
    for args in ([], ["explicit"]):
        (tmp / "owned").unlink()
        got = sp.check_output([tmp / "probe", *args], cwd=tmp)
        assert got == expected, (args, got, expected)
        assert (tmp / "owned").read_bytes() == b"owned bytes"
    print("libbio exit, explicit flush, term, moves and slot reuse passed")
