"""Check Acme numeric addresses against addr.c with an in-memory rune buffer."""
import os
from pathlib import Path
import subprocess as sp
import tempfile

reference = r"""
#include "@ADDRESS@"
Rune buf[64];
Rune textreadc(Text *t, uint n){ return buf[n]; }
int readaddr(void *a, uint n){ return ((char*)a)[n]; }
Range range(int a, int b){ Range r = {a,b}; return r; }
void warning(Mntdir *d, char *s, ...){}
void *erealloc(void *p, uint n){ return realloc(p,n); }
int acmeisalnum(Rune c){ abort(); return 0; }
int rxnull(void){ return 1; }
int rxcompile(Rune *p){ abort(); return 0; }
int rxexecute(Text *t, Rune *p, uint a, uint b, Rangeset *s){ abort(); return 0; }
int rxbexecute(Text *t, uint a, Rangeset *s){ abort(); return 0; }
void threadmain(int argc, char **argv){
    File f = {0};
    Text t = {0};
    Range r;
    int ok, i, n, dot;
    uint consumed;
    t.file = &f;
    for(i=0;argv[1][i];) i += chartorune(buf+f.b.nc++,argv[1]+i);
    for(dot=0;dot<=f.b.nc;dot++){
        for(i=2;i<argc;i++){
            n = strlen(argv[i]);
            ok = 1;
            r = address(0,&t,range(-1,-1),range(dot,dot),argv[i],0,n,readaddr,&ok,&consumed,0);
            if(consumed<n || !ok || r.q0>r.q1) print("bad\n");
            else print("%d %d\n",r.q0,r.q1);
        }
    }
    threadexitsall(nil);
}
"""

probe = r"""
const std = @import("std");
const sam = @import("sam");
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const text = args[1];
    var buf:[4096]u8=undefined;
    var writer=std.Io.File.stdout().writerStreaming(init.io,&buf);
    const out=&writer.interface;
    for(0..text.len+1) |dot| {
        if(dot<text.len and text[dot]&0xc0==0x80) continue;
        for(args[2..]) |arg| {
            const r=sam.resolveAddrWrite(init.gpa,text,.{.start=dot,.end=dot},arg,null) catch {
                try out.writeAll("bad\n");
                continue;
            };
            const look=try sam.resolveLookAddress(init.gpa,text,.{.start=dot,.end=dot},arg);
            if (look.start!=r.start or look.end!=r.end) return error.LookAddress;
            try out.print("{d} {d}\n",.{try std.unicode.utf8CountCodepoints(text[0..r.start]),try std.unicode.utf8CountCodepoints(text[0..r.end])});
        }
    }
    try out.flush();
}
"""

plan9 = Path(os.environ.get("PLAN9", "../plan9port")).resolve()
with tempfile.TemporaryDirectory() as name:
    tmp = Path(name)
    addr = plan9 / "src/cmd/acme/addr.c"
    (tmp / "check.c").write_text(reference.replace("@ADDRESS@", str(addr)))
    (tmp / "probe.zig").write_text(probe)
    env = dict(os.environ, PLAN9=str(plan9))
    sp.run([plan9 / "bin/9c", "check.c"], cwd=tmp, env=env, check=True)
    sp.run([plan9 / "bin/9l", "-o", "check", "check.o", "-lpthread"], cwd=tmp, env=env, check=True)
    sp.run(["zig", "build-exe", "-lc", "--dep", "sam", f"-Mroot={tmp}/probe.zig",
            "-Msam=src/sam.zig", f"-femit-bin={tmp}/probe"], check=True)
    cases = ["0","1","2","3","4","5","6","+","-","+0","-0","+2","-2","-3","-4",
             "#0","#1","#2","-#0","-#1","-#3","+#2","$-","$-0","$-2","$+","$-#1",
             "1;+#1","1,+","1;2;+",",+",";-",".+0",".-0","++","--","+-#1","-+#2",
             "1#2","#1#1","#1+0","#1-0","#1+","0-#1","1-2","1-1","1,3,4","#"]
    checks = 0
    for text in ["","ab","λ\n","abc\nδε\nxyz","\n\nλ\n", "a\nb\nc\nd\n"]:
        expected, got = [sp.check_output([tmp / program, text, *cases], timeout=5).splitlines()
                         for program in ("check", "probe")]
        assert len(expected) == len(got) == len(cases)*(len(text)+1)
        checks += len(got)
        for i,(want, actual) in enumerate(zip(expected,got)):
            dot, j = divmod(i,len(cases))
            assert want == actual, (text,dot,cases[j],want,actual)
    print(f"{checks} Acme line and rune addresses match addr.c")
