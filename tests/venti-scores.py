"""Compare the Plan 9 Venti score reader, local addresses and directory entries."""
import os
from pathlib import Path
import subprocess as sp
import tempfile

reference = r"""
#include <u.h>
#include <libc.h>
#include <thread.h>
#include <venti.h>
void threadmain(int argc, char **argv){
    int i;
    uchar score[VtScoreSize], block[3*VtEntrySize];
    u32int addr[] = {0,1,0x81234567,0xffffffff};
    VtEntry e = {0}, decoded;
    char *name;
    fmtinstall('V',vtscorefmt);
    for(i=1;i<argc;i++){
        if(vtparsescore(argv[i],&name,score)<0)
            print("invalid\n");
        else
            print("%s:%V %ud\n",name,score,vtglobaltolocal(score));
    }
    for(i=0;i<nelem(addr);i++){
        vtlocaltoglobal(addr[i],score);
        print("%V %ud\n",score,vtglobaltolocal(score));
    }
    memset(block,0xaa,sizeof block);
    e.gen = 12345;
    e.psize = 8192;
    e.dsize = 65536;
    e.type = VtDirType+5;
    e.flags = VtEntryActive|VtEntryLocal;
    e.size = 0x123456789abcULL;
    vtlocaltoglobal(0x81234567,e.score);
    vtentrypack(&e,block,1);
    if(vtentryunpack(&decoded,block,1)<0) threadexitsall("entry");
    print("%lud %lud %ud %ud %llud %V\n",decoded.psize,decoded.dsize,
          decoded.type,decoded.flags,decoded.size,decoded.score);
    write(1,block,sizeof block);
    threadexitsall(nil);
}
"""

probe = r"""
const std = @import("std");
const vt = @import("plan9").venti;
pub fn main(init: std.process.Init) !void {
    var buf: [8192]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    for (args[1..]) |text| {
        const parsed = vt.vtparsescore(text) catch {
            try out.writeAll("invalid\n");
            continue;
        };
        try out.print("{s}:{x} {d}\n",.{parsed.prefix orelse "<nil>", &parsed.link, vt.vtglobaltolocal(parsed.link)});
    }
    for ([_]u32{0,1,0x81234567,0xffffffff}) |addr| {
        const link = vt.vtlocaltoglobal(addr);
        try out.print("{x} {d}\n",.{&link,vt.vtglobaltolocal(link)});
    }
    var block: [3*vt.Entry.encoded_size]u8 = @splat(0xaa);
    try vt.vtentrypack(.{
        .gen = 12345, .psize = 8192, .dsize = 65536, .kind = vt.dir_type+5,
        .flags = vt.Entry.active|vt.Entry.local, .size = 0x123456789abc,
        .link = vt.vtlocaltoglobal(0x81234567),
    },&block,1);
    const d = try vt.vtentryunpack(&block,1);
    try out.print("{d} {d} {d} {d} {d} {x}\n",.{d.psize,d.dsize,d.kind,d.flags,d.size,&d.link});
    try out.writeAll(&block);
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
    sp.run([plan9 / "bin/9l", "-o", "check", "check.o", "-lpthread"], cwd=tmp, env=env, check=True)
    sp.run(["zig", "build-exe", "-lc", "--dep", "plan9", f"-Mroot={tmp}/probe.zig",
            "-Mplan9=src/plan9.zig", f"-femit-bin={tmp}/probe"], check=True)
    inputs = ["0" * 40, ":" + "F" * 40, "vac:" + "Ab" * 20, "file:" + "zG" * 20,
              "a:b:" + "0" * 40, "0" * 39, "f" * 41, "g" * 40, "0" * 32 + "81234567"]
    inputs += ["tag:" + ch + "f" * 38 + ch for ch in map(chr, range(32, 127))]
    expected = sp.check_output([tmp / "check", *inputs], cwd=tmp, timeout=5)
    got = sp.check_output([tmp / "probe", *inputs], cwd=tmp, timeout=5)
    assert got == expected, (got[:512], expected[:512])
    print("Venti score syntax, local addresses and indexed entry bytes match")
