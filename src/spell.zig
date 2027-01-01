const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const fmtString = @import("utf.zig").fmtString;
const bio = @import("bio.zig");
const bio_size = bio.buffer_size;
// Affix masks and ordered transformation tables from Plan 9 spell/code.h and sprog.c.
const ED: u32 = (1 << 0);
const ADJ: u32 = (1 << 1);
const NOUN: u32 = (1 << 2);
const PROP_COLLECT: u32 = (1 << 3);
const ACTOR: u32 = (1 << 4);
const EST: u32 = (1 << 5);
const COMP: u32 = (EST | ACTOR);
const DONT_TOUCH: u32 = (1 << 6);
const ION: u32 = (1 << 7);
const N_AFFIX: u32 = (1 << 8);
const V_AFFIX: u32 = (1 << 9);
const V_IRREG: u32 = (1 << 10);
const VERB: u32 = (V_IRREG | ED);
const MAN: u32 = (1 << 11);
const ADV: u32 = (1 << 12);
const STOP: u32 = (1 << 14);
const NOPREF: u32 = (1 << 13);
const MONO: u32 = (1 << 15);
const IN: u32 = (1 << 16);
const _Y: u32 = (1 << 17);
const ALL: u32 = (~(NOPREF | STOP | DONT_TOUCH | MONO | IN));
const prefixes = [_]Str{ "anti", "auto", "bio", "counter", "dis", "electro", "femto", "geo", "giga", "hyper", "immuno", "im", "intra", "inter", "in", "ir", "iso", "kilo", "magneto", "mega", "meta", "micro", "mid", "milli", "mini", "mis", "mono", "multi", "nano", "neuro", "non", "out", "over", "para", "photo", "pico", "poly", "pre", "pseudo", "psycho", "quasi", "radio", "re", "semi", "stereo", "sub", "super", "tele", "tera", "thermo", "ultra", "under", "un" };
const Action = enum { nop, subst, strip, ize, i_to_y, ily, CCe, tion, an, s, es, bility, y_to_e };
const Rule = struct { action: Action, n: i8, d: Str, a: Str };
const Suffix = struct { ending: Str, first: Rule, mask: u32, allowed: u32, second: ?Rule = null };
const suffixes = [_]Suffix{
    .{ .ending = "phobia", .first = .{ .action = .subst, .n = 1, .d = "-e+ia", .a = "" }, .mask = NOUN, .allowed = NOUN },
    .{ .ending = "iac", .first = .{ .action = .strip, .n = 1, .d = "", .a = "+c" }, .mask = N_AFFIX, .allowed = ADJ | NOUN },
    .{ .ending = "istic", .first = .{ .action = .strip, .n = 2, .d = "", .a = "+ic" }, .mask = N_AFFIX, .allowed = ADJ | N_AFFIX | NOUN },
    .{ .ending = "itic", .first = .{ .action = .ize, .n = 1, .d = "-e+ic", .a = "" }, .mask = N_AFFIX, .allowed = ADJ },
    .{ .ending = "graphic", .first = .{ .action = .i_to_y, .n = 1, .d = "-y+ic", .a = "" }, .mask = NOUN, .allowed = ADJ | NOUN },
    .{ .ending = "scopic", .first = .{ .action = .ize, .n = 1, .d = "-e+ic", .a = "" }, .mask = NOUN, .allowed = ADJ },
    .{ .ending = "metric", .first = .{ .action = .i_to_y, .n = 1, .d = "-y+ic", .a = "" }, .mask = NOUN, .allowed = ADJ },
    .{ .ending = "logic", .first = .{ .action = .i_to_y, .n = 1, .d = "-y+ic", .a = "" }, .mask = NOUN, .allowed = ADJ },
    .{ .ending = "onomic", .first = .{ .action = .i_to_y, .n = 1, .d = "-y+ic", .a = "" }, .mask = NOUN, .allowed = ADJ },
    .{ .ending = "phobic", .first = .{ .action = .subst, .n = 1, .d = "-e+ic", .a = "" }, .mask = NOUN, .allowed = ADJ },
    .{ .ending = "ed", .first = .{ .action = .strip, .n = 1, .d = "", .a = "+d" }, .mask = ED, .allowed = ADJ | COMP, .second = .{ .action = .i_to_y, .n = 2, .d = "-y+ied", .a = "+ed" } },
    .{ .ending = "hood", .first = .{ .action = .ily, .n = 4, .d = "-y+ihood", .a = "+hood" }, .mask = NOUN | ADV, .allowed = NOUN },
    .{ .ending = "ance", .first = .{ .action = .subst, .n = 1, .d = "-t+ce", .a = "" }, .mask = ADJ, .allowed = N_AFFIX | _Y | NOUN | VERB | ACTOR | V_AFFIX },
    .{ .ending = "ence", .first = .{ .action = .subst, .n = 1, .d = "-t+ce", .a = "" }, .mask = ADJ, .allowed = N_AFFIX | _Y | NOUN | VERB | ACTOR | V_AFFIX },
    .{ .ending = "fiable", .first = .{ .action = .i_to_y, .n = 4, .d = "-y+iable", .a = "" }, .mask = V_IRREG, .allowed = ADJ },
    .{ .ending = "able", .first = .{ .action = .CCe, .n = 4, .d = "-e+able", .a = "+able" }, .mask = V_AFFIX, .allowed = ADJ },
    .{ .ending = "ive", .first = .{ .action = .subst, .n = 0, .d = "-ion+ive", .a = "" }, .mask = N_AFFIX | V_AFFIX, .allowed = NOUN | N_AFFIX | ADJ },
    .{ .ending = "ize", .first = .{ .action = .CCe, .n = 3, .d = "-e+ize", .a = "+ize" }, .mask = N_AFFIX | ADJ, .allowed = V_AFFIX | VERB | ION | COMP },
    .{ .ending = "like", .first = .{ .action = .strip, .n = 4, .d = "", .a = "+like" }, .mask = N_AFFIX, .allowed = ADJ },
    .{ .ending = "eeing", .first = .{ .action = .strip, .n = 3, .d = "", .a = "+ing" }, .mask = V_IRREG, .allowed = ADJ | NOUN },
    .{ .ending = "making", .first = .{ .action = .strip, .n = 6, .d = "", .a = "+making" }, .mask = NOUN, .allowed = NOUN },
    .{ .ending = "keeping", .first = .{ .action = .strip, .n = 7, .d = "", .a = "+keeping" }, .mask = NOUN, .allowed = NOUN },
    .{ .ending = "ing", .first = .{ .action = .CCe, .n = 3, .d = "-e+ing", .a = "+ing" }, .mask = V_IRREG, .allowed = ADJ | ED | NOUN },
    .{ .ending = "oidal", .first = .{ .action = .strip, .n = 2, .d = "", .a = "+al" }, .mask = NOUN | ADJ, .allowed = ADJ },
    .{ .ending = "ical", .first = .{ .action = .strip, .n = 2, .d = "", .a = "+al" }, .mask = NOUN | ADJ, .allowed = ADJ | NOUN | N_AFFIX },
    .{ .ending = "mental", .first = .{ .action = .strip, .n = 2, .d = "", .a = "+al" }, .mask = N_AFFIX, .allowed = ADJ },
    .{ .ending = "ional", .first = .{ .action = .strip, .n = 2, .d = "", .a = "+al" }, .mask = N_AFFIX, .allowed = ADJ | NOUN },
    .{ .ending = "ful", .first = .{ .action = .ily, .n = 3, .d = "-y+iful", .a = "+ful" }, .mask = N_AFFIX, .allowed = ADJ | NOUN },
    .{ .ending = "ism", .first = .{ .action = .CCe, .n = 3, .d = "-e+ism", .a = "ism" }, .mask = N_AFFIX | ADJ, .allowed = NOUN },
    .{ .ending = "ogram", .first = .{ .action = .subst, .n = -1, .d = "-ph+m", .a = "" }, .mask = NOUN, .allowed = NOUN },
    .{ .ending = "ification", .first = .{ .action = .i_to_y, .n = 6, .d = "-y+ication", .a = "" }, .mask = ION, .allowed = NOUN | N_AFFIX },
    .{ .ending = "ization", .first = .{ .action = .ize, .n = 4, .d = "-e+ation", .a = "" }, .mask = ION, .allowed = NOUN | N_AFFIX },
    .{ .ending = "tion", .first = .{ .action = .tion, .n = 3, .d = "-e+ion", .a = "+ion" }, .mask = ION, .allowed = NOUN | N_AFFIX | V_AFFIX | VERB | ACTOR },
    .{ .ending = "onian", .first = .{ .action = .an, .n = 3, .d = "", .a = "+ian" }, .mask = NOUN | PROP_COLLECT, .allowed = NOUN | N_AFFIX },
    .{ .ending = "woman", .first = .{ .action = .strip, .n = 5, .d = "", .a = "+woman" }, .mask = MAN, .allowed = PROP_COLLECT | N_AFFIX },
    .{ .ending = "man", .first = .{ .action = .strip, .n = 3, .d = "", .a = "+man" }, .mask = MAN, .allowed = PROP_COLLECT | N_AFFIX | VERB },
    .{ .ending = "an", .first = .{ .action = .an, .n = 1, .d = "", .a = "+n" }, .mask = NOUN | PROP_COLLECT, .allowed = NOUN | N_AFFIX },
    .{ .ending = "women", .first = .{ .action = .strip, .n = 5, .d = "", .a = "+women" }, .mask = MAN, .allowed = PROP_COLLECT },
    .{ .ending = "men", .first = .{ .action = .strip, .n = 3, .d = "", .a = "+man" }, .mask = MAN, .allowed = PROP_COLLECT },
    .{ .ending = "person", .first = .{ .action = .strip, .n = 6, .d = "", .a = "+person" }, .mask = MAN, .allowed = PROP_COLLECT },
    .{ .ending = "ship", .first = .{ .action = .strip, .n = 4, .d = "", .a = "+ship" }, .mask = NOUN | PROP_COLLECT, .allowed = NOUN | N_AFFIX },
    .{ .ending = "grapher", .first = .{ .action = .subst, .n = 1, .d = "-y+er", .a = "" }, .mask = ACTOR, .allowed = NOUN, .second = .{ .action = .strip, .n = 2, .d = "", .a = "+er" } },
    .{ .ending = "graphyer", .first = .{ .action = .nop, .n = 0, .d = "", .a = "" }, .mask = 0, .allowed = NOUN },
    .{ .ending = "lyer", .first = .{ .action = .nop, .n = 0, .d = "", .a = "" }, .mask = 0, .allowed = NOUN },
    .{ .ending = "maker", .first = .{ .action = .strip, .n = 5, .d = "", .a = "+maker" }, .mask = NOUN, .allowed = NOUN },
    .{ .ending = "keeper", .first = .{ .action = .strip, .n = 6, .d = "", .a = "+keeper" }, .mask = NOUN, .allowed = NOUN },
    .{ .ending = "er", .first = .{ .action = .strip, .n = 1, .d = "", .a = "+r" }, .mask = ACTOR, .allowed = NOUN | N_AFFIX | VERB | ADJ, .second = .{ .action = .i_to_y, .n = 2, .d = "-y+ier", .a = "+er" } },
    .{ .ending = "ator", .first = .{ .action = .tion, .n = 2, .d = "-e+or", .a = "" }, .mask = ION, .allowed = NOUN | N_AFFIX | _Y },
    .{ .ending = "ctor", .first = .{ .action = .tion, .n = 2, .d = "", .a = "+or" }, .mask = ION, .allowed = NOUN | N_AFFIX },
    .{ .ending = "ptor", .first = .{ .action = .tion, .n = 2, .d = "", .a = "+or" }, .mask = ION, .allowed = NOUN | N_AFFIX },
    .{ .ending = "ness", .first = .{ .action = .ily, .n = 4, .d = "-y+iness", .a = "+ness" }, .mask = ADJ | ADV, .allowed = NOUN | N_AFFIX },
    .{ .ending = "less", .first = .{ .action = .ily, .n = 4, .d = "-y+iless", .a = "+less" }, .mask = NOUN | PROP_COLLECT, .allowed = ADJ },
    .{ .ending = "es", .first = .{ .action = .s, .n = 1, .d = "", .a = "+s" }, .mask = NOUN | V_IRREG, .allowed = DONT_TOUCH, .second = .{ .action = .es, .n = 2, .d = "-y+ies", .a = "+es" } },
    .{ .ending = "'s", .first = .{ .action = .s, .n = 2, .d = "", .a = "+'s" }, .mask = PROP_COLLECT | NOUN, .allowed = DONT_TOUCH },
    .{ .ending = "s", .first = .{ .action = .s, .n = 1, .d = "", .a = "+s" }, .mask = NOUN | V_IRREG, .allowed = DONT_TOUCH },
    .{ .ending = "ment", .first = .{ .action = .strip, .n = 4, .d = "", .a = "+ment" }, .mask = V_AFFIX, .allowed = NOUN | N_AFFIX | ADJ | VERB },
    .{ .ending = "est", .first = .{ .action = .strip, .n = 2, .d = "", .a = "+st" }, .mask = EST, .allowed = DONT_TOUCH, .second = .{ .action = .i_to_y, .n = 3, .d = "-y+iest", .a = "+est" } },
    .{ .ending = "logist", .first = .{ .action = .i_to_y, .n = 2, .d = "-y+ist", .a = "" }, .mask = N_AFFIX, .allowed = NOUN | N_AFFIX },
    .{ .ending = "ist", .first = .{ .action = .CCe, .n = 3, .d = "-e+ist", .a = "+ist" }, .mask = N_AFFIX | ADJ, .allowed = NOUN | N_AFFIX | COMP },
    .{ .ending = "ancy", .first = .{ .action = .subst, .n = 1, .d = "-t+cy", .a = "" }, .mask = ADJ | N_AFFIX, .allowed = NOUN | N_AFFIX },
    .{ .ending = "ency", .first = .{ .action = .subst, .n = 1, .d = "-t+cy", .a = "" }, .mask = ADJ | N_AFFIX, .allowed = NOUN | N_AFFIX },
    .{ .ending = "bility", .first = .{ .action = .bility, .n = 5, .d = "-le+ility", .a = "" }, .mask = ADJ | V_AFFIX, .allowed = NOUN | N_AFFIX },
    .{ .ending = "ousity", .first = .{ .action = .nop, .n = 0, .d = "", .a = "" }, .mask = NOUN, .allowed = 0 },
    .{ .ending = "blity", .first = .{ .action = .nop, .n = 0, .d = "", .a = "" }, .mask = 0, .allowed = NOUN },
    .{ .ending = "ity", .first = .{ .action = .CCe, .n = 3, .d = "-e+ity", .a = "+ity" }, .mask = ADJ, .allowed = NOUN | N_AFFIX },
    .{ .ending = "bly", .first = .{ .action = .y_to_e, .n = 1, .d = "-e+y", .a = "" }, .mask = ADJ, .allowed = ADV },
    .{ .ending = "cly", .first = .{ .action = .nop, .n = 0, .d = "", .a = "" }, .mask = 0, .allowed = 0 },
    .{ .ending = "blely", .first = .{ .action = .nop, .n = 0, .d = "", .a = "" }, .mask = 0, .allowed = 0 },
    .{ .ending = "plely", .first = .{ .action = .nop, .n = 0, .d = "", .a = "" }, .mask = 0, .allowed = 0 },
    .{ .ending = "ly", .first = .{ .action = .ily, .n = 2, .d = "-y+ily", .a = "+ly" }, .mask = ADJ, .allowed = ADV | COMP },
    .{ .ending = "metry", .first = .{ .action = .subst, .n = 0, .d = "-er+ry", .a = "" }, .mask = NOUN, .allowed = NOUN | N_AFFIX },
    .{ .ending = "y", .first = .{ .action = .CCe, .n = 1, .d = "-e+y", .a = "+y" }, .mask = _Y, .allowed = ADJ | COMP },
};
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn vowel(c: u8) bool {
    return std.mem.findScalar(u8, "aeiouyAEIOUY", c) != null;
}
fn voiced(w: Str) bool {
    for (w) |c| if (vowel(c)) return true;
    return false;
}
fn ordinal(w: Str) bool {
    var i: usize = 0;
    while (i < w.len and std.ascii.isDigit(w[i])) i += 1;
    if (i == 0 or i + 2 != w.len or std.ascii.isUpper(w[i]) != std.ascii.isUpper(w[i + 1])) return false;
    const tail: Str = if (i > 1 and w[i - 2] == '1') "th" else switch (w[i - 1]) {
        '1' => "st",
        '2' => "nd",
        '3' => "rd",
        else => "th",
    };
    return std.ascii.eqlIgnoreCase(w[i..], tail);
}
const Checker = struct {
    dict: std.StringHashMapUnmanaged(u32) = .empty,
    british: bool = false,
    debug: bool = false,
    verbose: bool = false,
    codes: bool = false,
    acme: bool = false,
    affix: [1024]u8 = undefined,
    derivation: [20]Str = undefined,
    len: usize = 0,
    pref: usize = 0,
    suff: bool = false,
    fuel: usize = 0,
    fn decode(self: *Checker, a: Allocator, data: Str) !void {
        if (data.len < 2) return error.BadDictionary;
        const n: usize = std.mem.readInt(u16, data[0..2], .big);
        var i: usize = 2 + 4 * n;
        if (i >= data.len) return error.BadDictionary;
        // readdict expands prefix-compressed records into the same 300000
        // bytes that hold the unread part of the dictionary.
        const capacity = 300000;
        if (data.len - i >= capacity) return error.DictionaryFull;
        var expanded: usize = 0;
        var prev: Str = "";
        while (i < data.len) {
            if (data.len - i < 2 or data[i] < 128) return error.BadDictionary;
            const common = (data[i] >> 3) & 15;
            const code = (@as(usize, data[i] & 7) << 8) | data[i + 1];
            if (common > prev.len or code >= n) return error.BadDictionary;
            i += 2;
            const start = i;
            while (i < data.len and data[i] < 128) i += 1;
            const word = try std.mem.concat(a, u8, &.{ prev[0..common], data[start..i] });
            if (prev.len != 0 and common < 2 and !std.mem.lessThan(u8, prev[0..@min(2, prev.len)], word[0..@min(2, word.len)])) return error.UnsortedDictionary;
            expanded += @max(2, word.len);
            // readdict has consumed one byte of lookahead at this point.
            if (expanded + (data.len - i -| 1) > capacity) return error.DictionaryFull;
            prev = word;
            try self.dict.put(a, prev, std.mem.readInt(u32, data[2 + 4 * code ..][0..4], .big));
        }
    }
    fn append(self: *Checker, v: Str) void {
        for (v) |c| {
            if (self.len == self.affix.len) break;
            self.affix[self.len] = if (self.british and c == 'z') 's' else c;
            self.len += 1;
        }
    }
    fn lookup(self: *Checker, w: Str) u32 {
        const h = self.dict.get(w) orelse 0;
        if (self.debug) {
            std.debug.print("={f}", .{fmtString(w)});
            const tags = [_]Str{ "n", "pc", if (h & VERB == VERB) "v" else if (h & V_IRREG != 0) "vi" else "ed", "a", if (h & COMP == ACTOR) "er" else "comp", "d", "na", "adv", "ion", "va", "man", "nopref", "ms", "in", "y", "s" };
            var sep: Str = " ";
            for ([_]u32{ NOUN, PROP_COLLECT, VERB, ADJ, COMP, DONT_TOUCH, N_AFFIX, ADV, ION, V_AFFIX, MAN, NOPREF, MONO, IN, _Y, STOP }, tags) |bit, tag| if (h & bit != 0) {
                std.debug.print("{s}{s}", .{ sep, tag });
                sep = ",";
            };
            std.debug.print("\n", .{});
        }
        return h;
    }
    fn prefix(self: *Checker, word: Str, mask: u32, depth: usize) u32 {
        var w = word;
        var route: [250]Str = undefined; // Each prefix consumes at least two bytes.
        var count: usize = 0;
        var prev: Str = "";
        while (w.len > 1) {
            const h = self.lookup(w);
            // tryword records every dictionary hit before checking whether
            // its affix flags allow this derivation. Keep prior attempts.
            if (h != 0) {
                self.pref = count;
                if (mask & MONO != 0) {
                    self.append("+");
                    self.append(w[w.len - 1 ..]);
                }
                for (route[0..count]) |p| {
                    self.append("+");
                    self.append(p);
                }
                var level = depth;
                while (level > 0) {
                    level -= 1;
                    self.append(self.derivation[level]);
                }
            }
            if (prev.len > 0 and h & NOPREF != 0) return 0;
            if (eq(prev, "un") and h & IN != 0) return 0;
            if (eq(prev, "in") or eq(prev, "ir") or eq(prev, "im")) {
                if (h & IN == 0 or prev[1] != switch (w[0]) {
                    'r' => @as(u8, 'r'),
                    'm', 'p' => 'm',
                    else => 'n',
                }) return 0;
            }
            if (h & mask & ~MONO != 0 and h & MONO >= mask & MONO) return h;
            for (prefixes) |p| {
                if (std.mem.startsWith(u8, w, p) and voiced(w[p.len..])) {
                    prev = p;
                    route[count] = p;
                    count += 1;
                    w = w[p.len..];
                    break;
                }
            } else return 0;
        }
        return 0;
    }
    fn strip(self: *Checker, w: Str, mask: u32, depth: usize, next: u8) u32 {
        if (w.len < 2) return 0;
        const last = w[w.len - 1];
        const prior = w[w.len - 2];
        const h = self.prefix(w, mask, depth + 1);
        if (h != 0 and !(h & MONO != 0 and vowel(next) and vowel(prior))) return h;
        if (vowel(next) and !vowel(last) and last == prior) {
            const single = self.prefix(w[0 .. w.len - 1], mask | MONO, depth + 1);
            if (single != 0) return single;
        }
        return self.suffix(w, mask, depth + 1);
    }
    fn transform(self: *Checker, w: Str, rule: Rule, mask: u32, depth: usize) u32 {
        if (rule.action == .nop) return 0;
        // The -ogram substitution grows its stem by one byte (-m +ph).
        var n = if (rule.n < 0) w.len + 1 else w.len - @as(usize, @intCast(rule.n));
        if (n < 2 or n >= 501) return 0;
        var buf: [504]u8 = undefined;
        const copied = @min(w.len, n);
        @memcpy(buf[0..copied], w[0..copied]);
        if (n > copied) buf[copied] = 0;
        const last = buf[n - 1];
        const prior = buf[n - 2];
        const next = if (n < w.len) w[n] else 0;
        var msg = rule.a;
        var simple = false;
        var validate = false;
        var swap = false;
        var add_e = false;
        switch (rule.action) {
            .nop => return 0,
            .strip => {},
            .s => {
                if (depth > 0) return 0;
                if (next == 's') switch (last) {
                    'y' => if (!vowel(prior) and !std.ascii.isUpper(w[0])) return 0,
                    'x', 'z', 's' => return 0,
                    'h' => if (prior == 'c' or prior == 's') return 0,
                    else => {},
                };
            },
            .an => {
                if (!std.ascii.isUpper(w[0])) return 0;
                simple = true;
            },
            .ize => {
                buf[n - 1] = 'e';
                msg = rule.d;
            },
            .y_to_e => add_e = true,
            .ily => {
                if (next == last and last == prior) return 0;
                if (last == 'y' and !vowel(prior) and voiced(w[0 .. n - 2])) return 0;
                swap = last == 'i';
                validate = true;
            },
            .i_to_y => swap = true,
            .bility => {
                buf[n] = 'l';
                n += 1;
                add_e = true;
            },
            .es => {
                if (depth > 0) return 0;
                switch (last) {
                    'i' => swap = true,
                    'h' => if (prior != 'c' and prior != 's') return 0,
                    's', 'z', 'x' => {},
                    else => return 0,
                }
            },
            .subst => {
                var i = n;
                if (vowel(last)) i -= 1;
                while (i > 0 and !vowel(buf[i - 1])) i -= 1;
                if (i < 2 or !voiced(w[0 .. i - 1])) return 0;
                const repl = rule.d[1..std.mem.findScalar(u8, rule.d, '+').?];
                if (repl.len > n) return 0;
                @memcpy(buf[n - repl.len .. n], repl);
                msg = rule.d;
            },
            .tion => {
                add_e = vowel(prior) and prior != 'y';
                simple = !add_e;
            },
            .CCe => {
                if (last == 'e' or ((last == 'g' or last == 'c') and next == 'a')) return 0;
                const forced = (last == 'l' and !vowel(prior) and prior != 'l' and prior != 'r' and prior != 'w') or last == 'u' or (std.mem.findScalar(u8, "cgsvz", last) != null and last != prior and !vowel(prior));
                if (forced or (!vowel(last) and vowel(prior))) {
                    buf[n] = 'e';
                    self.derivation[depth] = rule.d;
                    const h = self.strip(buf[0 .. n + 1], mask, depth, 0);
                    if (h != 0) return h;
                    if (forced and !(prior == 'n' and last == 'g')) return 0;
                }
                validate = true;
            },
        }
        if (add_e) {
            if (std.mem.findScalar(u8, "aei", buf[n - 1]) != null) return 0;
            buf[n] = 'e';
            n += 1;
            msg = rule.d;
        }
        if (swap) {
            if (std.ascii.isUpper(w[0])) return 0;
            if (last == 'i' and !vowel(prior)) {
                buf[n - 1] = 'y';
                msg = rule.d;
            }
            validate = true;
        }
        if (validate) {
            const c = buf[n - 1];
            if ((c == 'a' or c == 'e') and (next == 'a' or next == 'e' or next == 'i') or (c == 'i' and next == 'i') or (c == 'o' and next == 'a') or (!vowel(c) and c == next and c == prior)) return 0;
        }
        self.derivation[depth] = msg;
        return if (simple) self.prefix(buf[0..n], mask, depth + 1) else self.strip(buf[0..n], mask, depth, if (add_e) 0 else next);
    }
    fn suffix(self: *Checker, w: Str, mask: u32, depth: usize) u32 {
        if (depth >= 20 or self.fuel == 0) return 0;
        self.fuel -= 1;
        for (suffixes) |entry| {
            if (entry.ending.len > w.len) continue;
            for (entry.ending, w[w.len - entry.ending.len ..]) |c, v| {
                if (v != if (self.british and c == 'z') 's' else c) break;
            } else {
                const n: usize = @intCast(@max(entry.first.n, 0));
                if (n > w.len or !voiced(w[0 .. w.len - n])) continue;
                if (entry.allowed & mask == 0) return 0;
                var h = self.transform(w, entry.first, entry.mask | STOP, depth);
                if (h == 0) if (entry.second) |alt| {
                    h = self.transform(w, alt, entry.mask | STOP, depth);
                };
                if (h != 0) self.suff = true;
                return h;
            }
        }
        return 0;
    }
    fn check(self: *Checker, word: Str) u32 {
        self.len = 0;
        self.suff = false;
        self.fuel = 1024;
        if (word.len < 2 or word.len >= 500) return 0;
        var buf: [500]u8 = undefined;
        const w = buf[0..word.len];
        @memcpy(w, word);
        const mask = ALL | STOP | DONT_TOUCH;
        for (w) |c| {
            if (std.ascii.isLower(c)) break;
        } else {
            const h = self.prefix(w, mask, 0);
            if (h != 0) return h;
            for (w[1..]) |*c| c.* = std.ascii.toLower(c.*);
        }
        while (true) {
            var h = self.prefix(w, mask, 0);
            if (h == 0) h = self.suffix(w, mask, 0);
            if (h != 0 or !std.ascii.isUpper(w[0])) return h;
            w[0] = std.ascii.toLower(w[0]);
        }
    }
};
// sprog writes verbose derivations and codes directly, but buffers
// misspellings through Bio. A flush can occur in the middle of a word.
fn process(checker: *Checker, out: *Io.Writer, misses: *Io.Writer.Allocating, raw: Str) !bool {
    if (raw.len >= bio_size) return false;
    const line = std.mem.sliceTo(raw, 0);
    var word = line;
    if (checker.acme) {
        const first = std.mem.findScalar(u8, word, ':') orelse return false;
        const second = std.mem.findScalar(u8, word[first + 1 ..], ':') orelse return false;
        word = word[first + second + 2 ..];
    }
    const stem = word[0..@min(word.len, 499)];
    if (ordinal(stem)) return true;
    const h = checker.check(stem);
    if (h == 0 or h & STOP != 0) {
        if (checker.codes) {
            try out.writeByte('-');
        } else {
            try misses.writer.print("{f}\n", .{fmtString(line)});
            while (misses.written().len > bio_size) {
                const buf = misses.written();
                var n: usize = bio_size;
                while (buf[n] & 0xc0 == 0x80) n -= 1;
                try out.writeAll(buf[0..n]);
                @memmove(buf[0 .. buf.len - n], buf[n..]);
                misses.writer.end -= n;
            }
        }
    } else if (checker.codes) {
        const count = @min(checker.pref, 4) * 2 + @as(usize, @intFromBool(checker.suff));
        try out.writeByte(if (checker.verbose) '0' + @as(u8, @intCast(count)) else '+');
    } else if (checker.verbose and checker.len > 0) {
        try out.print("{s}\t{f}\n", .{ checker.affix[0..checker.len], fmtString(word) });
    }
    return true;
}

fn usage() u8 {
    std.debug.print("usage: spell [-bcCvx] [-f file]\n", .{});
    return 1;
}

fn less(_: void, x: Str, y: Str) bool {
    return std.mem.lessThan(u8, x, y);
}
pub fn run(io: Io, alloc: Allocator, argv: []const [:0]const u8, out: *Io.Writer, wrapper: bool) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var checker = Checker{};
    var path: ?Str = null;
    var args = argv;
    var dictionary_pending = false;
    var extra_operand = false;
    var files: std.ArrayList([:0]const u8) = .empty;
    try files.append(a, "-w");
    while (args.len > 0) {
        const arg = args[0];
        args = args[1..];
        if (wrapper) {
            // The rc wrapper passes only separate spell flags. A pending
            // -f consumes the next argument that isn't another spell flag.
            if (eq(arg, "-f")) {
                dictionary_pending = true;
                continue;
            }
            if (arg.len != 2 or arg[0] != '-' or std.mem.findScalar(u8, "abcvx", arg[1]) == null) {
                if (dictionary_pending) path = arg else try files.append(a, arg);
                dictionary_pending = false;
                continue;
            }
        } else if (arg.len == 0 or arg[0] != '-') {
            extra_operand = true;
            break;
        }
        for (arg[1..]) |flag| switch (flag) {
            'a' => checker.acme = true,
            'b' => checker.british = true,
            'c' => checker.codes = true,
            'C' => {
                checker.codes = true;
                checker.verbose = true;
            },
            'v' => checker.verbose = true,
            'x' => checker.debug = true,
            'f' => {
                if (args.len == 0) {
                    std.debug.print("spell: -f requires another argument\n", .{});
                    return 1;
                }
                path = args[0];
                args = args[1..];
                break;
            },
            else => return usage(),
        };
    }
    if (checker.acme) {
        checker.codes = false;
        checker.verbose = false;
    }
    const data: Str = if (path) |p| Io.Dir.cwd().readFileAlloc(io, p, a, .unlimited) catch {
        std.debug.print("cannot open {s}\n", .{p});
        return 1;
    } else if (checker.british) @embedFile("brspell") else @embedFile("amspell");
    checker.decode(a, data) catch |err| {
        if (err == error.OutOfMemory) return err;
        if (err == error.DictionaryFull) {
            std.debug.print("not enough space for dictionary\n", .{});
        } else {
            if (err == error.UnsortedDictionary) std.debug.print("the dict isnt sorted or \nmemmove didn't work\n", .{});
            std.debug.print("trouble reading {s}\n", .{path orelse return err});
        }
        return 1;
    };
    if (extra_operand) return usage();
    var misses = Io.Writer.Allocating.init(alloc);
    defer misses.deinit();
    if (wrapper) {
        var words: std.ArrayList(Str) = .empty;
        var doc = Io.Writer.Allocating.init(a);
        const status = try @import("deroff.zig").run(io, a, files.items, &doc.writer);
        if (status != 0) return status;
        var lines = std.mem.splitScalar(u8, doc.written(), '\n');
        while (lines.next()) |line| {
            if (lines.index == null) break;
            try words.append(a, line);
        }
        std.mem.sort(Str, words.items, {}, less);
        for (words.items, 0..) |line, i| {
            if (i != 0 and eq(line, words.items[i - 1])) continue;
            if (!try process(&checker, out, &misses, line)) break;
        }
    } else {
        var buf: [bio_size]u8 = undefined;
        var r = Io.File.stdin().readerStreaming(io, &buf);
        var input = bio.Biobuf{ .reader = &r.interface };
        while (input.rdline('\n') catch null) |line| {
            if (!try process(&checker, out, &misses, line[0 .. line.len - 1])) break;
            if (out.buffered().len > 0) try out.flush();
        }
    }
    try out.writeAll(misses.written());
    return 0;
}

test "compressed dictionary, affixes, ordinals and corrupt headers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var c = Checker{};
    try std.testing.expectError(error.BadDictionary, c.decode(arena.allocator(), "\x00\x01\x00\x00\x00\x01\x88\x00"));
    try c.decode(arena.allocator(), @embedFile("amspell"));
    try std.testing.expect(c.check("misspelled") != 0);
    try std.testing.expectEqualStrings("+mis+ed", c.affix[0..c.len]);
    try std.testing.expect(c.check("zzxxxyyy") == 0);
    try std.testing.expect(ordinal("11TH") and !ordinal("11st"));
}

test "verbose sprog keeps rejected dictionary hits and expanding substitutions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var checker = Checker{ .verbose = true };
    try checker.decode(arena.allocator(), @embedFile("amspell"));
    for ([_]Str{ "Calling", "Joy", "Changing", "phonogram", "cardiograms", "submitted" }, [_]Str{ "+l+ing+ing", "+y", "+ing-e+ing", "-ph+m", "-ph+m+s", "+sub+ed+t+ed" }) |word, affix| {
        try std.testing.expect(checker.check(word) != 0);
        try std.testing.expectEqualStrings(affix, checker.affix[0..checker.len]);
    }
}
