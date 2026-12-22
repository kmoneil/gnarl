//! Every metric of every function in one parsed file.

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;

const cognitive = @import("cognitive.zig");
const comptime_known = @import("comptime_known.zig");
const cyclomatic = @import("cyclomatic.zig");
const functions = @import("functions.zig");
const lines = @import("lines.zig");
const nesting = @import("nesting.zig");
const params = @import("params.zig");
const Row = @import("report.zig").Row;
const LineIndex = @import("select.zig").LineIndex;
const test_code = @import("test_code.zig");
const Class = @import("thresholds.zig").Class;

/// Appends a row for each function in `tree`, read from `path`, to `rows`,
/// in source order, each held to its class: `class`, the file's, or
/// `tests` for test code (test_code.zig). The rows and their names are
/// allocated with `arena` and the working memory with `scratch`; `path`
/// must outlive the rows.
pub fn file(arena: Allocator, scratch: Allocator, path: []const u8, tree: *const Ast, class: Class, rows: *std.ArrayList(Row)) Allocator.Error!void {
    const index = try LineIndex.init(scratch, tree.source);
    const listed = try functions.list(scratch, tree);
    var known: comptime_known.File = .{ .arena = scratch, .tree = tree };
    for (listed, try test_code.judge(scratch, tree, listed)) |function, reason| {
        const p = params.count(tree, function);
        const decided = try known.decided(function);
        try rows.append(arena, .{
            .path = path,
            .line = function.line,
            .end_line = index.ofToken(tree, tree.lastToken(function.node)).line,
            .column = function.column,
            .name = try arena.dupe(u8, function.name),
            .kind = function.kind,
            .class = .forFunction(class, reason != null),
            .cyclomatic = try cyclomatic.count(scratch, tree, function.node, decided),
            .cognitive = try cognitive.count(scratch, tree, function.node, decided),
            .lines = try lines.count(scratch, tree, function.node),
            .nesting = try nesting.depth(scratch, tree, function.node, decided),
            .params = p.count,
            .params_weighted = p.weighted,
        });
    }
}

/// The bytes asked for in all to measure `source`.
fn bytesFor(source: [:0]const u8) !usize {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tree = try Ast.parse(arena, source, .{});
    try std.testing.expectEqual(0, tree.errors.len);
    var counted: std.testing.FailingAllocator = .init(arena, .{});
    var rows: std.ArrayList(Row) = .empty;
    try file(arena, counted.allocator(), "a.zig", &tree, .normal, &rows);
    return counted.allocated_bytes;
}

/// Checks that a file of 400 of `each`, a line with `{d}` where its number
/// goes, between `head` and `tail`, takes no more than its share over one
/// of 200: twice, and some for the lists that grow by half.
fn expectInStep(head: []const u8, comptime each: []const u8, tail: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bytes: [2]usize = undefined;
    for (&bytes, [_]usize{ 200, 400 }) |*b, n| {
        var source: std.ArrayList(u8) = .empty;
        try source.appendSlice(arena, head);
        for (0..n) |i| try source.print(arena, each ++ "\n", .{i});
        try source.appendSlice(arena, tail);
        b.* = try bytesFor(try source.toOwnedSliceSentinel(arena, 0));
    }
    if (bytes[1] <= bytes[0] * 5 / 2) return;
    std.debug.print("200 take {d} bytes and 400 take {d}: {s}\n", .{ bytes[0], bytes[1], each });
    return error.TestUnexpectedResult;
}

test "the memory a file takes grows in step with it: functions that each read what is declared around them" {
    // The file's const; a name nothing declares; and a parameter of the
    // function around them.
    try expectInStep("const debug = true;\n", "fn f{d}(x: u8) void {{ if (debug) g(x); }}", "");
    try expectInStep("", "fn f{d}(x: u8) void {{ if (nowhere) g(x); }}", "");
    try expectInStep("fn outer(comptime n: u8) void {\n", "const S{d} = struct {{ fn f(x: u8) void {{ if (n > 1) g(x); }} }};", "}\n");
    // Structs that each declare and use the same name.
    try expectInStep("", "const S{d} = struct {{ const Self = @This(); fn f(s: Self) void {{ g(s); }} }};", "");
}
