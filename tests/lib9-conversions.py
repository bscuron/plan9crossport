"""Compare nested libdraw, libauth and libventi conversions with plan9port."""
import os
from pathlib import Path
import subprocess as sp
import tempfile

reference = r"""
#include <u.h>
#include <libc.h>
#include <draw.h>
#include <auth.h>
#include <venti.h>
static int swap(Fmt *f){
    Point p = va_arg(f->args, Point);
    return fmtprint(f, "(%d,%d)", p.y, p.x);
}
void main(int argc, char **argv){
    Rectangle r = Rect(-7,11,42,-9);
    Attr *a = _parseattr("user='a b' query? role:=admin wildcard=a*");
    uchar score[20];
    int i;
    for(i=0;i<20;i++) score[i]=i*13;
    quotefmtinstall();
    fmtinstall('P',Pfmt);
    fmtinstall('R',Rfmt);
    fmtinstall('A',_attrfmt);
    fmtinstall('V',vtscorefmt);
    print("%30.1P/%#.2R/%R\n",r.min,r,r);
    print("<%A> <%16.8A> <%A>\n",a,a,nil);
    print("%3.2V %8V\n",score,nil);
    fmtdoquote=needsrcquote;
    fmtinstall('P',swap);
    print("%A %R\n",a,r);
    fmtinstall('H',encodefmt);
    fmtinstall('F',vtfcallfmt);
    VtFcall t = {0};
    t.tag = 239;
    t.error = "fixture";
    t.version = "04";
    t.uid = "someone";
    t.sid = "test";
    t.strength = 42;
    t.crypto = score;
    t.ncrypto = 3;
    t.codec = score+3;
    t.ncodec = 2;
    t.auth = score;
    t.nauth = 5;
    t.rcrypto = 11;
    t.rcodec = 99;
    memmove(t.score,score,20);
    t.blocktype = 16;
    t.count = 0x80000001U;
    t.data = packetalloc();
    packetappend(t.data,score,4);
    packetappend(t.data,score,3);
    print("%F\n",nil);
    for(i=0;i<256;i++){
        t.msgtype=i;
        print("%30.2F\n",&t);
    }
    for(i=0;i<21;i++){
        int n,j;
        Packet *wire, *part;
        VtFcall decoded;
        uchar bytes[128];
        t.msgtype = i<18 ? i : VtTread;
        if(i>=18){
            t.count = i==18 ? 65535 : 65536;
            t.blocktype = i==20 ? 200 : 1;
        }
        if(i==VtTwrite)
            packetappend(t.data,score,9);
        wire = vtfcallpack(&t);
        if(wire==nil){
            print("unsupported %d\n",i);
            continue;
        }
        n = packetsize(wire);
        packetcopy(wire,bytes,0,n);
        print("%d %.*H remaining %d\n",i,n,bytes,packetsize(t.data));
        packetappend(wire,score,1);
        for(j=0;j<=n+1;j++){
            part = packetdup(wire,0,j);
            if(vtfcallunpack(&decoded,part)<0)
                print("bad %d\n",packetsize(part));
            else{
                print("%F\n",&decoded);
                vtfcallclear(&decoded);
            }
            packetfree(part);
        }
        packetfree(wire);
    }
    packetfree(t.data);
    exits(nil);
}
"""

probe = r"""
const std = @import("std");
const p = @import("plan9");
fn swap(f: *p.format.Fmt) !c_int {
    const pt = (try f.nextArg()).point;
    try f.fmtprint("(%d,%d)", &.{ .{ .int = pt.y }, .{ .int = pt.x } });
    return 0;
}
pub fn main(init: std.process.Init) !void {
    const r = p.draw.Rect(-7,11,42,-9);
    const attrs = try p.auth.parseattr(init.arena.allocator(), "user='a b' query? role:=admin wildcard=a*");
    var score: p.venti.Score = undefined;
    for (&score, 0..) |*b,i| b.* = @intCast(i*13);
    var reg: p.format.Registry = .{};
    try reg.installHandler('P',p.draw.Pfmt);
    try reg.installHandler('R',p.draw.Rfmt);
    try reg.installHandler('A',p.auth.attrConversion);
    try reg.installHandler('V',p.venti.vtscorefmt);
    var buf: [32768]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try reg.print(&out,"%30.1P/%#.2R/%R\n",&.{.{.point=r.min},.{.rectangle=r},.{.rectangle=r}});
    try reg.print(&out,"<%A> <%16.8A> <%A>\n",&.{.{.attrs=attrs},.{.attrs=attrs},.{.attrs=&.{}}});
    try reg.print(&out,"%3.2V %8V\n",&.{.{.score=&score},.{.score=null}});
    reg.doquote=p.quote.needsrcquote;
    try reg.installHandler('P',swap);
    try reg.print(&out,"%A %R\n",&.{.{.attrs=attrs},.{.rectangle=r}});
    try reg.fmtinstall('H',p.format.encodefmt);
    try reg.installHandler('F',p.venti.vtfcallfmt);
    var data = p.venti.Packet.init(init.gpa);
    defer data.deinit();
    try data.append(score[0..4]);
    try data.append(score[0..3]);
    var t = p.venti.VtFcall{
        .msgtype = .Rerror, .tag = 239, .@"error" = "fixture",
        .version = "04", .uid = "someone", .sid = "test", .strength = 42,
        .crypto = score[0..3], .codec = score[3..5], .auth = score[0..5],
        .rcrypto = 11, .rcodec = 99, .score = score, .blocktype = 16,
        .count = 0x80000001, .data = &data,
    };
    try reg.print(&out,"%F\n",&.{.{.vtfcall=null}});
    for (0..256) |code| {
        t.msgtype = @enumFromInt(code);
        try reg.print(&out,"%30.2F\n",&.{.{.vtfcall=&t}});
    }
    for (0..21) |i| {
        t.msgtype = if (i<18) @enumFromInt(i) else .Tread;
        if (i>=18) {
            t.count = if (i==18) 65535 else 65536;
            t.blocktype = if (i==20) 200 else 1;
        }
        if (t.msgtype == .Twrite) try data.append(score[0..9]);
        var wire = p.venti.vtfcallpack(init.gpa,&t) catch |err| switch(err) {
            error.UnknownPacketType => {
                try out.print("unsupported {d}\n",.{i});
                continue;
            },
            else => return err,
        };
        defer wire.deinit();
        const n=wire.len;
        var bytes:[128]u8=undefined;
        try wire.copy(0,bytes[0..n]);
        try out.print("{d} {X} remaining {d}\n",.{i,bytes[0..n],data.len});
        try wire.append(score[0..1]);
        for (0..n+2) |j| {
            var part = try wire.dup(0,j);
            defer part.deinit();
            var decoded = p.venti.vtfcallunpack(&part) catch {
                try out.print("bad {d}\n",.{part.len});
                continue;
            };
            defer p.venti.vtfcallclear(&decoded);
            try reg.print(&out,"%F\n",&.{.{.vtfcall=&decoded}});
        }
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
    if got != expected:
        import difflib
        raise AssertionError("".join(difflib.unified_diff(
            expected.decode().splitlines(True), got.decode().splitlines(True))))
    print("Nested libdraw, libauth and libventi conversions and Venti packet round trips match")
