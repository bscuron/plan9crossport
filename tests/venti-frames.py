"""Compare Venti negotiation, server hello and packet framing over private pipes."""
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
    Packet *p;
    if(argc>1){
        if(argc>2)
            z->uid = vtstrdup(argv[2]);
        if(vtconnect(z)<0 || vtping(z)<0 || vtsync(z)<0)
            threadexitsall("client");
        fprint(2, "%s", z->sid);
        vtgoodbye(z);
        threadexitsall(nil);
    }
    if(vtversion(z)<0 || vtsrvhello(z)<0)
        threadexitsall("handshake");
    if((p=vtrecv(z))==nil || vtsend(z,p)<0)
        threadexitsall("frame");
    threadexitsall(nil);
}
"""

probe = r"""
const std = @import("std");
const vt = @import("plan9").venti;
pub fn main(init: std.process.Init) !void {
    var rb: [13]u8 = undefined;
    var wb: [31]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(init.io,&rb);
    var out = std.Io.File.stdout().writerStreaming(init.io,&wb);
    var conn = vt.vtconn(&in.interface,&out.interface);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len>1) {
        if (args.len>2) try conn.setUid(args[2]);
        try vt.vtconnect(&conn,init.gpa);
        try vt.vtping(&conn,init.gpa);
        try vt.vtsync(&conn,init.gpa);
        try std.Io.File.stderr().writeStreamingAll(init.io,conn.sid[0..conn.sid_len]);
        vt.vtgoodbye(&conn,init.gpa);
        return;
    }
    try vt.vtversion(&conn);
    try vt.vtsrvhello(&conn,init.gpa);
    var data = try vt.vtrecv(&conn,init.gpa,1024*1024);
    defer data.deinit();
    try vt.vtsend(&conn,&data);
}
"""


def frame(version, data):
    return len(data).to_bytes(int(version), "big") + data


def fixture(version, line, payload, tag=0, extra=b""):
    hello = b"\x04" + bytes([tag]) + b"\x00\x02" + version + b"\x00\x04test\x07\x02\x00\x01\x01\xff" + extra
    return line + b"\n" + frame(version, hello) + frame(version, payload)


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
    cases = [
        fixture(b"02", b"venti-02:04-peer", b""),
        fixture(b"02", b"venti-02", bytes(range(256)) * 255),
        fixture(b"04", b"venti-04-test", bytes(range(256)) * 257),
        fixture(b"04", b"venti-05-04", b"short"),
        fixture(b"04", b"venti-04-\x7f", b"del"),
        fixture(b"04", b"venti-04-\x80", b"bad byte"),
        fixture(b"04", b"venti-04-test\r", b"bad cr"),
        fixture(b"04", b"venti-04-" + b"a" * 1013, b"limit"),
        fixture(b"04", b"venti-04-" + b"a" * 1014, b"too long"),
        fixture(b"04", b"venti-04", b"bad tag", tag=1),
        fixture(b"04", b"venti-04", b"extra", extra=b"x"),
        fixture(b"02", b"venti-02-fixture", b"truncated")[:-1],
    ]
    for i, data in enumerate(cases):
        results = []
        for exe in ("check", "probe"):
            result = sp.run([tmp / exe], cwd=tmp, input=data, capture_output=True, timeout=5)
            assert result.returncode >= 0, (i, exe, result.stderr)
            results.append((result.returncode == 0, result.stdout))
        assert results[0][0] == (i in (0, 1, 2, 3, 4, 7)), i
        assert results[0] == results[1], (i, [(ok, len(out), out[:64]) for ok, out in results])
    for version in (b"02", b"04"):
        for uid, reply, ok in [
            (None, b"\x05\0\0\x03sid\x03\x04", True),
            ("", b"\x05\0\0\x03sid\0\0", True),
            ("tester", b"\x05\0\0\x03sid\0\0", True),
            ("tester", b"\x01\0\0\x04oops", False),
            (None, b"\x05\0\0\x03sid\0", False),
            (None, b"\x03\0", False),
        ]:
            data = b"venti-" + version + b"-fixture\n"
            data += b"".join(frame(version, msg) for msg in (reply, b"\x03\0", b"\x11\0"))
            args = ["client"] + ([] if uid is None else [uid])
            results = []
            for exe in ("check", "probe"):
                result = sp.run([tmp / exe, *args], cwd=tmp, input=data, capture_output=True, timeout=5)
                assert result.returncode >= 0 and (result.returncode == 0) == ok, (exe, reply, result.stderr)
                if ok:
                    assert result.stderr == b"sid", (exe, result.stderr)
                results.append(result.stdout)
            assert results[0] == results[1], (args, results)
    print("Venti packet and client/server handshake fixtures match")
