"""Compare Venti diagnostics and version negotiation on private pipes."""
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
    VtConn *z = vtconn(0,1);
    int ok;
    fmtinstall('V',vtscorefmt);
    vtdebug(z,"off");
    z->debug = 1;
    vtdebug(z,"score %V %s\n",nil,"test");
    ok = vtversion(z);
    vtdebug(z," [%d]\n",ok);
    z->debug = 0;
    vtdebug(z,"off");
    threadexitsall(nil);
}
"""

probe = r"""
const std = @import("std");
const p = @import("plan9");
const vt = p.venti;
pub fn main(init: std.process.Init) !void {
    var rb:[19]u8=undefined;
    var wb:[128]u8=undefined;
    var in=std.Io.File.stdin().readerStreaming(init.io,&rb);
    var out=std.Io.File.stdout().writerStreaming(init.io,&wb);
    var z=vt.vtconn(&in.interface,&out.interface);
    var reg:p.format.Registry=.{};
    try reg.installHandler('V',vt.vtscorefmt);
    z.debug_registry=&reg;
    vt.vtdebug(&z,"off",&.{});
    z.debug=true;
    vt.vtdebug(&z,"score %V %s\n",&.{.{.score=null},.{.str="test"}});
    const ok:i32=if(vt.vtversion(&z)) |_| 0 else |_| -1;
    vt.vtdebug(&z," [%d]\n",&.{.{.int=ok}});
    z.debug=false;
    vt.vtdebug(&z,"off",&.{});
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
    for message in [b"venti-02-peer\n", b"venti-04-" + b"a" * 900 + b"\n",
                    b"venti-03\n", b"bad header\n", b"venti-02-x\r\n", b"venti-04-"]:
        results = []
        for exe in ("check", "probe"):
            r = sp.run([tmp / exe], cwd=tmp, input=message, capture_output=True, timeout=5, check=True)
            results.append((r.stdout, r.stderr))
        assert results[0] == results[1], (message, results)
    print("Venti debug enablement, custom conversions and version diagnostics match")
