"""Compare Venti file metadata, resizing and single-block reads without a server."""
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
    VtEntry e = {0}, got;
    VtCache *cache = vtcachealloc(nil,4*1024*1024);
    VtFile *f;
    int offsets[] = {-1,0,254,255,256,511,512,518,519,520};
    u32int blocks[] = {0,1,11,12,143,144,35831807,35831808};
    uchar buf[32], link[VtScoreSize];
    int counts[]={0,1,5,6,7,11,12,13,73,6};
    int i,j,n;
    fmtinstall('V',vtscorefmt);
    e.psize = e.dsize = 256;
    e.flags = VtEntryActive;
    e.gen = 91;
    for(i=0;i<3;i++){
        e.type = i == 0 ? VtDataType : VtDirType+i;
        e.size = i == 0 ? 42 : 519;
        memmove(e.score,vtzeroscore,VtScoreSize);
        if(!i) e.score[0]=1;
        f = vtfileopenroot(cache,&e);
        if(f==nil || vtfilelock(f,VtOREAD)<0 || vtfilegetentry(f,&got)<0)
            threadexitsall("open");
        print("%lud %ud %llud %ud\n",got.gen,got.type,vtfilegetsize(f),vtfilegetdirsize(f));
        for(j=0;j<nelem(blocks);j++){
            if(vtfileblockscore(f,blocks[j],link)<0) print("bad\n");
            else print("%V\n",link);
        }
        if(i){
            print("%ld\n",vtfileread(f,buf,0,-1));
            for(j=0;j<nelem(offsets);j++){
                memset(buf,1,sizeof buf);
                n = vtfileread(f,buf,sizeof buf,offsets[j]);
                print("%d %d %d\n",n,buf[0],buf[31]);
            }
        }
        vtfileunlock(f);
        vtfileclose(f);
    }
    f = vtfilecreateroot(cache,256,256,VtDirType);
    if(f==nil || vtfilelock(f,VtORDWR)<0) threadexitsall("create");
    for(j=0;j<nelem(counts);j++){
        if(vtfilesetdirsize(f,counts[j])<0 || vtfilegetentry(f,&got)<0)
            threadexitsall("resize");
        print("%llud %ud %ud\n",vtfilegetsize(f),vtfilegetdirsize(f),got.type);
    }
    print("%d\n",vtfilesetsize(f,((uvlong)1<<39)+1));
    vtfileunlock(f);
    vtfileclose(f);
    e.flags = VtEntryActive|VtEntryLocal|VtEntryNoArchive;
    f = vtfileopenroot(cache,&e);
    if(f==nil || vtfilelock(f,VtORDWR)<0) threadexitsall("reopen");
    if(vtfiletruncate(f)<0 || vtfilegetentry(f,&got)<0)
        threadexitsall("truncate");
    print("%lud %ud %ud %llud %V\n",got.gen,got.type,got.flags,got.size,got.score);
    vtfileunlock(f);
    vtfileclose(f);
    vtcachefree(cache);
    threadexitsall(nil);
}
"""

probe = r"""
const std = @import("std");
const vt = @import("plan9").venti;
pub fn main(init: std.process.Init) !void {
    var in=std.Io.Reader.fixed("");
    var sink=std.Io.Writer.fixed(&.{});
    var client=vt.Client{ .in=&in, .out=&sink };
    var output:[2048]u8=undefined;
    var out=std.Io.Writer.fixed(&output);
    for (0..3) |i| {
        var entry=vt.Entry{
            .psize=256, .dsize=256, .gen=91,
            .kind=if (i==0) vt.data_type else @intCast(vt.dir_type+i),
            .size=if (i==0) 42 else 519,
        };
        if (i==0) entry.link[0]=1;
        var f=try vt.vtfileopenroot(init.gpa,&client,entry,256);
        defer vt.vtfileclose(&f,init.gpa);
        const got=vt.vtfilegetentry(&f);
        try out.print("{d} {d} {d} {d}\n",.{got.gen,got.kind,vt.vtfilegetsize(&f),vt.vtfilegetdirsize(&f)});
        for ([_]u32{0,1,11,12,143,144,35831807,35831808}) |index| {
            const link=vt.vtfileblockscore(&f,index) catch {
                try out.writeAll("bad\n");
                continue;
            };
            try out.print("{x}\n",.{&link});
        }
        if (i!=0) {
            try out.print("{d}\n",.{try vt.vtfileread(&f,&.{},-1)});
            for ([_]i64{-1,0,254,255,256,511,512,518,519,520}) |offset| {
                var buf:[32]u8=@splat(1);
                const n:i64=if(vt.vtfileread(&f,&buf,offset)) |count| @intCast(count) else |_| -1;
                try out.print("{d} {d} {d}\n",.{n,buf[0],buf[31]});
            }
        }
    }
    var root=try vt.vtfilecreateroot(init.gpa,&client,256,256,vt.dir_type,256);
    defer vt.vtfileclose(&root,init.gpa);
    for ([_]u32{0,1,5,6,7,11,12,13,73,6}) |count| {
        try vt.vtfilesetdirsize(&root,init.gpa,count);
        try out.print("{d} {d} {d}\n",.{vt.vtfilegetsize(&root),vt.vtfilegetdirsize(&root),root.entry.kind});
    }
    const status:i32=if (vt.vtfilesetsize(&root,init.gpa,(1<<39)+1)) |_| 0 else |_| -1;
    try out.print("{d}\n",.{status});
    var local=try vt.vtfileopenroot(init.gpa,&client,.{
        .psize=256,.dsize=256,.gen=91,.kind=vt.dir_type+2,.size=519,
        .flags=vt.Entry.active|vt.Entry.local|vt.Entry.noarchive,
    },256);
    defer vt.vtfileclose(&local,init.gpa);
    vt.vtfiletruncate(&local);
    const truncated=vt.vtfilegetentry(&local);
    try out.print("{d} {d} {d} {d} {x}\n",.{truncated.gen,truncated.kind,truncated.flags,truncated.size,&truncated.link});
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
    expected = sp.check_output([tmp / "check"], cwd=tmp, timeout=5)
    got = sp.check_output([tmp / "probe"], cwd=tmp, timeout=5)
    assert got == expected, (got, expected)
    print("Venti file metadata, resizing, truncation, block scores and partial reads match")
