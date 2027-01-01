"""Compare the libventi time conversion with a fixed clock and TZif transitions."""
import os
from pathlib import Path
import struct
import subprocess as sp
import tempfile

reference = r"""
#include <u.h>
#include <libc.h>
#include <venti.h>
vlong nsec(void){ return 951827696987654321LL; }
void main(int argc, char **argv){
    int i;
    fmtinstall('T',vttimefmt);
    print("%T %lT %d\n",42);
    for(i=1; i<argc; i++){
        long t = strtol(argv[i],nil,10);
        print("%+T %#+30.2lT %+llT %s\n",t,t,t,"end");
    }
    exits(nil);
}
"""

probe = r"""
const std = @import("std");
const p = @import("plan9");
fn fixed(f: *p.format.Fmt) !c_int {
    var t: std.Io.Threaded = .init_single_threaded;
    return p.venti.formatTime(f,t.io(),"zone",.{.nanoseconds=951827696987654321});
}
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var reg:p.format.Registry=.{};
    try reg.installHandler('T', fixed);
    var buf:[4096]u8=undefined;
    var out = std.Io.Writer.fixed(&buf);
    try reg.print(&out,"%T %lT %d\n",&.{.{.int=42}});
    for (args[1..]) |arg| {
        const t = p.format.Arg{.int=try std.fmt.parseInt(i64,arg,10)};
        try reg.print(&out,"%+T %#+30.2lT %+llT %s\n",&.{t,t,t,.{.str="end"}});
    }
    try std.Io.File.stdout().writeStreamingAll(init.io,out.buffered());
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
    names = b"EST\0EDT\0"
    zone = tmp / "zone"
    zone.write_bytes(b"TZif" + bytes(16)
                     + struct.pack(">6I", 0, 0, 0, 2, 2, len(names))
                     + struct.pack(">iiBB", 0, 951827696, 0, 1)
                     + struct.pack(">iBBiBB", -18000, 0, 0, -14400, 1, 4)
                     + names)
    env["timezone"] = str(zone)
    stamps = ["-1", "0", "1", "951827695", "951827696", "951827697", "2147483647"]
    expected = sp.check_output([tmp / "check", *stamps], cwd=tmp, env=env, timeout=5)
    got = sp.check_output([tmp / "probe", *stamps], cwd=tmp, env=env, timeout=5)
    assert got == expected, (got, expected)
    print("Venti clock, explicit seconds and millisecond forms match")
