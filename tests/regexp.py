"""Compare the local regexp(3) byte and rune APIs to the installed library."""
from pathlib import Path
import os
import subprocess
import tempfile

plan9 = Path(os.environ.get("PLAN9", "../plan9port")).resolve()
reference = r"""
#include <u.h>
#include <libc.h>
#include <regexp.h>

void
main(int argc, char **argv)
{
    Reprog *prog;
    Resub m[10] = {0};
    char *s, dst[64];
    Rune text[1024], out[64], repl[64];
    int i, ok, lo, hi, cap;
    prog = argv[1][0]=='l' ? regcomplit(argv[2]) :
           argv[1][0]=='n' ? regcompnl(argv[2]) : regcomp(argv[2]);
    lo = atoi(argv[4]);
    hi = atoi(argv[5]);
    cap = atoi(argv[7]);
    if(argv[1][1]=='r'){
        for(i=0, s=argv[3]; *s; i++) s+=chartorune(&text[i], s);
        text[i]=0;
        for(i=0, s=argv[6]; *s; i++) s+=chartorune(&repl[i], s);
        repl[i]=0;
        if(hi>=0){
            m[0].s.rsp=text+lo;
            m[0].e.rep=text+hi;
        }
        ok=rregexec(prog, text, m, nelem(m));
        print("%d", ok);
        for(i=0; i<nelem(m); i++) if(m[i].s.rsp)
            print(" %d=%d,%d", i, (int)(m[i].s.rsp-text), (int)(m[i].e.rep-text));
        rregsub(repl, out, cap*sizeof(Rune), m, nelem(m));
        print("\n%S", out);
    }else{
        if(hi>=0){
            m[0].s.sp=argv[3]+lo;
            m[0].e.ep=argv[3]+hi;
        }
        ok=regexec(prog, argv[3], m, nelem(m));
        print("%d", ok);
        for(i=0; i<nelem(m); i++) if(m[i].s.sp)
            print(" %d=%d,%d", i, (int)(m[i].s.sp-argv[3]), (int)(m[i].e.ep-argv[3]));
        regsub(argv[6], dst, cap, m, nelem(m));
        print("\n");
        write(1, dst, strlen(dst));
    }
    free(prog);
    exits(nil);
}
"""
probe = r"""
const std = @import("std");
const re = @import("regexp");
fn runes(a: std.mem.Allocator, text: []const u8) ![]u21 {
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    var result: std.ArrayList(u21) = .empty;
    while (it.nextCodepoint()) |c| try result.append(a, c);
    return result.items;
}
pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const r = args[1][1] == 'r';
    var error_message: []const u8 = undefined;
    var prog = re.compileDiagnostic(a, args[2], .{ .libregexp = true, .literal = args[1][0]=='l',
        .dot_newline = args[1][0]=='n' }, &error_message) catch {
        var ew = std.Io.File.stderr().writerStreaming(init.io, &.{});
        try re.regerror(&ew.interface, error_message);
        return 1;
    };
    defer prog.deinit();
    var m: [10]re.Resub = @splat(null);
    if (args[5][0] != '-') m[0] = .{ .start = try std.fmt.parseInt(usize,args[4],10),
                                      .end = try std.fmt.parseInt(usize,args[5],10) };
    const cap = try std.fmt.parseInt(usize,args[7],10);
    const text = try runes(a, args[3]);
    const ok = if (r) try re.rregexec(&prog,text,&m) else try re.regexec(&prog,args[3],&m);
    var buf: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const w = &output.interface;
    try w.print("{d}", .{@intFromBool(ok)});
    for (m,0..) |entry,i| if (entry) |s| {
        try w.print(" {d}={d},{d}", .{i,s.start,s.end});
    };
    try w.writeByte('\n');
    if (r) {
        const dest = try a.alloc(u21,cap);
        for (re.rregsub(text,try runes(a,args[6]),dest,&m)) |c| try w.print("{u}", .{c});
    } else {
        try w.writeAll(re.regsub(args[3],args[6],try a.alloc(u8,cap),&m));
    }
    try w.flush();
    return 0;
}
"""

with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    (root / "ref.c").write_text(reference)
    (root / "test.zig").write_text(probe)
    subprocess.run(["cc", "-I", plan9 / "include", root / "ref.c", "-L", plan9 / "lib",
                    "-lregexp9", "-l9", "-lm", "-lpthread", "-o", root / "ref"], check=True)
    subprocess.run(["zig", "build-exe", "--dep", "regexp", f"-Mroot={root}/test.zig",
                    "-Mregexp=src/regexp.zig", f"-femit-bin={root}/probe"], check=True)

    def check(pattern, text, mode="s", start=0, end=-1, cap=64):
        for kind in ("b", "r"):
            args = [mode + kind, pattern, text, str(start), str(end), r"\2-&-\0-\1-\9-\&-\\", str(cap)]

            def run(name):
                result = subprocess.run([root / name, *args], cwd=root, timeout=10, capture_output=True)
                return result.returncode, result.stdout, result.stderr

            expected = run("ref")
            actual = run("probe")
            assert actual == expected, (args, expected, actual)

    for expr in ("[a-b-d]+", "[^-a]+", "[^]+", "[]", r"[\-\]]+", "[α-ω]+", "z|abc",
                 "(a|ab)(c?)", "((a)|(a))", "(ab|a)+", "(a*)(a*)", "a?", "^x$", "x$"):
        check(expr, "abc-]αβγ\nx")
    for mode in ("s", "l", "n"):
        check("a.b", "a\nb a.b", mode)
        check(r"a\+b", "a+b", mode)
    for cap in (1, 2, 4, 9, 64):
        check("(λ+)(界)", "xλλ界", cap=cap)
    for expr in ("(ab)$", "^ab", "b$", "(.*)", "a|abc"):
        check(expr, "xabcd", start=1, end=3)
    for expr in ("[a-]", "[-a]", "[abc", "[a-b-]", "[" + "a"*32 + "]",
                 "[^" + "a"*31 + "]", "[a]"*129, "a|", "(", "x)"):
        check(expr, "abc")

    # The initial marker occupies one of 20 operator slots. Pending
    # concatenations and alternatives consume slots alongside parentheses.
    for prefix, depths in (("(", (18, 19, 20)), ("a(", (9, 10)), ("a|(", (9, 10))):
        for depth in depths:
            for inner in ("a", "a+", "ab", "ab?"):
                check(prefix * depth + inner + ")" * depth, "a" * 12)
    for n in (127, 128):
        check("^" + "(a)" * n, "a" * 127)
    for expr in ("()", "a()", "a(", "(a", "a|)", "a|(", "(a|)", "a(|b)", "a(*)",
                 "a||b", "*+", "+?", "?*", "(*", "(*a", "(+)", "x|*", "x(*)",
                 "x(**)", "a|+b", "a|??", "x(**", "x(||", "|[", "*[", "([x-]"):
        check(expr, "abc")
    check("(" * 40 + "a" + ")" * 40, "(" * 40 + "a" + ")" * 40, "l")
    check("(" * 20 + "a" + ")" * 20, "a", "n")
