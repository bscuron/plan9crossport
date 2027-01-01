"""Compare Venti log handle lifetime, ordering and circular chunks with libventi."""
import os
from pathlib import Path
import subprocess as sp
import tempfile

reference = r"""
#include <u.h>
#include <libc.h>
#include <venti.h>
static void names(void){
    int i,n;
    char **s = vtlognames(&n);
    for(i=0;i<n;i++)
        print("%s ",s[i]);
    print("\n");
    vtfree(s);
}
void main(int argc, char **argv){
    VtLog *a, *b;
    char text[9001];
    memset(text,'x',9000);
    text[9000]=0;
    if(vtlogopen("disabled",1)!=nil) exits("disabled");
    ventilogging=1;
    if(vtlogopen("missing",0)!=nil) exits("lookup");
    vtlog("52","first");
    vtlog("300","second");
    a=vtlogopen("test",8193);
    names();
    b=vtlogopen("52",0);
    names();
    vtlogdump(1,b);
    vtlogclose(b);
    vtlogprint(a,"%.7680s",text);
    vtlogprint(a,"x");
    vtlogprint(a,"%.8130s",text);
    vtlogdump(1,a);
    vtlogprint(a,"last");
    vtlogdump(1,a);
    vtlogremove("test");
    names();
    vtlogprint(a," %s ",a->name);
    vtlogdump(1,a);
    vtlogclose(a);
    b=vtlogopen("test",1);
    vtlogprint(b,"%.9000s",text);
    vtlogdump(1,b);
    vtlogprint(b,"wrapped");
    vtlogdump(1,b);
    vtlogclose(b);
    exits(nil);
}
"""

probe = r"""
const std = @import("std");
const vt = @import("plan9").venti;
fn names(logs: *vt.VtLogs, arena: std.mem.Allocator, out: *std.Io.Writer) !void {
    for (try vt.vtlognames(logs,arena)) |name| try out.print("{s} ",.{name});
    try out.writeByte('\n');
}
pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const text: [9000]u8 = @splat('x');
    var buf: [2048]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(init.io,&buf);
    const out = &writer.interface;
    var logs = vt.VtLogs{ .io = init.io, .allocator = init.gpa };
    defer logs.deinit();
    if (try vt.vtlogopen(&logs,"disabled",1) != null) return error.Disabled;
    logs.enabled = true;
    if (try vt.vtlogopen(&logs,"missing",0) != null) return error.Lookup;
    try vt.vtlog(&logs,"52","first",&.{});
    try vt.vtlog(&logs,"300","second",&.{});
    const a = (try vt.vtlogopen(&logs,"test",8193)).?;
    defer vt.vtlogclose(a);
    try names(&logs,arena,out);
    const b = (try vt.vtlogopen(&logs,"52",0)).?;
    defer vt.vtlogclose(b);
    try names(&logs,arena,out);
    try vt.vtlogdump(out,b);
    try vt.vtlogprint(a,"%.7680s",&.{.{.str=&text}});
    try vt.vtlogprint(a,"x",&.{});
    try vt.vtlogprint(a,"%.8130s",&.{.{.str=&text}});
    try vt.vtlogdump(out,a);
    try vt.vtlogprint(a,"last",&.{});
    try vt.vtlogdump(out,a);
    vt.vtlogremove(&logs,"test");
    try names(&logs,arena,out);
    try vt.vtlogprint(a," %s ",&.{.{.str=a.name}});
    try vt.vtlogdump(out,a);
    const c = (try vt.vtlogopen(&logs,"test",1)).?;
    defer vt.vtlogclose(c);
    try vt.vtlogprint(c,"%.9000s",&.{.{.str=&text}});
    try vt.vtlogdump(out,c);
    try vt.vtlogprint(c,"wrapped",&.{});
    try vt.vtlogdump(out,c);
    try out.flush();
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
    assert len(expected)>40000 and got == expected, (len(got), len(expected), got[:80], expected[:80])
    print("Venti log snapshots, handle lifetime and chunk boundaries match")
