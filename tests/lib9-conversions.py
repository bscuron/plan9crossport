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
    var buf: [4096]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try reg.print(&out,"%30.1P/%#.2R/%R\n",&.{.{.point=r.min},.{.rectangle=r},.{.rectangle=r}});
    try reg.print(&out,"<%A> <%16.8A> <%A>\n",&.{.{.attrs=attrs},.{.attrs=attrs},.{.attrs=&.{}}});
    try reg.print(&out,"%3.2V %8V\n",&.{.{.score=&score},.{.score=null}});
    reg.doquote=p.quote.needsrcquote;
    try reg.installHandler('P',swap);
    try reg.print(&out,"%A %R\n",&.{.{.attrs=attrs},.{.rectangle=r}});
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
    assert got == expected, (got, expected)
    print("Nested libdraw, libauth and libventi conversions match")
