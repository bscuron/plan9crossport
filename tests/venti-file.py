"""Compare Venti file metadata, resizing and single-block reads without a server."""
import hashlib
import os
from pathlib import Path
import subprocess as sp
import tempfile
import threading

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
        print("%llud %ud %ud %ud\n",vtfilegetsize(f),vtfilegetdirsize(f),got.type,got.flags);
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
    {
        int sizes[] = {0,1,255,256,257,511,512,3071,3072,3073,3328,3412};
        uchar data[3413], readback[3413];
        int step, pos, keep, end;
        for(j=0;j<sizeof data;j++) data[j]=j%251+1;
        for(i=0;i<nelem(sizes);i++){
            f = vtfilecreateroot(cache,256,256,VtDataType);
            if(f==nil || vtfilelock(f,VtORDWR)<0 ||
               vtfilewrite(f,data,sizeof data,0)!=sizeof data)
                threadexitsall("write");
            keep = sizes[i];
            for(step=0;step<2;step++){
                if(vtfilesetsize(f,step ? sizeof data : keep)<0 || vtfilegetentry(f,&got)<0)
                    threadexitsall("setsize");
                /* Local scores identify transient C cache slots. Compare
                   block presence and entry flags instead of raw scores. */
                print("%llud %ud %ud %ud %ud %ud ",got.size,got.type,got.psize,
                    got.dsize,got.gen,got.flags);
                for(j=0;j*256<got.size;j++){
                    if(vtfileblockscore(f,j,link)<0) threadexitsall("blockscore");
                    print("%d",memcmp(link,vtzeroscore,VtScoreSize)!=0);
                }
                print("\n");
                for(pos=0;pos<got.size;pos+=n){
                    n=vtfileread(f,readback+pos,sizeof readback-pos,pos);
                    if(n<=0) threadexitsall("read");
                }
                if(vtfileread(f,buf,1,pos)!=0) threadexitsall("EOF");
                /* shrinksize in C clears a direct data tail but leaves the
                   partially retained indirect leaf intact on regrowth. */
                end = step && keep>256 ? (keep+255)/256*256 : keep;
                for(j=0;j<pos;j++)
                    if(readback[j] != (j<end ? data[j] : 0))
                        threadexitsall("retained data");
            }
            vtfileunlock(f);
            vtfileclose(f);
        }
    }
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
    var output:[8192]u8=undefined;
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
        try out.print("{d} {d} {d} {d}\n",.{vt.vtfilegetsize(&root),vt.vtfilegetdirsize(&root),root.entry.kind,root.entry.flags});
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
    var rb:[512]u8=undefined;
    var wb:[512]u8=undefined;
    var reader=std.Io.File.stdin().readerStreaming(init.io,&rb);
    var writer=std.Io.File.stdout().writerStreaming(init.io,&wb);
    var rpc=vt.Client{.in=&reader.interface,.out=&writer.interface};
    var data:[3413]u8=undefined;
    for(&data,0..) |*b,i| b.*=@intCast(i%251+1);
    var input=std.Io.Reader.fixed(&data);
    const saved=try vt.writeFile(init.gpa,&rpc,&input,vt.data_type,256,256);
    for ([_]usize{0,1,255,256,257,511,512,3071,3072,3073,3328,3412}) |keep| {
        var f=try vt.vtfileopenroot(init.gpa,&rpc,saved,256);
        defer vt.vtfileclose(&f,init.gpa);
        for ([_]usize{keep,data.len}) |size| {
            try vt.vtfilesetsize(&f,init.gpa,size);
            const got=vt.vtfilegetentry(&f);
            try out.print("{d} {d} {d} {d} {d} {d} ",.{got.size,got.kind,got.psize,got.dsize,got.gen,got.flags});
            for (0..(size+255)/256) |index| {
                const link=try vt.vtfileblockscore(&f,@intCast(index));
                try out.writeByte(if(std.mem.eql(u8,&link,&vt.empty)) '0' else '1');
            }
            try out.writeByte('\n');
            var readback:[3413]u8=undefined;
            if (try f.readAt(0,&readback)!=size or try vt.vtfileread(&f,&readback,@intCast(size))!=0)
                return error.InvalidLength;
            if (!std.mem.eql(u8,readback[0..keep],data[0..keep])) return error.RetainedData;
            // Deliberately zero the whole regrown range, including the
            // indirect leaf tail C would expose after a partial truncation.
            if (!std.mem.allEqual(u8,readback[keep..size],0)) return error.StaleData;
        }
    }
    try rpc.sync();
    try std.Io.File.stdout().writeStreamingAll(init.io,out.buffered());
}
"""

def run_probe(tmp):
    """Serve Venti-04 requests over private pipes until the final sync."""
    with sp.Popen([tmp / "probe"], cwd=tmp, stdin=sp.PIPE, stdout=sp.PIPE) as proc:
        timer = threading.Timer(10, proc.kill)
        timer.start()
        try:
            return serve_blocks(proc)
        finally:
            timer.cancel()


def serve_blocks(proc):
    blocks = {}
    while True:
        count = int.from_bytes(proc.stdout.read(4), "big")
        assert 2 <= count <= 512, count
        request = proc.stdout.read(count)
        op, tag = request[:2]
        if op == 14:
            payload = hashlib.sha1(request[6:]).digest()
            blocks[request[2], payload] = request[6:]
        elif op == 12:
            payload = blocks[request[22], request[2:22]]
        else:
            assert op == 16, op
            payload = b""
        reply = bytes((op + 1, tag)) + payload
        proc.stdin.write(len(reply).to_bytes(4, "big") + reply)
        proc.stdin.flush()
        if op == 16:
            output, _ = proc.communicate(timeout=5)
            assert proc.returncode == 0
            return output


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
    got = run_probe(tmp)
    assert got == expected, (got, expected)
    print("Venti metadata, retained bytes, block presence and partial reads match. Regrown tails are zero-filled.")
