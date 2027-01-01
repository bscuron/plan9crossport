"""Compare libplumb message operations locally, without a plumber or a namespace."""
import os
from pathlib import Path
import subprocess
import tempfile

plan9 = Path(os.environ.get("PLAN9", "../plan9port")).resolve()
reference = r"""
#include <u.h>
#include <libc.h>
#include <plumb.h>

void
main(int argc, char **argv)
{
    char buf[20000], *packed, *value;
    int n, more;
    Plumbmsg *m;
    n = readn(0, buf, sizeof buf);
    m = plumbunpackpartial(buf, n, &more);
    if(m == nil){
        print("missing %d\n", more);
        exits(nil);
    }
    if(argc > 1){
        m->attr = plumbaddattr(m->attr, plumbunpackattr(argv[1]));
        value = plumblookup(m->attr, "a");
        if(value != nil)
            print("%s\n", value);
        if(value != nil)
            m->attr = plumbdelattr(m->attr, "a");
    }
    packed = plumbpack(m, &n);
    write(1, packed, n);
    free(packed);
    plumbfree(m);
    exits(nil);
}
"""
probe = r"""
const std = @import("std");
const p = @import("plumb");
pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    var ib: [8192]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(init.io, &ib);
    const data = try input.interface.allocRemaining(a, .unlimited);
    var ob: [8192]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &ob);
    const w = &output.interface;
    var more: usize = undefined;
    if (try p.plumbunpackpartial(init.gpa, data, &more)) |msg| {
        var owned = msg;
        defer p.plumbfree(&owned);
        const m = &owned.message;
        if (args.len > 1) {
            var extra = p.Message{};
            try p.plumbunpackattr(&extra, a, args[1]);
            try p.plumbaddattr(m, owned.arena.allocator(), extra.attrs.items);
            if (p.plumblookup(m.*, "a")) |value| {
                try w.print("{s}\n", .{value});
                _ = p.plumbdelattr(m, "a");
            }
        }
        try p.plumbpack(m.*, w);
    } else try w.print("missing {d}\n", .{more});
    try w.flush();
}
"""

with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    (root / "ref.c").write_text(reference)
    (root / "test.zig").write_text(probe)
    subprocess.run(["cc", "-I", plan9 / "include", root / "ref.c", "-L", plan9 / "lib",
                    "-lplumb", "-l9", "-lm", "-lpthread", "-o", root / "ref"], check=True)
    subprocess.run(["zig", "build-exe", "--dep", "plumb", f"-Mroot={root}/test.zig",
                    "-Mplumb=src/plumb.zig", f"-femit-bin={root}/probe"], check=True)

    def check(frame, *args):
        def run(cmd):
            result = subprocess.run([root / cmd, *args], input=frame, capture_output=True,
                                    cwd=root, timeout=10, check=True)
            return result.stdout, result.stderr

        expected = run("ref")
        actual = run("probe")
        assert actual == expected, (frame[:80], len(frame), args, expected, actual)

    header = b"src\nedit\n/tmp\ntext\n"
    for length in (b"0", b"", b"abc", b"3", b"3x", b"03", b"+0x3", b"010", b"-1",
                   b"4294967299", b"  3 ", b"2147483647", b"999999999999999999999"):
        for payload in (b"", b"a\0", b"a\0b", b"abcdefgh"):
            check(header + b"\n" + length + b"\n" + payload)
    check(b"src\0hidden\ndst\nwd\ntype\na=1\0b=2\n1\nx")
    for attrs in (b"", b"a='a ''b'' c' a=2 b=", b"=empty a=one=two", b"bad a=oops",
                  b"a='unclosed a=2", b"a=1\tb=2  c=3", b"a=word' one'two",
                  b"a=" + b"x"*4096 + b"b=2", b"a=' " + b"x"*4094 + b"' b=2",
                  b"a='" + b"''"*2048 + b"'"):
        frame = header + attrs + b"\n3\nx\0y"
        check(frame)
        check(frame, "a='added value' b=3")
