//! Naming functions on the command line, as --explain and --function do:
//! `path:line`, the line the report prints or any line inside the
//! function, or a name, whole or its end (`record` for `Validator.record`).

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;

const decimal = @import("decimal.zig");
const Row = @import("report.zig").Row;
const mended = @import("utf8.zig").mended;

pub const Selector = union(enum) {
    /// `path:line`: the function there, as the report prints it, or the
    /// innermost one around that line. `path:A-B`: the innermost one
    /// around lines A to B, and what those lines cost.
    at: At,
    /// A qualified name, or its last segments, mended as the names read
    /// from a source are.
    name: []const u8,

    pub const At = struct {
        path: []const u8,
        line: u32,
        /// The last line of a range, `path:A-B`; null for one line.
        last: ?u32 = null,

        /// What to say when no function is there.
        pub fn missing(at: At) []const u8 {
            return if (at.last == null) "no function at or around that line" else "no function holds all of those lines";
        }
    };

    pub fn parse(arena: Allocator, text: []const u8) Allocator.Error!Selector {
        const path = pathIn(text) orelse return .{ .name = try mended(arena, text) };
        const lines = lineOrRange(text[path.len + 1 ..]).?;
        return .{ .at = .{ .path = try std.Io.Dir.path.resolveAlloc(arena, &.{path}), .line = lines[0], .last = lines[1] } };
    }

    /// The path of `text` when it is a `path:line` or a `path:A-B`; null
    /// for a name.
    pub fn pathIn(text: []const u8) ?[]const u8 {
        const colon = std.mem.findScalarLast(u8, text, ':') orelse return null;
        return if (colon > 0 and lineOrRange(text[colon + 1 ..]) != null) text[0..colon] else null;
    }

    /// What is wrong with `text` when it is written as a `path:line` or a
    /// `path:A-B` and is neither; null for one that is, and for a name.
    pub fn mistake(text: []const u8) ?[]const u8 {
        const colon = std.mem.findScalarLast(u8, text, ':') orelse return null;
        const lines = text[colon + 1 ..];
        if (colon == 0 or lines.len == 0 or !std.ascii.isDigit(lines[0])) return null;
        if (std.mem.findNone(u8, lines, "0123456789-") != null or lineOrRange(lines) != null) return null;
        const dash = std.mem.findScalar(u8, lines, '-') orelse lines.len;
        for ([_][]const u8{ lines[0..dash], if (dash < lines.len) lines[dash + 1 ..] else "1" }) |number| {
            const n = decimal.parse(u32, number) catch |err| return switch (err) {
                error.Overflow => "no file has that many lines",
                error.InvalidCharacter => "a range of lines is written A-B, as 10-20",
            };
            if (n == 0) return "lines are counted from 1";
        }
        return "the range ends before it begins";
    }
};

/// `12` as line 12, `10-20` as lines 10 to 20; null for anything else.
fn lineOrRange(text: []const u8) ?struct { u32, ?u32 } {
    const dash = std.mem.findScalar(u8, text, '-');
    const first = decimal.parse(u32, if (dash) |d| text[0..d] else text) catch return null;
    if (first == 0) return null;
    const d = dash orelse return .{ first, null };
    const last = decimal.parse(u32, text[d + 1 ..]) catch return null;
    if (last < first) return null;
    return .{ first, last };
}

/// Where a function is: the line and column of its name, or of a test's
/// `test`, and the line of its closing brace.
pub const Place = struct { line: u32, column: u32, end_line: u32 };

/// Of the functions of one file, each offered with its place, the one a
/// `path:line` or `path:A-B` names: of those that hold all of its lines,
/// one that starts on the line named, as the report prints it, before one
/// around it; then the one of fewest lines; and of two on the same lines,
/// the one that starts later, which is the one inside.
pub const Nearest = struct {
    at: Selector.At,
    best: ?struct { index: usize, place: Place } = null,

    pub fn offer(n: *Nearest, index: usize, place: Place) void {
        if (place.line > n.at.line or place.end_line < n.at.last orelse n.at.line) return;
        if (n.best) |best| if (!n.nearer(place, best.place)) return;
        n.best = .{ .index = index, .place = place };
    }

    fn nearer(n: Nearest, a: Place, b: Place) bool {
        const a_starts = a.line == n.at.line;
        if (n.at.last == null and a_starts != (b.line == n.at.line)) return a_starts;
        const a_lines = a.end_line - a.line;
        const b_lines = b.end_line - b.line;
        if (a_lines != b_lines) return a_lines < b_lines;
        return a.line > b.line or (a.line == b.line and a.column > b.column);
    }
};

pub const NameMatch = enum { none, exact, tail };

/// Whether `name`, a qualified name, is `wanted`, or ends with it after a
/// `.`: `record` ends `Validator.record`, but not `rerecord`.
pub fn matchName(name: []const u8, wanted: []const u8) NameMatch {
    if (std.mem.eql(u8, name, wanted)) return .exact;
    if (name.len > wanted.len and std.mem.endsWith(u8, name, wanted) and name[name.len - wanted.len - 1] == '.') return .tail;
    return .none;
}

/// Which `rows` the selectors pick, as a flag per row, and the selectors
/// (by index) that pick none. A `path:line` picks the row `Nearest` finds;
/// a name picks every row of exactly that name, or else every row whose
/// name ends with it.
pub fn pick(arena: Allocator, rows: []const Row, selectors: []const Selector) Allocator.Error!struct { picked: []bool, unmatched: []const usize } {
    const picked = try arena.alloc(bool, rows.len);
    @memset(picked, false);
    var unmatched: std.ArrayList(usize) = .empty;
    for (selectors, 0..) |selector, s| {
        const any = switch (selector) {
            .at => |at| pickAround(rows, picked, at),
            .name => |name| pickNamed(rows, picked, name),
        };
        if (!any) try unmatched.append(arena, s);
    }
    return .{ .picked = picked, .unmatched = unmatched.items };
}

/// Flags the row `at` names, and says whether there was one.
fn pickAround(rows: []const Row, picked: []bool, at: Selector.At) bool {
    var nearest: Nearest = .{ .at = at };
    for (rows, 0..) |row, i| {
        if (std.mem.eql(u8, row.path, at.path)) nearest.offer(i, .{ .line = row.line, .column = row.column, .end_line = row.end_line });
    }
    const best = nearest.best orelse return false;
    picked[best.index] = true;
    return true;
}

/// Flags every row of exactly the name `name`, or else every row whose
/// name ends with it, and says whether there was one.
fn pickNamed(rows: []const Row, picked: []bool, name: []const u8) bool {
    const exact = for (rows) |row| {
        if (matchName(row.name, name) == .exact) break true;
    } else false;
    const wanted: NameMatch = if (exact) .exact else .tail;
    var any = false;
    for (rows, picked) |row, *p| if (matchName(row.name, name) == wanted) {
        p.* = true;
        any = true;
    };
    return any;
}

/// Line starts in a source, to turn a byte offset into a line and column.
pub const LineIndex = struct {
    starts: []const u32,

    pub fn init(arena: Allocator, source: []const u8) Allocator.Error!LineIndex {
        var starts: std.ArrayList(u32) = .empty;
        try starts.append(arena, 0);
        for (source, 0..) |c, i| if (c == '\n') try starts.append(arena, @intCast(i + 1));
        return .{ .starts = starts.items };
    }

    /// The line and column of `offset`, both from 1; the column counts
    /// bytes.
    pub fn at(index: LineIndex, offset: u32) struct { line: u32, column: u32 } {
        // The last line starting at or before `offset`.
        var lo: usize = 0;
        var hi: usize = index.starts.len;
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            if (index.starts[mid] <= offset) lo = mid else hi = mid;
        }
        return .{ .line = @intCast(lo + 1), .column = offset - index.starts[lo] + 1 };
    }

    pub fn ofToken(index: LineIndex, tree: *const Ast, token: Ast.TokenIndex) struct { line: u32, column: u32 } {
        const loc = index.at(tree.tokenStart(token));
        return .{ .line = loc.line, .column = loc.column };
    }
};

test "Selector: path:line, or a name" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const at = (try Selector.parse(arena, "./src/a.zig:12")).at;
    try std.testing.expectEqualStrings(try std.Io.Dir.path.resolveAlloc(arena, &.{"src/a.zig"}), at.path);
    try std.testing.expectEqual(12, at.line);
    try std.testing.expectEqualStrings("Validator.record", (try Selector.parse(arena, "Validator.record")).name);
    try std.testing.expectEqualStrings("a.zig:", (try Selector.parse(arena, "a.zig:")).name);
    try std.testing.expectEqualStrings("a.zig:x", (try Selector.parse(arena, "a.zig:x")).name);
    const range = (try Selector.parse(arena, "a.zig:10-20")).at;
    try std.testing.expectEqual(10, range.line);
    try std.testing.expectEqual(20, range.last.?);
    try std.testing.expectEqual(null, at.last);
    try std.testing.expectEqualStrings("a.zig:20-10", (try Selector.parse(arena, "a.zig:20-10")).name);
}

test "mistake: what is wrong with a line or a range, and nothing with a name" {
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "a.zig:0", "lines are counted from 1" },
        .{ "a.zig:0-4", "lines are counted from 1" },
        .{ "a.zig:3-1", "the range ends before it begins" },
        .{ "a.zig:3-0", "lines are counted from 1" },
        .{ "a.zig:99999999999", "no file has that many lines" },
        .{ "a.zig:1-99999999999", "no file has that many lines" },
        .{ "a.zig:3-", "a range of lines is written A-B, as 10-20" },
        .{ "a.zig:3-4-5", "a range of lines is written A-B, as 10-20" },
        .{ "a.zig:3", null },
        .{ "a.zig:3-4", null },
        .{ "a.zig:", null },
        .{ "a.zig:x", null },
        .{ "Validator.record", null },
        .{ "test \"at 10:0\"", null },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try std.testing.expectEqualDeep(case[1], Selector.mistake(case[0]));
    }
}

test "matchName: the whole name, or its end after a dot" {
    try std.testing.expectEqual(.exact, matchName("record", "record"));
    try std.testing.expectEqual(.tail, matchName("Validator.record", "record"));
    try std.testing.expectEqual(.tail, matchName("a.B.c", "B.c"));
    try std.testing.expectEqual(.none, matchName("rerecord", "record"));
    try std.testing.expectEqual(.none, matchName("Validator.record", "Validator"));
}

test "pick: by line, by a line inside, by name; a whole name hides the ends" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const row: Row = .{ .path = "a.zig", .line = 1, .end_line = 1, .column = 1, .name = "", .kind = .@"fn", .cyclomatic = 1, .cognitive = 0, .lines = 1, .nesting = 0, .params = 0, .params_weighted = 0 };
    var rows = [_]Row{ row, row, row, row };
    rows[0].name = "S";
    rows[0].end_line = 20;
    rows[1].name = "S.record";
    rows[1].line = 5;
    rows[1].end_line = 9;
    rows[2].name = "record";
    rows[2].line = 22;
    rows[2].end_line = 25;
    rows[3].name = "T.parse";
    rows[3].path = "b.zig";
    const selectors = [_]Selector{
        .{ .at = .{ .path = "a.zig", .line = 7 } },
        .{ .name = "parse" },
        .{ .name = "nope" },
        .{ .at = .{ .path = "a.zig", .line = 30 } },
    };
    const r = try pick(arena, &rows, &selectors);
    // Line 7 is inside S and S.record: the innermost, S.record.
    try std.testing.expectEqualSlices(bool, &.{ false, true, false, true }, r.picked);
    try std.testing.expectEqualSlices(usize, &.{ 2, 3 }, r.unmatched);

    const by_name = try pick(arena, &rows, &.{.{ .name = "record" }});
    try std.testing.expectEqualSlices(bool, &.{ false, false, true, false }, by_name.picked);
}
