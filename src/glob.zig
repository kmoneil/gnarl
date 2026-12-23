//! Path globs, written with `/` and matched against a whole path.
//!
//! `*` matches any run of characters within one segment, `?` any one
//! character but a separator, and `**` any run at all, separators
//! included; `**/` also matches no directory, so `src/**/a.zig` names
//! `src/a.zig` too. Anything else matches itself. A path's separators may
//! be the platform's (`\` on Windows).

const std = @import("std");
const isSep = std.Io.Dir.path.isSep;

/// Whether `pattern` matches all of `path`.
pub fn match(pattern: []const u8, path: []const u8) bool {
    if (pattern.len == 0) return path.len == 0;
    if (std.mem.startsWith(u8, pattern, "**")) return anyDepth(pattern[2..], path);
    if (pattern[0] == '*') return withinSegment(pattern[1..], path);
    return path.len > 0 and matchesOne(pattern[0], path[0]) and match(pattern[1..], path[1..]);
}

/// Whether `rest`, after a `**`, matches what is left of `path` after any
/// run at all; `**/` also matches no directory.
fn anyDepth(rest: []const u8, path: []const u8) bool {
    if (rest.len > 0 and rest[0] == '/' and match(rest[1..], path)) return true;
    for (0..path.len + 1) |i| {
        if (match(rest, path[i..])) return true;
    }
    return false;
}

/// Whether `rest`, after a `*`, matches what is left of `path` after a
/// run within one segment.
fn withinSegment(rest: []const u8, path: []const u8) bool {
    for (0..path.len + 1) |i| {
        if (match(rest, path[i..])) return true;
        if (i < path.len and isSep(path[i])) break;
    }
    return false;
}

/// Whether the pattern byte `p` matches the path byte `c`: `?` any but a
/// separator, `/` any separator, anything else itself.
fn matchesOne(p: u8, c: u8) bool {
    return switch (p) {
        '?' => !isSep(c),
        '/' => isSep(c),
        else => p == c,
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
