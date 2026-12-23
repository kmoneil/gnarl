//! What holds of any source gnarl reads, tried on source written from a
//! run of bytes: a function's explanation has the numbers its row has and
//! adds up to them, and every document of every mode parses back whole,
//! naming each function as gnarl named it, however it is spelled.
//!
//! `zig build test` tries the bytes kept here and some hundreds more from
//! a fixed seed. `zig build test-unit --fuzz` looks for others, as Zig's
//! fuzzer does: bytes that reach code no others have.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Writer = std.Io.Writer;

const diff = @import("diff.zig");
const explain = @import("explain.zig");
const fan = @import("fan.zig");
const formats = @import("formats.zig");
const measure = @import("measure.zig");
const Messages = @import("messages.zig").Messages;
const report = @import("report.zig");
const utf8 = @import("utf8.zig");

/// Zig source written as the bytes given choose, one choice a byte. It
/// parses, whatever they are, but means nothing: the names are declared
/// nowhere, and a jump may name a label that is not around it. Each
/// statement and function begins its own line.
const Written = struct {
    arena: Allocator,
    /// Those not read yet.
    choices: []const u8,
    text: std.ArrayList(u8) = .empty,

    /// 0 to `n` less one; 0 once the bytes run out, which every choice
    /// below ends or stays simple on.
    fn choose(s: *Written, n: usize) usize {
        if (s.choices.len == 0) return 0;
        defer s.choices = s.choices[1..];
        return s.choices[0] % n;
    }

    fn write(s: *Written, text: []const u8) Allocator.Error!void {
        try s.text.appendSlice(s.arena, text);
    }

    fn oneOf(s: *Written, texts: []const []const u8) Allocator.Error!void {
        try s.write(texts[s.choose(texts.len)]);
    }

    /// What is between the quotes of a string or a `@"name"`: what each
    /// format escapes, escapes of Zig's own, and any byte it takes there.
    fn quoted(s: *Written) Allocator.Error!void {
        // Never none: `@""` is no name.
        try s.write("n");
        const pieces = [_][]const u8{ "|", "`", "``", "'", "<", ">", "&", "&amp;", "]]>", ",", ";", " ", "\\\"", "\\\\", "\\t", "\\n", "\\x00", "\\xff", "\\u{1F600}", "\u{FFFE}", "\u{1F600}", "\u{85}", "\u{2028}", "\u{FEFF}", "é", "#2", "-->", "{s}", "%n", "=1+1" };
        while (s.choices.len > 0) {
            const piece = s.choose(pieces.len + 8);
            if (piece == 0) return;
            if (piece <= pieces.len) {
                try s.write(pieces[piece - 1]);
                continue;
            }
            const byte: u8 = @intCast(s.choose(256));
            const taken = byte >= ' ' and byte != '"' and byte != '\\' and byte != 0x7f;
            try s.text.append(s.arena, if (taken) byte else '?');
        }
    }

    fn name(s: *Written) Allocator.Error!void {
        if (s.choose(3) != 1) return s.oneOf(&.{ "f", "g", "deinit", "parse", "next" });
        try s.write("@\"");
        try s.quoted();
        try s.write("\"");
    }

    fn value(s: *Written, depth: usize) Allocator.Error!void {
        switch (if (depth > deepest) 0 else s.choose(13)) {
            0 => try s.write("x"),
            1 => try s.write("c"),
            2 => {
                try s.value(depth + 1);
                try s.oneOf(&.{ " and ", " or ", " + ", " | " });
                try s.value(depth + 1);
            },
            3 => {
                try s.write("(");
                try s.value(depth + 1);
                try s.oneOf(&.{ " == ", " < " });
                try s.value(depth + 1);
                try s.write(")");
            },
            4 => {
                try s.write("!(");
                try s.value(depth + 1);
                try s.write(")");
            },
            5 => {
                try s.write("(if (");
                try s.value(depth + 1);
                try s.write(") x else ");
                try s.value(depth + 1);
                try s.write(")");
            },
            6 => {
                try s.write("g(\"");
                try s.quoted();
                try s.write("\")");
            },
            7 => try s.write("(xs[x] orelse return)"),
            8 => {
                try s.write("(g() catch |e| ");
                try s.oneOf(&.{ "return e", "x", "switch (e) { error.A => 1, else => 2 }", "blk: { if (c) break :blk 1; break :blk 2; }" });
                try s.write(")");
            },
            9 => try s.write("(try g(x))"),
            10 => try s.write("(comptime @sizeOf(T))"),
            11 => {
                try s.write("(blk: {\n");
                try s.statements(depth + 1);
                try s.write("break :blk ");
                try s.value(depth + 1);
                try s.write(";\n})");
            },
            12 => try s.write("struct {\nfn in(p: u8) u8 {\nreturn if (p > 1) p else 0;\n}\n}.in(x)"),
            else => unreachable,
        }
    }

    fn block(s: *Written, depth: usize) Allocator.Error!void {
        try s.write("{\n");
        try s.statements(depth + 1);
        try s.write("}");
    }

    fn statements(s: *Written, depth: usize) Allocator.Error!void {
        while (s.choices.len > 0 and s.choose(5) != 0) {
            try s.statement(depth);
            try s.write("\n");
        }
    }

    fn label(s: *Written) Allocator.Error!void {
        try s.oneOf(&.{ "", "", "a: ", "b: " });
    }

    fn statement(s: *Written, depth: usize) Allocator.Error!void {
        // Past the deepest, what holds no other.
        switch (s.choose(if (depth > deepest) 6 else 20)) {
            0 => try s.write("g();"),
            1 => try s.oneOf(&.{ "return;", "break;", "continue;", "break :a;", "continue :b;", "return error.A;", "unreachable;" }),
            2 => {
                try s.write("x = ");
                try s.value(depth);
                try s.write(";");
            },
            3 => {
                try s.write("const y = ");
                try s.value(depth);
                try s.write(";");
            },
            4 => {
                try s.write("// ");
                try s.quoted();
            },
            5 => try s.write("\n"),
            6, 7, 8 => {
                try s.oneOf(&.{ "if (", "if (", "if (comptime " });
                try s.value(depth);
                try s.oneOf(&.{ ") ", ") |v| " });
                try s.block(depth);
                switch (s.choose(4)) {
                    1 => {
                        try s.write(" else ");
                        try s.block(depth);
                    },
                    2 => {
                        try s.write(" else if (c) ");
                        try s.block(depth);
                        try s.write(" else ");
                        try s.block(depth);
                    },
                    else => {},
                }
            },
            9, 10 => {
                try s.label();
                try s.oneOf(&.{ "for (xs) |x| ", "for (xs, 0..) |x, i| ", "inline for (.{ 1, 2 }) |x| ", "for (0..x) |_| " });
                try s.block(depth);
                if (s.choose(4) == 1) {
                    try s.write(" else ");
                    try s.block(depth);
                }
            },
            11 => {
                try s.label();
                try s.write("while (");
                try s.value(depth);
                try s.oneOf(&.{ ") ", ") : (x += 1) ", ") |v| " });
                try s.block(depth);
            },
            12, 13 => {
                try s.label();
                try s.write("switch (");
                try s.value(depth);
                try s.write(") {\n");
                for (0..s.choose(5)) |_| {
                    try s.oneOf(&.{ "1 => ", "2, 3 => |v| ", "4...6 => ", "inline 7, 8 => |v| ", ".a => " });
                    if (s.choose(3) == 1) try s.oneOf(&.{ "return", "g(x)", "continue :a 2" }) else try s.block(depth);
                    try s.write(",\n");
                }
                try s.write("else => {},\n}");
            },
            14 => {
                try s.oneOf(&.{ "a: ", "b: " });
                try s.block(depth);
            },
            15 => {
                try s.oneOf(&.{ "defer ", "errdefer ", "comptime ", "nosuspend " });
                try s.block(depth);
            },
            16 => {
                try s.write("const S = ");
                try s.container(depth + 1);
                try s.write(";");
            },
            17 => {
                try s.write("_ = \\\\");
                try s.quoted();
                try s.write("\n;");
            },
            18 => {
                try s.write("{");
                try s.value(depth);
                try s.write(" catch {};}");
            },
            19 => {
                try s.write("var ");
                try s.name();
                try s.oneOf(&.{ ": u8", ": *List(\nT,\n)", "" });
                try s.write(" = undefined;");
            },
            else => unreachable,
        }
    }

    fn function(s: *Written, depth: usize) Allocator.Error!void {
        if (s.choose(6) == 1) {
            try s.write("/// ");
            try s.quoted();
            try s.write("\n");
        }
        try s.oneOf(&.{ "fn ", "pub fn ", "export fn ", "inline fn " });
        try s.name();
        try s.write("(");
        for (0..s.choose(5)) |_| {
            try s.oneOf(&.{ "self: *Self, ", "gpa: Allocator, ", "comptime T: type, ", "x: anytype, ", "s: struct { a: u8,\nb: u8 }, ", "" });
            try s.name();
            try s.oneOf(&.{ ": u8, ", ": []const u8, ", ": *const fn (\nu8,\n) void, " });
        }
        try s.oneOf(&.{ ") void ", ") !void ", ") type " });
        try s.block(depth);
    }

    fn container(s: *Written, depth: usize) Allocator.Error!void {
        try s.oneOf(&.{ "struct {\n", "union(enum) {\n", "enum {\n" });
        while (s.choices.len > 0 and s.choose(3) != 0) {
            try s.function(depth);
            try s.write("\n");
        }
        try s.write("}");
    }

    fn file(s: *Written) Allocator.Error!void {
        while (s.choices.len > 0) {
            switch (s.choose(8)) {
                0, 1, 2, 3 => try s.function(0),
                4 => {
                    try s.write("test \"");
                    try s.quoted();
                    try s.write("\" ");
                    try s.block(0);
                },
                5 => {
                    try s.write("const ");
                    try s.name();
                    try s.write(" = ");
                    try s.container(0);
                    try s.write(";");
                },
                6 => {
                    try s.write("const m = @import(\"");
                    try s.quoted();
                    try s.oneOf(&.{ "\");", ".zig\");" });
                },
                7 => {
                    try s.oneOf(&.{ "test ", "test f " });
                    try s.block(0);
                },
                else => unreachable,
            }
            try s.write("\n");
        }
    }
};

/// How deep a statement may be: Zig's parser recurses, and so does what
/// writes them.
const deepest = 12;

/// Asserts all of it of the source `choices` write.
fn holds(choices: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var written: Written = .{ .arena = arena, .choices = choices };
    try written.file();
    const source = try arena.dupeSentinel(u8, written.text.items, 0);
    errdefer std.debug.print("in this source:\n{s}\n", .{source});
    try holdsOf(arena, source, choices);
}

/// Asserts all of it of `source`, `choices` picking the lines asked about.
fn holdsOf(arena: Allocator, source: [:0]u8, choices: []const u8) !void {
    // As main reads a file.
    utf8.mend(source);
    const tree = try Ast.parse(arena, source, .{});
    for (tree.errors) |e| {
        var said: Writer.Allocating = .init(arena);
        try tree.renderError(e, &said.writer);
        std.debug.print("line {d}: {s}\n", .{ tree.tokenLocation(0, e.token).line + 1, said.written() });
    }
    try std.testing.expectEqual(0, tree.errors.len);

    var rows: std.ArrayList(report.Row) = .empty;
    try measure.file(arena, arena, path, &tree, .normal, &rows);
    try explained(arena, &tree, rows.items);
    try ranged(arena, &tree, rows.items, choices);
    try reported(arena, rows.items);
    try compared(arena, &tree, rows.items);
    try coupled(arena, &tree);
}

const path = "a.zig";
const version = "0.0.0";

/// Explained by its line, each function has its row's numbers, which its
/// reasons add up to, and every document says so.
fn explained(arena: Allocator, tree: *const Ast, rows: []const report.Row) !void {
    const named = try arena.alloc([]const u8, rows.len);
    for (rows, named) |row, *n| n.* = try arena.print("{s}:{d}", .{ path, row.line });
    const explanations = try explanationsOf(arena, tree, named);
    try std.testing.expectEqual(rows.len, explanations.len);
    const names = try arena.alloc([]const u8, rows.len);
    for (rows, explanations, names) |row, e, *n| {
        try std.testing.expectEqualStrings(row.name, e.name);
        try explain.expectAgrees(row, e);
        n.* = e.name;
    }
    for (std.enums.values(report.Format)) |format| {
        var out: Writer.Allocating = .init(arena);
        try explain.write(&out.writer, format, explanations, .{ .version = version });
        try expectWhole(arena, format, out.written(), "explanations", names);
    }
}

/// A run of lines in each function: the two functions moving it out would
/// leave have its decisions between them, and every document is whole.
fn ranged(arena: Allocator, tree: *const Ast, rows: []const report.Row, choices: []const u8) !void {
    for (rows, 0..) |row, i| {
        const span = row.end_line - row.line + 1;
        const first = row.line + choices[i % choices.len] % span;
        const last = first + choices[(i + 1) % choices.len] % (row.end_line - first + 1);
        const explanations = try explanationsOf(arena, tree, &.{try arena.print("{s}:{d}-{d}", .{ path, first, last })});
        const e = explanations[0];
        const range = e.range.?;
        errdefer std.debug.print("lines {d}-{d} of {s}\n", .{ first, last, row.name });
        // Each counts 1 for itself.
        try std.testing.expectEqual(e.cyclomatic.value + 1, range.extracted.helper.cyclomatic + range.extracted.rest.cyclomatic);
        try std.testing.expect(range.depth <= range.cognitive and range.cognitive <= e.cognitive.value);
        try std.testing.expect(range.nesting <= e.nesting.value and range.lines <= e.lines.value);
        for (std.enums.values(report.Format)) |format| {
            var out: Writer.Allocating = .init(arena);
            try explain.write(&out.writer, format, explanations, .{ .version = version });
            try expectWhole(arena, format, out.written(), "explanations", &.{e.name});
        }
    }
}

fn explanationsOf(arena: Allocator, tree: *const Ast, named: []const []const u8) ![]const explain.Explanation {
    var search: explain.Search = try .init(arena, named);
    try search.file(arena, arena, path, tree, .normal, .defaults);
    var said: Messages = .{ .arena = arena, .echo = false };
    const found = try search.results(arena, &said);
    try std.testing.expect(found.all_found);
    return found.explanations;
}

fn reported(arena: Allocator, rows: []report.Row) !void {
    try report.rank(arena, rows, .defaults);
    const names = try arena.alloc([]const u8, rows.len);
    for (rows, names) |row, *n| n.* = row.name;
    const listed = try report.list(arena, rows, .{ .all = true });
    for (std.enums.values(report.Format)) |format| {
        var out: Writer.Allocating = .init(arena);
        try report.write(&out.writer, format, rows, listed, .{ .version = version, .files = 1, .classes = .defaults });
        try expectWhole(arena, format, out.written(), "functions", names);
    }
}

/// The file added whole, and against itself.
fn compared(arena: Allocator, tree: *const Ast, rows: []const report.Row) !void {
    var same: diff.Collected = .{};
    try diff.compareFile(arena, arena, path, tree, tree, .normal, .defaults, &same);
    try std.testing.expectEqual(0, same.touched.items.len);

    var added: diff.Collected = .{};
    try diff.compareFile(arena, arena, path, null, tree, .normal, .defaults, &added);
    const touched = try diff.pairMoves(arena, &added);
    try std.testing.expectEqual(rows.len, touched.len);
    diff.sort(touched);
    const names = try arena.alloc([]const u8, touched.len);
    for (touched, names) |t, *n| n.* = t.name;
    for (std.enums.values(report.Format)) |format| {
        var out: Writer.Allocating = .init(arena);
        try diff.write(&out.writer, format, touched, .{ .version = version, .ref = "HEAD", .files = 1, .classes = .defaults });
        try expectWhole(arena, format, out.written(), "functions", names);
    }
}

fn coupled(arena: Allocator, tree: *const Ast) !void {
    var files = [_]fan.File{try fan.of(arena, path, tree)};
    try fan.link(arena, &files);
    for (std.enums.values(report.Format)) |format| {
        var out: Writer.Allocating = .init(arena);
        try fan.write(&out.writer, format, &files, .{ .version = version });
        try expectWhole(arena, format, out.written(), "files", null);
    }
}

/// Asserts `text` is one whole document in `format`, whose list `key` has
/// an item for each of `names`, in order, by that name.
fn expectWhole(arena: Allocator, format: report.Format, text: []const u8, key: []const u8, names: ?[]const []const u8) !void {
    errdefer std.debug.print("the {t} of {s}:\n{s}\n", .{ format, key, text });
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    var got: std.ArrayList([]const u8) = .empty;
    switch (format) {
        .text => return,
        .md => return formats.expectWholeTables(text),
        .json => {
            const doc = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
            const items = doc.object.get(key).?.array.items;
            if (names != null) for (items) |item| try got.append(arena, item.object.get("name").?.string);
        },
        .xml => {
            const list = (try formats.readXml(arena, text)).child(key).?.children;
            if (names != null) for (list) |item| try got.append(arena, item.get("name").?);
        },
        .csv, .tsv => {
            const table = try formats.readDelimited(arena, if (format == .csv) .csv else .tsv, text);
            for (table) |row| try std.testing.expectEqual(table[0].len, row.len);
            if (names != null) try namesOf(arena, table, &got);
        },
    }
    const want = names orelse return;
    try std.testing.expectEqual(want.len, got.items.len);
    for (want, got.items) |w, g| try std.testing.expectEqualStrings(if (format == .xml) try inXml(arena, w) else w, g);
}

/// The name each run of rows of one line has: an explanation has a row for
/// each thing it says.
fn namesOf(arena: Allocator, table: []const []const []const u8, got: *std.ArrayList([]const u8)) !void {
    var name_column: usize = 0;
    var line_column: usize = 0;
    for (table[0], 0..) |title, i| {
        if (std.mem.eql(u8, title, "name")) name_column = i;
        if (std.mem.eql(u8, title, "line")) line_column = i;
    }
    var line: []const u8 = "";
    for (table[1..]) |row| {
        if (std.mem.eql(u8, row[line_column], line)) continue;
        line = row[line_column];
        try got.append(arena, row[name_column]);
    }
}

/// `name` as an xml document can hold it (formats.attr).
fn inXml(arena: Allocator, name: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, arena, name, "\u{FFFE}", "\u{FFFD}");
}

test "any source: each function's explanation adds up to its row, and every document is whole" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, smith: *std.testing.Smith) !void {
            var buffer: [512]u8 = undefined;
            const n = smith.slice(&buffer);
            if (n > 0) try holds(buffer[0..n]);
        }
    }.one, .{});
}

test "source from a fixed seed: each function's explanation adds up to its row, and every document is whole" {
    var random_state: std.Random.DefaultPrng = .init(91);
    const random = random_state.random();
    var buffer: [512]u8 = undefined;
    for (0..300) |i| {
        const choices = buffer[0..random.intRangeAtMost(usize, 1, buffer.len)];
        random.bytes(choices);
        errdefer std.debug.print("run {d}, from the bytes {x}\n", .{ i, choices });
        try holds(choices);
    }
}
