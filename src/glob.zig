//! Path globs, written with `/` and matched against a whole path.
//!
//! `*` matches any run of characters within one segment, `?` any one
//! character but a separator, and `**` any run at all, separators
//! included; `**/` also matches no directory, so `src/**/a.zig` names
//! `src/a.zig` too. Anything else matches itself. A path's separators may
//! be the platform's (`\` on Windows).

const std = @import("std");
const isSep = std.Io.Dir.path.isSep;

const sequenceAt = @import("utf8.zig").sequenceAt;

/// The longest pattern `match` takes, in bytes.
pub const max_len = 4096;

/// Whether `pattern`, of at most `max_len` bytes, matches all of `path`.
///
/// Reads `path` once, keeping each place in `pattern` that what is read so
/// far could have come to, so it takes time in step with the one's length
/// times the other's, however many stars there are.
pub fn match(pattern: []const u8, path: []const u8) bool {
    std.debug.assert(pattern.len <= max_len);
    var buffers: [2][max_len / 64 + 1]u64 = undefined;
    const words = pattern.len / 64 + 1;
    var now: Places = .{ .pattern = pattern, .bits = buffers[0][0..words] };
    var next: Places = .{ .pattern = pattern, .bits = buffers[1][0..words] };
    now.clear();
    now.enter(0);
    var at: usize = 0;
    while (at < path.len) {
        const c = firstOf(path[at..]);
        next.clear();
        for (now.bits, 0..) |word, w| {
            var left = word;
            while (left != 0) : (left &= left - 1) next.read(w * 64 + @ctz(left), c);
        }
        std.mem.swap(Places, &now, &next);
        at += c.len;
    }
    return now.has(pattern.len);
}

/// The first character of `text`, or its first byte when that begins none.
fn firstOf(text: []const u8) []const u8 {
    return text[0 .. sequenceAt(text, 0) orelse 1];
}

/// A set of places in a pattern, each the start of a character, a `*` or a
/// `**` still to match, or its end.
const Places = struct {
    pattern: []const u8,
    bits: []u64,
    /// Every place from the last one entered up to here is in the set.
    entered: usize = 0,

    fn clear(p: *Places) void {
        @memset(p.bits, 0);
        p.entered = 0;
    }

    fn has(p: Places, i: usize) bool {
        return p.bits[i / 64] >> @intCast(i % 64) & 1 == 1;
    }

    fn add(p: *Places, i: usize) void {
        p.bits[i / 64] |= @as(u64, 1) << @intCast(i % 64);
    }

    /// Adds where the path's character `c`, read at the place `i`, leads.
    /// The places are read in order, so those they enter are in order too.
    fn read(p: *Places, i: usize, c: []const u8) void {
        const rest = p.pattern[i..];
        if (std.mem.startsWith(u8, rest, "**")) {
            p.add(i);
            // No more than the `/` of a `**/`: it can match no directory
            // only where it matches nothing.
            p.enter(i + 2);
        } else if (std.mem.startsWith(u8, rest, "*")) {
            if (isSep(c[0])) return;
            p.add(i);
            p.enter(i + 1);
        } else if (taken(rest, c)) |n| p.enter(i + n);
    }

    /// Adds the place `start`, come to with nothing of it matched yet, and
    /// those after it that are come to when each star matches nothing.
    fn enter(p: *Places, start: usize) void {
        if (start < p.entered) return;
        var i = start;
        while (true) {
            p.add(i);
            const rest = p.pattern[i..];
            if (std.mem.startsWith(u8, rest, "**/")) {
                p.add(i + 2);
                i += 3;
            } else if (std.mem.startsWith(u8, rest, "**")) {
                i += 2;
            } else if (std.mem.startsWith(u8, rest, "*")) {
                i += 1;
            } else break;
        }
        p.entered = i + 1;
    }
};

/// How many bytes at the start of `pattern`, which is at no star, match
/// the path's character `c`; null when they do not. `?` matches any but a
/// separator, `/` any separator, anything else itself.
fn taken(pattern: []const u8, c: []const u8) ?usize {
    if (pattern.len == 0) return null;
    return switch (pattern[0]) {
        '?' => if (isSep(c[0])) null else 1,
        '/' => if (isSep(c[0])) 1 else null,
        else => if (std.mem.startsWith(u8, pattern, c)) c.len else null,
    };
}

/// What to write for `pattern` when it is written as no path is, and so
/// matches none; null when a path could be. Paths are clean: none is empty
/// or ends with a separator, and none has an empty segment, a `.`, or a
/// `..` that a name before it undoes.
pub fn cleaned(arena: std.mem.Allocator, pattern: []const u8) std.mem.Allocator.Error!?[]const u8 {
    // An absolute path starts with one, and Windows's `\\server\share`
    // with two.
    const root = if (std.mem.startsWith(u8, pattern, "//")) 2 else @as(usize, @intFromBool(std.mem.startsWith(u8, pattern, "/")));
    var kept: std.ArrayList([]const u8) = .empty;
    var segments = std.mem.splitScalar(u8, pattern[root..], '/');
    while (segments.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".")) continue;
        const before = kept.last() orelse "..";
        const undone = std.mem.eql(u8, segment, "..") and !std.mem.eql(u8, before, "..") and std.mem.findAny(u8, before, "*?") == null;
        if (undone) kept.items.len -= 1 else try kept.append(arena, segment);
    }
    const clean = try std.mem.concat(arena, u8, &.{ pattern[0..root], try std.mem.join(arena, "/", kept.items) });
    return if (clean.len > 0 and std.mem.eql(u8, clean, pattern)) null else clean;
}

test "cleaned: what no path is written as, and what one is" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "", "" },
        .{ ".", "" },
        .{ "./", "" },
        .{ "src/", "src" },
        .{ "./src/**", "src/**" },
        .{ "src//a.zig", "src/a.zig" },
        .{ "src/./a.zig", "src/a.zig" },
        .{ "src/../test/a.zig", "test/a.zig" },
        .{ "src", null },
        .{ "src/**", null },
        .{ "**/a.zig", null },
        .{ ".hidden/a.zig", null },
        .{ "../lib/**", null },
        .{ "../../lib/a.zig", null },
        .{ "*/../a.zig", null },
        .{ "/tmp/**", null },
        .{ "/tmp//a.zig", "/tmp/a.zig" },
        .{ "//server/share/**", null },
        .{ "/", null },
    }) |case| {
        errdefer std.debug.print("\"{s}\"\n", .{case[0]});
        try std.testing.expectEqualDeep(case[1], try cleaned(arena_state.allocator(), case[0]));
    }
}

/// What `match` is to give, by the meaning of each star, trying every
/// length for each: the time it takes grows as the path's length to the
/// power of the stars.
const spelled_out = struct {
    fn whole(pattern: []const u8, path: []const u8) bool {
        if (pattern.len == 0) return path.len == 0;
        if (std.mem.startsWith(u8, pattern, "**")) return anyDepth(pattern[2..], path);
        if (pattern[0] == '*') return withinSegment(pattern[1..], path);
        if (path.len == 0) return false;
        const c = firstOf(path);
        const n = taken(pattern, c) orelse return false;
        return spelled_out.whole(pattern[n..], path[c.len..]);
    }

    fn anyDepth(rest: []const u8, path: []const u8) bool {
        if (rest.len > 0 and rest[0] == '/' and spelled_out.whole(rest[1..], path)) return true;
        var left = path;
        while (left.len > 0) : (left = left[firstOf(left).len..]) if (spelled_out.whole(rest, left)) return true;
        return spelled_out.whole(rest, left);
    }

    fn withinSegment(rest: []const u8, path: []const u8) bool {
        var left = path;
        while (left.len > 0 and !isSep(left[0])) : (left = left[firstOf(left).len..]) if (spelled_out.whole(rest, left)) return true;
        return spelled_out.whole(rest, left);
    }
};

fn expectSame(pattern: []const u8, path: []const u8) !void {
    errdefer std.debug.print("pattern \"{s}\", path \"{s}\"\n", .{ pattern, path });
    try std.testing.expectEqual(spelled_out.whole(pattern, path), match(pattern, path));
}

/// The `n`th text over `alphabet`, shortest first, written to `buffer`.
fn nthText(alphabet: []const u8, n: usize, buffer: []u8) []const u8 {
    var left = n;
    var len: usize = 0;
    while (left > 0) : (len += 1) {
        left -= 1;
        buffer[len] = alphabet[left % alphabet.len];
        left /= alphabet.len;
    }
    return buffer[0..len];
}

/// At most `most` of `from` at random, joined, written to `buffer`.
fn pieces(random: std.Random, from: []const []const u8, most: usize, buffer: []u8) []const u8 {
    var out: std.ArrayList(u8) = .initBuffer(buffer);
    for (0..random.intRangeAtMost(usize, 0, most)) |_| out.appendSliceAssumeCapacity(from[random.uintLessThan(usize, from.len)]);
    return out.items;
}

test "? is one character, however many bytes it takes" {
    try std.testing.expect(match("src/?.zig", "src/ü.zig"));
    try std.testing.expect(match("src/?.zig", "src/\u{1F600}.zig"));
    try std.testing.expect(!match("src/??.zig", "src/ü.zig"));
    try std.testing.expect(match("*ü?/ü*", "aüb/ü"));
    try std.testing.expect(!match("ü", "\u{fd}"));
    // A byte of no character is one of its own.
    try std.testing.expect(match("?.zig", "\xff.zig"));
}

test "match: as spelled out, for every short pattern and path, and for longer ones at random" {
    var pattern_buffer: [24]u8 = undefined;
    var path_buffer: [24]u8 = undefined;
    // Every pattern and path of up to 4 bytes: 1 + 4 + 16 + 64 + 256, and
    // 1 + 3 + 9 + 27 + 81.
    for (0..341) |p| for (0..121) |t| {
        try expectSame(nthText("a/*?", p, &pattern_buffer), nthText("ab/", t, &path_buffer));
    };
    var random_state: std.Random.DefaultPrng = .init(82);
    const random = random_state.random();
    var matched: usize = 0;
    for (0..40_000) |_| {
        const pattern = pieces(random, &.{ "a", "a", "ü", "/", "*", "**", "*", "?" }, 8, &pattern_buffer);
        const path = pieces(random, &.{ "a", "a", "ü", "b", "/" }, 12, &path_buffer);
        try expectSame(pattern, path);
        matched += @intFromBool(match(pattern, path));
    }
    // Enough of both for the comparison to mean something.
    try std.testing.expect(matched > 2_000 and matched < 38_000);
}

test "match: many stars take no longer, and a pattern may be as long as max_len" {
    const long = @as([240]u8, @splat('a'));
    // Spelled out, each of these is minutes.
    for ([_][]const u8{ "*a*a*a*a*a*a*a*a*b", "**a**a**a**a**a**a**b", "**/*a*a*a*a*a*a*b" }) |pattern| {
        try std.testing.expect(!match(pattern, &long));
        try std.testing.expect(match(pattern, long ++ "b"));
    }
    const stars = @as([max_len]u8, @splat('*'));
    try std.testing.expect(match(&stars, "src/" ++ long));
    const directories: [max_len / 4 * 4]u8 = @bitCast(@as([max_len / 4][4]u8, @splat("**/*".*)));
    try std.testing.expect(!match(&directories, &long ++ "/"));
}

test "a plain pattern matches only that path" {
    try std.testing.expect(match("build.zig", "build.zig"));
    try std.testing.expect(!match("build.zig", "src/build.zig"));
    try std.testing.expect(!match("src/scan.zig", "src/scan.zig.bak"));
    try std.testing.expect(!match("src", "src/a.zig"));
}

test "* stays within a segment; ? is one character" {
    try std.testing.expect(match("src/*.zig", "src/a.zig"));
    try std.testing.expect(!match("src/*.zig", "src/sub/a.zig"));
    try std.testing.expect(match("src/*_test.zig", "src/scan_test.zig"));
    try std.testing.expect(match("src/?.zig", "src/a.zig"));
    try std.testing.expect(!match("src/?.zig", "src/ab.zig"));
    try std.testing.expect(!match("src?a.zig", "src/a.zig"));
}

test "** crosses segments, and **/ may match none" {
    try std.testing.expect(match("test/**", "test/a.zig"));
    try std.testing.expect(match("test/**", "test/cases/deep/a.zig"));
    try std.testing.expect(match("src/**/a.zig", "src/a.zig"));
    try std.testing.expect(match("src/**/a.zig", "src/x/y/a.zig"));
    try std.testing.expect(!match("src/**/a.zig", "src/x/ba.zig"));
    try std.testing.expect(match("**/*_test.zig", "scan_test.zig"));
    try std.testing.expect(match("**/*_test.zig", "src/deep/scan_test.zig"));
    try std.testing.expect(!match("test/**", "tests/a.zig"));
}

test "the platform's separator in a path matches /" {
    const path = "src" ++ std.Io.Dir.path.sep_str ++ "a.zig";
    try std.testing.expect(match("src/a.zig", path));
    try std.testing.expect(match("src/*.zig", path));
    try std.testing.expect(match("**/a.zig", path));
}
