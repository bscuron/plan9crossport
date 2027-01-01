"""Compare counted Venti strings and leftover packet bytes with libventi."""
import os
from pathlib import Path
import subprocess as sp
import tempfile

reference = r"""
#include <u.h>
#include <libc.h>
#include <venti.h>
void main(int argc, char **argv){
    char text[1026], *s;
    char *inputs[] = {nil, "", "abc\0tail", text+1, text};
    uchar raw[] = {0,3,'x',0,'y','!'};
    uchar buf[1026];
    Packet *p;
    int i,n,rc;
    memset(text,'a',1025);
    text[1025] = 0;
    for(i=0;i<nelem(inputs);i++){
        p=packetalloc();
        rc=vtputstring(p,inputs[i]);
        n=packetsize(p);
        print("%d %d\n",rc,n);
        packetcopy(p,buf,0,n);
        write(1,buf,n);
        packetfree(p);
    }
    for(i=0;i<=sizeof raw+1;i++){
        p=packetalloc();
        if(i>sizeof raw)
            raw[0]=4;
        n=i>sizeof raw ? sizeof raw : i;
        if(n>0) packetappend(p,raw,1);
        if(n>1) packetappend(p,raw+1,n-1);
        rc=vtgetstring(p,&s);
        print("%d %d\n",rc,packetsize(p));
        if(rc==0){
            write(1,s,4);
            vtfree(s);
        }
        packetfree(p);
    }
    exits(nil);
}
"""

probe = r"""
const std = @import("std");
const vt = @import("plan9").venti;
pub fn main(init: std.process.Init) !void {
    const a=init.gpa;
    var buf:[4096]u8=undefined;
    var out=std.Io.Writer.fixed(&buf);
    const text:[1025]u8=@splat('a');
    for ([_]?[]const u8{null,"","abc\x00tail",text[1..],&text}) |input| {
        var p=vt.Packet.init(a);
        defer p.deinit();
        const rc:i32=if (vt.vtputstring(&p,input)) |_| 0 else |_| -1;
        try out.print("{d} {d}\n",.{rc,p.len});
        try p.writeTo(&out);
    }
    var raw="\x00\x03x\x00y!".*;
    for (0..raw.len+2) |i| {
        var p=vt.Packet.init(a);
        defer p.deinit();
        if (i>raw.len) raw[0]=4;
        const n=@min(i,raw.len);
        if (n>0) try p.append(raw[0..1]);
        if (n>1) try p.append(raw[1..n]);
        const s=vt.vtgetstring(&p,a) catch {
            try out.print("-1 {d}\n",.{p.len});
            continue;
        };
        defer a.free(s);
        try out.print("0 {d}\n",.{p.len});
        try out.writeAll(s[0..s.len+1]);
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
    expected = sp.check_output([tmp / "check"], cwd=tmp, timeout=5)
    got = sp.check_output([tmp / "probe"], cwd=tmp, timeout=5)
    assert got == expected, (got[:40], expected[:40], got[-60:], expected[-60:])
    print("Venti counted strings and partial consumption match")
