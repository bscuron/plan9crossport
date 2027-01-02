const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Args = []const [:0]const u8;
const Command = @import("command.zig").Command;
const fs = @import("filesystem.zig");

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

const byteio = @import("byteio.zig");

// lib9 pipe() is a full-duplex socketpair. Ordinary command operands
// must remain literal even in a client that inherited libdraw's environment.
fn libdrawSocket(io: Io) bool {
    if (@import("builtin").os.tag == .windows) return false;
    const input = Io.File.stdin().stat(io) catch return false;
    const output = Io.File.stdout().stat(io) catch return false;
    return input.kind == .unix_domain_socket and output.kind == .unix_domain_socket and input.inode == output.inode;
}

pub fn main(init: std.process.Init) !u8 {
    defer @import("exits.zig").run();
    const alloc = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(alloc);
    var buf: [8192]u8 = undefined;
    var stdout: Io.File.Writer = .initStreaming(.stdout(), init.io, &buf);
    var out = &stdout.interface;
    const file_name = if (argv.len > 0) std.fs.path.basename(argv[0]) else "";
    const name = if (@import("builtin").os.tag == .windows and std.ascii.eqlIgnoreCase(std.fs.path.extension(file_name), ".exe")) std.fs.path.stem(file_name) else file_name;
    // libdraw launches DEVDRAW with its own client name in argv[0].
    if (argv.len == 3 and eq(argv[0], argv[1]) and eq(argv[2], "(devdraw)") and
        eq(init.environ_map.get("NOLIBTHREADDAEMONIZE") orelse "", "1") and
        libdrawSocket(init.io)) return @import("devdraw.zig").run(init.io, init.gpa, init.environ_map, &.{}, out);
    var command = @import("command.zig").lookupExecutable(if (argv.len > 0) argv[0] else "", name);
    const pty = @import("pty.zig");
    if (argv.len > 1 and (eq(name, "9") or command == .@"9term" or command == .@"9.rc" or command == .win) and
        (eq(argv[1], pty.helper) or eq(argv[1], pty.login_helper)))
        return pty.attach(init.io, init.gpa, init.environ_map, argv[2..], eq(argv[1], pty.login_helper));
    if (@import("builtin").os.tag == .macos) if (try @import("macapp.zig").launch(init, argv)) |result| return result;
    // Only the launcher may interpret an arbitrary first operand as a command.
    if (command == null and !eq(name, "9")) {
        std.debug.print("9: unknown command name {s}\n", .{name});
        return 1;
    }
    var args = if (argv.len > 0) argv[1..] else argv;
    const invoked = if (command == null and args.len > 0) @import("command.zig").lookup(args[0]) else command;
    if (invoked == .u or invoked == .@"u.rc" or invoked == .@"9.rc") {
        const sub = if (command == null) args[1..] else args;
        if (invoked != .@"9.rc") return @import("launcher.zig").external(init, argv[0], sub, true);
        if (sub.len == 0) return 0;
        if (@import("command.zig").lookup(sub[0]) == null) return @import("launcher.zig").external(init, argv[0], sub, false);
        args = sub;
        command = null;
    }
    if (command == null and eq(name, "9")) {
        if (args.len == 0) return 0;
        if (@import("command.zig").lookup(args[0]) == null) return @import("launcher.zig").external(init, argv[0], args, false);
    }
    // Built-in commands and any children they start inherit the same
    // installation root and PATH as external programs launched via 9.
    if (eq(name, "9") or invoked == .@"9.rc") try @import("launcher.zig").prepare(init, argv[0], false);
    const selected = command orelse @import("command.zig").lookup(args[0]).?;
    var silent = byteio.Output.init(init.io, buf[0..256]);
    if (selected == .cat or selected == .tee) @import("streams.zig").restoreSigio(init.io);
    switch (selected) {
        .cat, .echo, .tee, .wc => byteio.restorePipe(init.io),
        .read => out = &silent.interface,
        .basename, .cleanname => {
            byteio.restorePipe(init.io);
            out = &silent.interface;
        },
        .cal, .pbd => {
            // Both commands ignore output errors, but retain the inherited
            // disposition of SIGPIPE. Each fits in a single output buffer.
            byteio.restorePipe(init.io);
            silent = byteio.Output.init(init.io, &buf);
            out = &silent.interface;
        },
        else => {},
    }
    const status = dispatch(init.io, init.gpa, init.environ_map, argv[0], command, args, out) catch |err| {
        if (err == error.Usage) {
            std.debug.print("usage: 9 command [args...]\ncommands:", .{});
            for (std.meta.fieldNames(Command)) |field| std.debug.print(" {s}", .{field});
            std.debug.print("\n", .{});
        } else std.debug.print("9: {s}\n", .{@errorName(err)});
        return 1;
    };
    try out.flush();
    return status;
}

fn dispatch(io: Io, alloc: std.mem.Allocator, env: *const std.process.Environ.Map, self: Str, direct: ?Command, argv: Args, out: *Io.Writer) !u8 {
    const user = env.get("USER") orelse env.get("USERNAME") orelse "none";
    const namespace = env.get("NAMESPACE");
    var args = argv;
    const cmd = direct orelse blk: {
        if (args.len == 0) return error.Usage;
        args = argv[1..];
        break :blk @import("command.zig").lookup(argv[0]) orelse return error.Usage;
    };
    switch (cmd) {
        .u, .@"u.rc", .@"9.rc" => return error.Usage,
        .usage, .getflags => return @import("flags.zig").run(io, env, cmd, args),
        .man, .lookman => return @import("manual.zig").run(io, alloc, env, cmd == .lookman, args, out),
        .sig => return @import("manual.zig").sig(io, alloc, env.get("PLAN9"), args, out),
        .news => return @import("news.zig").run(io, alloc, env, args, out),
        .mk2make, .make2mk => return @import("mkconvert.zig").run(io, alloc, args, out, cmd == .mk2make),
        .mk => return @import("mk.zig").run(io, alloc, env, args, out),
        .@"9ar", .@"9c", .@"9l" => return @import("toolchain.zig").run(io, alloc, env, cmd, args),
        .@"dist/fixurls", .@"unix/fixurls" => return @import("manweb.zig").fix(io, alloc, args, cmd == .@"unix/fixurls"),
        .@"dist/addsrclinks" => return @import("manweb.zig").links(io, alloc, args, env.get("PLAN9") orelse "", out),
        .soelim, .doctype => return @import("roff.zig").run(io, alloc, args, cmd == .doctype, out),
        .tref => return @import("roff.zig").tref(io, alloc, args, out),
        .ramfs => return @import("ramfs.zig").run(io, alloc, user, env, if (direct != null) self else argv[0], args, out),
        .namespace => return @import("namespace.zig").run(io, alloc, user, env, args, out),
        .plumb => return @import("plumb.zig").run(io, alloc, user, env, args),
        .B, .E => return @import("edit.zig").run(io, alloc, user, env, args, out, cmd == .E),
        .bundle => return @import("bundle.zig").run(io, args, out),
        .samsave => return @import("edit.zig").save(io, args, out),
        .sam => if ((args.len == 0 or !eq(args[0], "-d")) and @import("sam.zig").graphicalEnabled(env)) return @import("sam.zig").graphical(io, alloc, env, args) else return @import("sam.zig").run(io, alloc, env, args, out, false),
        .ssam => return @import("sam.zig").run(io, alloc, env, args, out, cmd == .ssam),
        .Getdir => return @import("acme.zig").getdir(io, alloc, user, env) catch {
            std.debug.print("9p failed\n", .{});
            return 1;
        },
        .plumber => return @import("plumber.zig").run(io, alloc, user, env, self, direct != null, args),
        .acmeevent => return @import("acme.zig").run(io, out),
        .idiff => return @import("diff.zig").interactive(io, alloc, env, args, out),
        .listen1 => return @import("listen1.zig").run(io, alloc, env, if (direct != null) self else "listen1", args, out),
        .sftpcache => return @import("sftpcache.zig").run(io, alloc, env, user, self, direct != null, args),
        .dial => return @import("dial.zig").run(io, if (direct != null) self else "dial", args, out),
        .db => return @import("db.zig").run(io, alloc, args, out),
        .acid => return @import("acid.zig").run(io, alloc, args, out),
        .acidtypes => return @import("acidtypes.zig").run(io, alloc, args, out),
        .auxstats => return @import("auxstats.zig").run(io, env, args, out),
        .@"9pfuse" => return @import("fuse.zig").run(io, alloc, user, args, out),
        .vmount0 => return @import("vmount0.zig").run(io, args, out),
        .mount, .unmount, .vmount => return @import("mount.zig").run(io, alloc, user, env, cmd, args, out),
        .mnihongo => return @import("mnihongo.zig").run(io, alloc, env.get("PLAN9"), out),
        .stack => return @import("ps.zig").stack(io, alloc, env, args, out),
        .ps, .psu, .kill, .slay, .start, .stop => return @import("ps.zig").run(io, alloc, env, cmd, args, out),
        .hist, .yesterday => return @import("history.zig").run(io, alloc, env, cmd == .hist, args, out),
        .pbd => {
            var path: [512]u8 = undefined;
            const n = std.process.currentPath(io, &path) catch 0;
            const name = std.fs.path.basename(path[0..n]);
            try out.writeAll(if (n == 0 or n == path.len) "???" else if (name.len == 0) path[0..n] else name);
            return 0;
        },
        .wintext => return @import("wintext.zig").run(io, alloc, user, env, out),
        .acme => return @import("acmefs.zig").run(io, alloc, user, env, args),
        .devdraw => return @import("devdraw.zig").run(io, alloc, env, args, out),
        .auxclog => return @import("console.zig").clog(io, env.get("timezone"), if (direct != null) self else argv[0], args),
        .netkey => return @import("netkey.zig").run(io, alloc, env.get("service"), if (direct != null) self else argv[0], args, out),
        .readcons => return @import("console.zig").readcons(io, alloc, args, out),
        .adict => return @import("adict.zig").run(io, alloc, user, env, args),
        .dhcpleases => return @import("dhcpleases.zig").run(io, alloc, env.get("PLAN9"), env.get("timezone"), out),
        .dnsquery => return @import("dnsquery.zig").run(io, alloc, user, namespace, env.get("DISPLAY"), args, out),
        .ndbquery, .ndbipquery => return @import("ndb.zig").run(io, alloc, env.get("PLAN9"), args, out, cmd == .ndbipquery),
        .ndbmkhash => return @import("ndb.zig").mkhashOutput(io, alloc, args, out),
        .ndbmkdb => return @import("ndb.zig").mkdb(io, alloc, out),
        .ndbmkhosts => return @import("ndbhosts.zig").run(io, alloc, env.get("PLAN9"), args, out, "/lib/ndb"),
        .quote1, .quote2 => return @import("wintext.zig").quote(io, alloc, user, env, args, out, cmd == .quote2),
        .web => return @import("desktop.zig").web(io, alloc, env, args),
        .osxvers => return @import("desktop.zig").osxvers(io, alloc, out),
        .macargv => return @import("macapp.zig").macargv(alloc, args, out),
        .macedit => return @import("plumb.zig").macedit(io, alloc, user, env, args),
        .vwhois => return @import("plumb.zig").vwhois(io, alloc, user, env, args),
        .label, .awd => return @import("label.zig").run(io, alloc, env, args, cmd == .awd),
        .rc => return @import("rc.zig").run(io, alloc, env, args, out),
        .p => return @import("pager.zig").run(io, alloc, env, args, out),
        .@"9fs" => return @import("services.zig").fs9(io, alloc, user, env, args),
        .@"venti/readifile" => return @import("partconf.zig").readifile(io, if (direct != null) self else argv[0], args, out),
        .@"venti/conf" => return @import("partconf.zig").venti.run(io, args, out),
        .@"venti/reseal" => return @import("ventirepair.zig").reseal(io, alloc, args),
        .@"venti/cmparenas" => return @import("venticmp.zig").run(io, alloc, if (direct != null) self else argv[0], args, out),
        .@"venti/printmap", .@"venti/printindex", .@"venti/printarenas" => return @import("ventiindexcmd.zig").inspect(io, alloc, cmd, args, out),
        .@"venti/buildindex", .@"venti/checkindex", .@"venti/syncindex" => return @import("ventiindexcmd.zig").maintain(io, alloc, cmd, args),
        .@"venti/fmtindex", .@"venti/fmtisect", .@"venti/fmtbloom", .@"venti/fmtarenas" => return @import("ventiindexcmd.zig").formatPartition(io, alloc, env.get("timezone"), cmd, if (direct != null) self else argv[0], args),
        .@"venti/mirrorarenas" => return @import("ventimove.zig").mirror(io, alloc, args),
        .@"venti/wrarena" => return @import("ventimove.zig").writeArena(io, alloc, env, args, out),
        .@"venti/fixarenas" => return @import("ventirepair.zig").run(io, alloc, args),
        .@"venti/checkarenas", .@"venti/findscore", .@"venti/clumpstats" => return @import("ventidirectory.zig").run(io, alloc, cmd, args, out),
        .@"venti/printarena" => return @import("ventiarena.zig").printArena(io, alloc, args, out),
        .@"venti/dump", .@"venti/copy", .@"venti/readlist" => return @import("ventiwalk.zig").run(io, alloc, env, cmd, args, out),
        .@"venti/randtest" => return @import("ventirand.zig").run(io, alloc, env, args, out),
        .@"venti/venti" => return @import("ventistore.zig").run(io, alloc, args),
        .@"venti/printarenapart", .@"venti/rdarena", .@"venti/verifyarena" => return @import("ventiarena.zig").run(io, alloc, env.get("timezone"), cmd, if (direct != null) self else argv[0], args, out),
        .@"venti/devnull", .@"venti/ro" => return @import("ventisrv.zig").run(io, alloc, env, cmd == .@"venti/ro", args),
        .@"venti/readfile", .@"venti/writefile", .@"venti/read", .@"venti/write", .@"venti/sync", .@"venti/root", .@"venti/mkroot" => return @import("venticmd.zig").run(io, alloc, env, cmd, args, out),
        .@"fossil/view" => return @import("fossilview.zig").run(io, alloc, env, args, out),
        .@"fossil/fossil" => return @import("fossilsrv.zig").run(io, alloc, user, env, args, out),
        .@"fossil/flchk" => {
            try @import("fossilcheck.zig").run(io, alloc, env, args, out);
            return 0;
        },
        .@"fossil/conf", .@"fossil/flfmt", .@"fossil/last" => return @import("fossilcmd.zig").run(io, alloc, env, cmd, args, out),
        .vnfs => return @import("vnfs.zig").run(io, alloc, env, args, out),
        .disknfs => return @import("disknfs.zig").run(io, alloc, args, out),
        .vbackup => return @import("vbackup.zig").backup(io, alloc, env, args, out),
        .vcat => return @import("vbackup.zig").cat(io, alloc, env, args, out),
        .vacfs => return @import("vacfs.zig").run(io, alloc, user, env, args, out),
        .vac => return @import("vaccmd.zig").create(io, alloc, user, env, args, out),
        .unvac => return @import("vaccmd.zig").unvac(io, alloc, env, args, out),
        .mntgen => return @import("mntgen.zig").run(io, alloc, user, env, args),
        .srv => return @import("services.zig").srv(io, alloc, user, env, args),
        .import => return @import("import.zig").run(io, alloc, user, env, args, out),
        .@"9import" => return @import("services.zig").import9(io, alloc, user, env, args),
        .@"9pserve" => return @import("proxy.zig").run(io, alloc, env.get("verbose9pserve"), args, out),
        .@"9p" => return @import("client.zig").runWithZone(io, alloc, user, namespace, env.get("DISPLAY"), env.get("timezone"), args, out),
        .Netfiles => return @import("netfiles.zig").run(io, alloc, user, env, args),
        .netfileget, .netfileput, .netfilestat => return @import("client.zig").netfile(io, alloc, user, env, cmd, args, out),
        .pic, .svgpic, .tpic => return @import("pic.zig").run(io, alloc, if (direct != null) self else argv[0], args, cmd == .svgpic, cmd == .tpic, out),
        .scat => return @import("scat.zig").run(io, alloc, env, args, out),
        .astro => return @import("astro.zig").run(io, alloc, env, args, out),
        .date => return @import("calendar.zig").date(io, env.get("timezone"), args, out),
        .calendar => return @import("calendar.zig").calendar(io, env, args, out),
        .units => return @import("units.zig").run(io, alloc, env.get("PLAN9"), args, out),
        .plot => return @import("plot.zig").run(io, alloc, user, env, args, out),
        .lpsend, .lpdsend => return @import("lpwire.zig").run(io, alloc, args, cmd == .lpdsend, out),
        .lpdaemon => return @import("lpdaemon.zig").run(io, alloc, env, out),
        .LOCK, .UNLOCK => return @import("lp.zig").lock(io, args, cmd == .UNLOCK),
        .lp => return @import("lp.zig").run(io, alloc, env, args, out),
        .page, .psv => return @import("page.zig").run(io, alloc, env, args, out, @tagName(cmd)),
        .proof => return @import("proof.zig").run(io, alloc, env, args, out),
        .postreverse => return @import("postreverse.zig").run(io, alloc, args, out),
        .hardcopy, .printfont, .psencoding => return @import("postscript/tools.zig").run(io, alloc, env.get("PLAN9"), switch (cmd) {
            .hardcopy => .hardcopy,
            .printfont => .printfont,
            else => .psencoding,
        }, args, out),
        .laserbar => return @import("postscript/legacy.zig").laserbar(args, out),
        .ibmfont, .macfont => return @import("postscript/legacy.zig").font(io, args, cmd == .macfont, out),
        .text2post => return @import("text2post.zig").convert(io, alloc, env.get("PLAN9") orelse ".", env.get("tabstop"), args, null, out),
        .tr2post => return @import("tr2post.zig").run(io, alloc, env.get("PLAN9"), args, out),
        .psdownload, .psfonts => return @import("psdownload.zig").run(io, alloc, env.get("PLAN9"), args, cmd == .psfonts, out),
        .grap => return @import("grap.zig").run(io, alloc, env.get("PLAN9"), if (direct != null) self else argv[0], args, out),
        .graph => return @import("graph.zig").run(io, alloc, args, out),
        .hoc => return @import("hoc.zig").run(io, alloc, if (direct != null) self else argv[0], args, out),
        .bc => return @import("bc.zig").run(io, alloc, env, args, out),
        .map => return @import("map/map.zig").wrapper(io, alloc, env, args, out),
        .mapdemo => return @import("mapdemo.zig").run(io, alloc, env, args, out),
        .mapd => return @import("map/map.zig").run(io, alloc, env, args, out),
        .route => return @import("map/route.zig").run(args, out),
        .dc => return @import("dc.zig").run(io, alloc, env, args, out),
        .cal => return @import("calendar.zig").cal(io, env.get("timezone"), args, out),
        .primes => return @import("primes.zig").run(args, out),
        .core => return @import("core.zig").run(io, alloc, env, args, out),
        .src => return @import("src.zig").run(io, alloc, user, env, args, out),
        .seq => return @import("seq.zig").run(args, out),
        .ascii => return @import("ascii.zig").command(io, if (direct != null) self else argv[0], args),
        .pemdecode, .pemencode => return @import("pem.zig").run(io, alloc, if (direct != null) self else argv[0], cmd == .pemencode, args, out),
        .unicode => return @import("text.zig").unicodeCommand(io, args),
        .unutf => return @import("text.zig").unutf(io),
        .strings => return @import("text.zig").strings(io, args),
        .echo => {
            const line = try echoLine(alloc, args);
            defer alloc.free(line);
            byteio.echo(io, line) catch |err| {
                std.debug.print("echo: write error: {s}\n", .{@import("metadata.zig").errorText(err)});
                return 0;
            };
        },
        .basename => {
            const dir = args.len > 0 and eq(args[0], "-d");
            if (dir) args = args[1..];
            if (args.len < 1 or args.len > 2) return usage("basename [-d] string [suffix]");
            const path = args[0];
            var result: Str = if (std.mem.cutScalarLast(u8, path, '/')) |parts| (if (dir) parts[0] else parts[1]) else if (dir) "." else path;
            if (!dir and args.len == 2 and std.mem.endsWith(u8, result, args[1])) result = result[0 .. result.len - args[1].len];
            try @import("utf.zig").writeFmtString(out, result);
            try out.writeByte('\n');
        },
        .cleanname => {
            var dir: ?Str = null;
            while (args.len > 0 and option(args[0])) {
                const flag = args[0];
                args = args[1..];
                if (eq(flag, "--")) break;
                if (flag[1] != 'd') return usage("cleanname [-d pwd] name...");
                if (flag.len > 2) dir = flag[2..] else {
                    if (args.len == 0) return usage("cleanname [-d pwd] name...");
                    dir = args[0];
                    args = args[1..];
                }
            }
            if (args.len == 0) return usage("cleanname [-d pwd] name...");
            for (args) |arg| {
                // cleanname -d uses sprint("%s/%s") before cleaning,
                // so an incomplete rune cannot eat the joining slash.
                var path: Io.Writer.Allocating = .init(alloc);
                defer path.deinit();
                if (dir != null and !std.mem.startsWith(u8, arg, "/")) {
                    try @import("utf.zig").writeFmtString(&path.writer, dir.?);
                    try path.writer.writeByte('/');
                    try @import("utf.zig").writeFmtString(&path.writer, arg);
                } else try path.writer.writeAll(arg);
                try @import("utf.zig").writeFmtString(out, @import("path.zig").cleanname(path.written()));
                try out.writeByte('\n');
                out.flush() catch {};
            }
        },
        .rm => return fs.rm(io, args),
        .@"test" => return @import("testcmd.zig").run(io, args),
        .mkdir, .touch, .mtime, .fsize => return fs.run(io, cmd, args, out),
        .read => return @import("lines.zig").read(io, alloc, args, out),
        .uniq => return @import("lines.zig").uniq(io, args),
        .tr => return @import("tr.zig").run(io, alloc, if (direct != null) self else argv[0], args),
        .zerotrunc => return @import("streams.zig").zerotrunc(io),
        .cmp, .comm => return @import("compare.zig").run(io, cmd, args, out),
        .look => return @import("look.zig").run(io, alloc, env.get("PLAN9"), args, out),
        .fortune => return @import("fortune.zig").run(io, alloc, env.get("PLAN9"), args, out),
        .join => return @import("join.zig").run(io, args, out),
        .fmt => return @import("fmt.zig").run(io, alloc, env.get("tabstop"), if (direct != null) self else argv[0], args),
        .col => return @import("col.zig").run(io, alloc, if (direct != null) self else argv[0], args, out),
        .sort => return @import("sort.zig").run(io, alloc, env.get("TMPDIR") orelse env.get("TEMP") orelse ".", args, out),
        .pr => return @import("pr.zig").run(io, alloc, env.get("timezone"), args, out),
        .diff => return @import("diff.zig").run(io, alloc, args, out),
        .sed => return @import("sed.zig").run(io, alloc, args, out),
        .awk => return @import("awk.zig").run(io, alloc, env, args, out),
        .ed => return @import("ed.zig").run(io, alloc, env, args, out),
        .deroff => return @import("deroff.zig").run(io, alloc, args, out),
        .delatex => return @import("delatex.zig").run(io, alloc, args, out),
        .cb => return @import("cb.zig").run(io, alloc, args, out),
        .tcs => return @import("tcs.zig").run(io, alloc, args, out),
        .htmlfmt => return @import("htmlfmt.zig").run(io, alloc, args, out),
        .spell, .sprog => return @import("spell.zig").run(io, alloc, args, out, cmd == .spell),
        .dict, .mkindex => return @import("dict.zig").run(io, alloc, env, args, out, cmd == .mkindex),
        .@"make.index", .doclean, .deroman, .@"range.prep", .rotate, .@"range.sort", .@"range.collapse", .reroman, .@"num.collapse", .@"gen.key", .@"see.prep", .@"final.sort", .hierarchy, .format => return @import("bookindex.zig").run(io, alloc, env, cmd, args, out),
        .tbl => return @import("tbl.zig").run(io, alloc, args, out),
        .eqn => return @import("eqn.zig").run(io, alloc, env, if (direct != null) self else "eqn", args, out),
        .troff, .nroff => return @import("troff.zig").run(io, alloc, env, args, out, cmd == .nroff),
        .troff2html => return @import("troff2html.zig").run(io, alloc, if (direct != null) self else "troff2html", args, out),
        .htmlroff => return @import("troff.zig").htmlRun(io, alloc, env, if (direct != null) self else "htmlroff", args, out),
        .lex => return @import("lex.zig").run(io, alloc, args, out),
        .yacc => return @import("yacc.zig").run(io, alloc, args, out),
        .unesc => return @import("mail.zig").unesc(io, alloc, out),
        .wmail => return @import("mail.zig").wmail(io, alloc, env, args),
        .@"upas/deliver" => return @import("upasdeliver.zig").run(io, alloc, env, if (direct != null) self else "upas/deliver", args),
        .@"upas/list" => return @import("upaslist.zig").run(io, alloc, if (direct != null) self else "upas/list", args),
        .@"upas/token" => return @import("upastoken.zig").run(io, alloc, env, if (direct != null) self else "upas/token", args, out),
        .@"upas/unvf" => return @import("unvf.zig").run(io, alloc, out),
        .@"upas/fs" => return @import("mailfs.zig").run(io, alloc, env, user, args, out),
        .msgcat => return @import("mail.zig").msgcat(io, alloc, env, args, out),
        .Mail => return @import("acmemail.zig").run(io, alloc, env, user, args),
        .nedmail => return @import("nedmail.zig").run(io, alloc, env, user, args, out),
        .mail => if (!@import("nedmail.zig").readMail(args)) return @import("marshal.zig").run(io, alloc, env, user, args, out) else return @import("nedmail.zig").run(io, alloc, env, user, args, out),
        .spam, .unspam, .spambox, .unspambox, .isspam => return @import("mailfilter.zig").run(io, alloc, env, cmd, args, out),
        .msgtok => return @import("msgtok.zig").run(io, alloc, args, out),
        .addhash => return @import("bayes.zig").addhash(io, alloc, if (direct != null) self else argv[0], args, out),
        .bayes => return @import("bayes.zig").bayes(io, alloc, args, out),
        .dblook => return @import("faces.zig").dblook(io, alloc, env, args, out),
        .faces => return @import("faces.zig").run(io, alloc, env, user, args, out),
        .aliasmail => return @import("aliasmail.zig").run(io, alloc, env, args, out),
        .filter => return @import("mailfilter.zig").filter(io, alloc, env, user, args),
        .marshal => return @import("marshal.zig").run(io, alloc, env, user, args, out),
        .auxpm => return @import("auxpm.zig").run(io, alloc, args, out),
        .troff2png => return @import("troff2png.zig").run(io, alloc, env, args, out),
        .hget => return @import("hget.zig").run(io, alloc, env, if (direct != null) self else argv[0], args, out),
        .fontsrv => return @import("fontsrv.zig").run(io, alloc, user, env, args, out),
        .grep, .g => return @import("grep.zig").run(io, alloc, args, cmd == .g, out),
        .time => return @import("time.zig").run(io, alloc, args),
        .sleep => {
            if (args.len == 0) return 0;
            var seconds = @import("strtol.zig").atol(args[0]);
            while (seconds > 0) : (seconds -= 1) try Io.sleep(io, .fromSeconds(1), .awake);
        },
        .split => return @import("split.zig").run(io, alloc, args, out),
        .xd => return @import("xd.zig").run(io, args, out.buffer),
        .dd => return @import("dd.zig").run(io, alloc, args, out),
        .du => return @import("du.zig").run(io, alloc, args, out),
        .ls => return @import("ls.zig").run(io, alloc, env.get("timezone"), args, out),
        .mc, .lc => return @import("columns.zig").run(io, alloc, env, cmd == .lc, args, out),
        .crop => return @import("crop.zig").run(io, alloc, if (direct != null) self else argv[0], args, out),
        .iconv => return @import("iconv.zig").run(io, alloc, if (direct != null) self else argv[0], args, out),
        .img => return @import("img.zig").run(io, alloc, env, if (direct != null) self else argv[0], args),
        .clock => return @import("clock.zig").run(io, alloc, env),
        .tweak => return @import("tweak.zig").run(io, alloc, env, if (direct != null) self else argv[0], args),
        .stats => return @import("stats.zig").run(io, alloc, env, if (direct != null) self else argv[0], args),
        .gview => return @import("gview.zig").run(io, alloc, env, if (direct != null) self else argv[0], args),
        .cmapcube => return @import("cmapcube.zig").run(io, alloc, env, if (direct != null) self else argv[0], args),
        .colors, .tcolors => return @import("colors.zig").run(io, alloc, env, if (direct != null) self else argv[0], args, cmd == .tcolors),
        .statusbar => return @import("statusbar.zig").run(io, alloc, env, if (direct != null) self else argv[0], args, out),
        .toppm => return @import("ppm.zig").toppm(io, alloc, if (direct != null) self else argv[0], args, out),
        .snarfer => return @import("snarfer.zig").run(io, alloc, env, args, out),
        .xshove => return @import("xshove.zig").run(io, alloc, env, args, out),
        .winwatch => return @import("winwatch.zig").run(io, alloc, env, args),
        .rio => return @import("rio.zig").run(io, alloc, env, self, argv, direct != null),
        .win => return @import("win.zig").run(io, alloc, env, self, user, args),
        .@"9term" => return @import("term.zig").run(io, alloc, env, self, args),
        .paint => return @import("paint.zig").run(io, alloc, env, if (direct != null) self else argv[0], args),
        .ico => return @import("ico.zig").run(io, alloc, env, if (direct != null) self else argv[0], args, false, out),
        .toico => return @import("ico.zig").run(io, alloc, env, if (direct != null) self else argv[0], args, true, out),
        .jpegdump => return @import("jpegdump.zig").run(io, args, out),
        .ppm, .png, .bmp, .gif, .yuv, .jpg => return @import("ppm.zig").run(std.meta.stringToEnum(@import("ppm.zig").Format, @tagName(cmd)).?, io, alloc, env, if (direct != null) self else argv[0], args, out),
        .topng => return @import("png.zig").topng(io, alloc, if (direct != null) self else argv[0], args, out),
        .togif => return @import("togif.zig").run(io, alloc, if (direct != null) self else argv[0], args, out),
        .resample => return @import("resample.zig").run(io, alloc, if (direct != null) self else "resample", args, out),
        .nobs => {
            const sed_args = try alloc.alloc([:0]const u8, args.len + 1);
            defer alloc.free(sed_args);
            sed_args[0] = "s/.\x08//g";
            @memcpy(sed_args[1..], args);
            return @import("sed.zig").run(io, alloc, sed_args, out);
        },
        .file => return @import("file.zig").run(io, alloc, args, out),
        .gzip, .gunzip => return @import("gzip.zig").run(io, alloc, env.get("timezone"), cmd == .gunzip, args, out),
        .tar => return @import("tar.zig").run(io, alloc, env.get("timezone"), args, out),
        .compress, .uncompress, .zcat => return @import("compress.zig").run(io, alloc, cmd, args, out),
        .bzip2, .bunzip2 => return @import("bzip2.zig").run(io, alloc, cmd == .bunzip2, args, out),
        .zip => return @import("zip.zig").run(io, alloc, env.get("timezone"), args, out),
        .unzip => return @import("zip.zig").unzip(io, alloc, env.get("timezone"), args, out),
        .@"32vfs", .v6fs, .v10fs, .zipfs, .tarfs, .cpiofs, .tapfs, .tpfs => return @import("tapefs.zig").run(io, alloc, cmd, user, env, args, out),
        .@"9660srv" => return @import("isosrv.zig").run(io, alloc, user, env, args, out),
        .mkfs, .mkext => return @import("mkfs.zig").run(io, alloc, env, if (direct != null) self else argv[0], cmd == .mkext, args, out),
        .mk9660, .dump9660 => return @import("iso9660.zig").run(io, alloc, env, cmd == .mk9660, args),
        .tail => return @import("tail.zig").run(io, alloc, args, out),
        .sum, .freq, .tee => return @import("streams.zig").run(io, alloc, cmd, if (direct != null) self else argv[0], args),
        .cat, .wc, .md5sum, .sha1sum => return files(io, cmd, if (direct != null) self else @tagName(cmd), args, out),
    }
    return 0;
}

fn echoLine(alloc: std.mem.Allocator, args: Args) ![]u8 {
    const suppress = args.len > 0 and eq(args[0], "-n");
    const words = args[@intFromBool(suppress)..];
    var len = (words.len -| 1) + @as(usize, @intFromBool(!suppress));
    for (words) |word| len += word.len;
    const line = try alloc.alloc(u8, len);
    var w = Io.Writer.fixed(line);
    for (words, 0..) |word, i| {
        if (i != 0) w.writeByte(' ') catch unreachable;
        w.writeAll(word) catch unreachable;
    }
    if (!suppress) w.writeByte('\n') catch unreachable;
    return line;
}

test "echo only treats the first -n as an option" {
    const t = std.testing;
    const cases = [_]struct { Args, Str }{
        .{ &.{}, "\n" },
        .{ &.{"-n"}, "" },
        .{ &.{ "-n", "a", "", "b" }, "a  b" },
        .{ &.{ "-n", "-n", "δ" }, "-n δ" },
        .{ &.{ "-e", "a", "-n" }, "-e a -n\n" },
    };
    for (cases) |case| {
        const bytes = try echoLine(t.allocator, case[0]);
        defer t.allocator.free(bytes);
        try t.expectEqualStrings(case[1], bytes);
    }
}

fn usage(comptime synopsis: Str) u8 {
    std.debug.print("usage: " ++ synopsis ++ "\n", .{});
    return 1;
}

fn option(arg: Str) bool {
    return arg.len > 1 and arg[0] == '-';
}

const Counter = struct {
    values: [5]u64 = @splat(0),
    word: bool = false,
    pending: u8 = 0,

    fn update(self: *Counter, bytes: Str) void {
        self.values[4] += bytes.len;
        for (bytes) |c| {
            // Mirror wc.c's statec4 table, which accepts only 80..97 here.
            if (self.pending != 0 and c >= 0x80 and c <= (if (self.pending == 3) @as(u8, 0x97) else 0xbf)) {
                self.pending -= 1;
                continue;
            }
            self.values[0] += @intFromBool(c == '\n');
            const word = c != ' ' and c != '\t' and c != '\n';
            self.values[1] += @intFromBool(word and !self.word);
            self.word = word;
            self.values[2] += 1;
            self.values[3] += @intFromBool(self.pending != 0 or (c >= 0x80 and c < 0xc0) or c >= 0xf8);
            self.pending = switch (c) {
                0xc0...0xdf => 1,
                0xe0...0xef => 2,
                0xf0...0xf7 => 3,
                else => 0,
            };
        }
    }
};

// cat uses sysfatal, which formats its path with lib9 %s.
fn catFailure(action: Str, name: Str, err: anyerror) u8 {
    const message = std.fmt.allocPrint(std.heap.page_allocator, "{s} {f}: {s}", .{ action, @import("utf.zig").fmtString(name), @import("metadata.zig").errorText(err) }) catch return 1;
    defer std.heap.page_allocator.free(message);
    // sysfatal uses vseprint into a 256-byte buffer.
    var end = @min(message.len, 255);
    while (end < message.len and end > 0 and message[end] & 0xc0 == 0x80) end -= 1;
    std.debug.print("cat: {s}\n", .{message[0..end]});
    return 1;
}

// wc prints each report immediately. A failed print does not change
// the exit status or prevent subsequent input files from being counted.
fn report(io: Io, flags: [5]bool, values: [5]u64, name: ?Str) void {
    var buf: [1024]u8 = undefined;
    var stdout = byteio.Output.init(io, &buf);
    const out = &stdout.interface;
    formatCounts(out, flags, values, name) catch return;
    out.flush() catch {};
}

fn formatCounts(out: *Io.Writer, flags: [5]bool, values: [5]u64, name: ?Str) !void {
    var first = true;
    for (flags, values) |enabled, value| {
        if (!enabled) continue;
        if (!first) try out.writeByte(' ');
        try out.print("{d:>7}", .{value});
        first = false;
    }
    if (name) |n| {
        try out.writeByte(' ');
        try @import("utf.zig").writeFmtString(out, n);
    }
    try out.writeByte('\n');
}

fn files(io: Io, cmd: Command, program: Str, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    var flags: [5]bool = @splat(false);
    while (cmd != .cat and args.len > 0 and option(args[0])) {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        if (cmd != .wc) {
            std.debug.print("usage: {s} [file...]\n", .{@tagName(cmd)});
            return 1;
        }
        for (arg[1..]) |c| {
            const index = std.mem.findScalar(u8, "lwrbc", c) orelse {
                std.debug.print("Usage: {s} [-lwrbc] [file ...]\n", .{program});
                return 1;
            };
            flags[index] = true;
        }
    }
    if (std.mem.findScalar(bool, &flags, true) == null) flags = .{ true, true, false, false, true };
    var total: [5]u64 = @splat(0);
    var status: u8 = 0;
    for (0..@max(1, args.len)) |i| {
        const name: ?Str = if (args.len == 0) null else args[i];
        const input = if (name) |n| (if (cmd == .cat or cmd == .wc) byteio.nullDevice(n) orelse n else n) else null;
        const file = if (input) |path| Io.Dir.cwd().openFile(io, path, .{}) catch |err| {
            const n = name.?;
            const message = @import("metadata.zig").errorText(err);
            if (cmd == .wc) {
                if (n.len == 0)
                    std.debug.print("{s}\n", .{message})
                else
                    std.debug.print("{s}: {s}\n", .{ n, message });
                status = 1;
            } else {
                if (cmd == .cat) return catFailure("can't open", n, err);
                std.debug.print("{s}: can't open {s}: {s}\n", .{ @tagName(cmd), n, message });
            }
            continue;
        } else Io.File.stdin();
        defer if (name != null) file.close(io);
        var count: Counter = .{};
        var md5 = @import("libsec.zig").MD5state.init(.{});
        var sha = @import("libsec.zig").SHA1state.init(.{});
        var buf: [8192]u8 = undefined;
        while (true) {
            const n = (if (cmd == .cat or cmd == .wc) byteio.read(io, file, &buf) else file.readStreaming(io, &.{&buf})) catch |err| switch (err) {
                error.EndOfStream => break,
                error.Canceled => return err,
                else => {
                    // wc reports the partial counts. The digest tools finish
                    // the bytes read so far, exactly as in their sum routines.
                    const message = @import("metadata.zig").errorText(err);
                    if (cmd == .cat) return catFailure("error reading", name orelse "<stdin>", err);
                    if (cmd == .wc) std.debug.print("{s}: {s}\n", .{ name orelse "<nil>", message });
                    break;
                },
            };
            const data = buf[0..n];
            switch (cmd) {
                .wc => count.update(data),
                .cat => byteio.writeAll(io, .stdout(), data) catch |err|
                    return catFailure("write error copying", name orelse "<stdin>", err),
                .md5sum => md5.update(data),
                .sha1sum => sha.update(data),
                else => unreachable,
            }
        }
        switch (cmd) {
            .wc => {
                count.values[3] += @intFromBool(count.pending != 0);
                report(io, flags, count.values, name);
                for (&total, count.values) |*t, v| t.* += v;
            },
            .md5sum, .sha1sum => {
                if (cmd == .md5sum) try out.print("{x}", .{md5.finalResult()}) else try out.print("{x}", .{sha.finalResult()});
                if (name) |n| try out.print("\t{s}", .{n});
                try out.writeByte('\n');
            },
            else => {},
        }
    }
    if (cmd == .wc and args.len > 1) report(io, flags, total, "total");
    return status;
}

test "command output" {
    const cases = [_]struct { Args, Str }{
        .{ &.{ "basename", "-d", "/file" }, "\n" },
        .{ &.{ "basename", "dir/日.txt", ".txt" }, "日\n" },
        .{ &.{ "cleanname", "", "a/b/../..", "//../a/./b/", "../a/../../c" }, ".\n.\n/a/b\n../../c\n" },
        .{ &.{ "cleanname", "-d", "/a/b", "../c", "/x" }, "/a/c\n/x\n" },
    };
    for (cases) |case| {
        var buf: [256]u8 = undefined;
        var out = Io.Writer.fixed(&buf);
        try std.testing.expectEqual(0, try dispatch(std.testing.io, std.testing.allocator, &std.process.Environ.Map.init(std.testing.allocator), "9", null, case[0], &out));
        try std.testing.expectEqualStrings(case[1], out.buffered());
    }
}

test "wc preserves partial runes and words across reads" {
    var count: Counter = .{};
    count.update("a\rB \xe2");
    count.update("\x82\xac\n\xff");
    try std.testing.expectEqual([5]u64{ 1, 3, 7, 1, 9 }, count.values);
}
