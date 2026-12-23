//! The examples of README.md and docs/ are what gnarl prints: the command
//! of each `console` block is run, on the tree it is shown on, and every
//! line under it is one gnarl wrote. A line of `...` stands for any
//! number of lines left out, so what is left out is always marked.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const main = @import("main.zig");
const walk = @import("walk.zig");

/// The tree a command runs in.
const Tree = enum {
    /// tally.zig, as the walkthrough finds it.
    tally,
    /// The same committed, then cut as the walkthrough cuts it.
    cut,
    /// A project of four files.
    project,
    /// `tally` with a baseline, then a branch more in it.
    grown,
    /// `grown`, with one function the baseline has better, and a new one.
    raised,
    /// A function its baseline has, with a comment, now within its limits.
    dropped,
    /// `tally` with a baseline, judged by a release that counts otherwise.
    older,
    /// Two functions that release's baseline has otherwise.
    older_moved,

    fn needsGit(tree: Tree) bool {
        return tree == .cut;
    }
};

/// Each document with `console` blocks, and the tree of each, in order.
const documents = [_]struct { path: []const u8, trees: []const Tree }{
    .{ .path = "README.md", .trees = &.{ .tally, .tally, .tally, .cut, .project, .tally, .grown } },
    .{ .path = "docs/index.md", .trees = &.{ .tally, .tally } },
    .{ .path = "docs/walkthrough.md", .trees = &.{ .tally, .tally, .tally, .cut } },
    .{ .path = "docs/metrics.md", .trees = &.{.project} },
    .{ .path = "docs/ci.md", .trees = &.{ .tally, .grown, .raised, .dropped, .older, .older_moved } },
};

/// The release docs/ci.md shows as the one running, whichever runs.
const shown_version = "0.11.0";

test "each console example is what gnarl prints" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const git = if (walk.needGit(arena, io)) true else |err| if (err == error.SkipZigTest) false else return err;
    var wrong: usize = 0;
    for (documents) |document| {
        const examples = try blocks(arena, try read(arena, document.path), "console");
        errdefer std.debug.print("{s}: {d} console blocks, and a tree for {d}\n", .{ document.path, examples.len, document.trees.len });
        try std.testing.expectEqual(document.trees.len, examples.len);
        for (examples, document.trees) |example, tree| {
            if (tree.needsGit() and !git) continue;
            const command, const under = std.mem.cutScalar(u8, example.text, '\n') orelse .{ example.text, "" };
            const args = std.mem.cutPrefix(u8, command, "$ gnarl ") orelse return error.NoCommand;
            const printed = try run(arena, tree, args);
            if (shows(under, printed)) continue;
            wrong += 1;
            std.debug.print("{s}:{d}: gnarl {s} does not print what is shown; it prints:\n{s}\n", .{ document.path, example.line, args, printed });
        }
    }
    try std.testing.expectEqual(0, wrong);
}

test "every document with a console example is held to it" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try Io.Dir.cwd().openDir(io, "docs", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".md")) continue;
        const path = try std.mem.concat(arena, u8, &.{ "docs/", entry.name });
        const held = for (documents) |document| {
            if (std.mem.eql(u8, document.path, path)) break true;
        } else false;
        errdefer std.debug.print("{s} has console blocks and is not among the documents\n", .{path});
        if (!held) try std.testing.expectEqual(0, (try blocks(arena, try read(arena, path), "console")).len);
    }
}

test "the code the walkthrough shows is the code its numbers are of" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = try read(arena, "test/examples/tally.zig");
    const after = try read(arena, "test/examples/cut.zig");
    const readme = try blocks(arena, try read(arena, "README.md"), "zig");
    const walkthrough = try blocks(arena, try read(arena, "docs/walkthrough.md"), "zig");
    try std.testing.expectEqual(2, walkthrough.len);
    for ([_]struct { Block, []const u8 }{
        .{ readme[0], before },
        .{ walkthrough[0], before },
        .{ walkthrough[1], after },
    }) |pair| {
        // The file starts with its imports, which are not shown.
        const shown = try std.mem.concat(arena, u8, &.{ "...\n", pair[0].text });
        errdefer std.debug.print("line {d}: not the code in test/examples/:\n{s}\n", .{ pair[0].line, pair[0].text });
        try std.testing.expect(shows(shown, pair[1]));
    }
}

test "the speed is said in one place, and as it is said there wherever it is quoted" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const what = "Zig's standard library in ";
    var measured: ?[]const u8 = null;
    for ([_][]const u8{ "docs/usage.md", "README.md", "docs/index.md", "src/skill.md" }) |path| {
        var words = std.mem.tokenizeAny(u8, try read(arena, path), " \n");
        var line: std.ArrayList(u8) = .empty;
        while (words.next()) |word| try line.print(arena, "{s} ", .{word});
        const start = (std.mem.find(u8, line.items, what) orelse return error.NoSpeed) + what.len;
        const said = line.items[start .. std.mem.findPos(u8, line.items, start, " second") orelse return error.NoSpeed];
        errdefer std.debug.print("{s}: {s}\n", .{ path, said });
        try std.testing.expectEqualStrings(measured orelse said, said);
        measured = said;
    }
}

/// What gnarl prints when run with `args` in `tree`: what a terminal
/// shows, the report and then what is said on stderr.
fn run(arena: Allocator, tree: Tree, args: []const u8) ![]const u8 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try plant(arena, tmp.dir, tree);
    var argv: std.ArrayList([]const u8) = .empty;
    var words = std.mem.tokenizeScalar(u8, args, ' ');
    while (words.next()) |word| try argv.append(arena, word);
    const printed = try gnarl(arena, tmp.dir, argv.items);
    const text = switch (tree) {
        .older, .older_moved => try std.mem.replaceOwned(u8, arena, printed, @import("build_options").version, shown_version),
        else => printed,
    };
    // A path is shown as Linux and macOS write it.
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, text, '\\', '/');
    return text;
}

fn gnarl(arena: Allocator, dir: Io.Dir, argv: []const []const u8) ![]u8 {
    const result = try main.runGnarl(dir, argv);
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    return std.mem.concat(arena, u8, &.{ result.stdout, result.stderr });
}

/// Writes `tree` in `dir`.
fn plant(arena: Allocator, dir: Io.Dir, tree: Tree) !void {
    const before = try read(arena, "test/examples/tally.zig");
    switch (tree) {
        .tally => try write(dir, "tally.zig", before),
        .cut => {
            try write(dir, "tally.zig", before);
            try main.runGit(arena, dir, &.{ "init", "-q" });
            try main.commitAll(arena, dir);
            try write(dir, "tally.zig", try read(arena, "test/examples/cut.zig"));
        },
        .project => {
            try write(dir, "src/main.zig", "const std = @import(\"std\");\nconst Item = @import(\"item.zig\").Item;\nconst read = @import(\"read.zig\");\nconst tally = @import(\"tally.zig\");\n");
            try write(dir, "src/read.zig", "const std = @import(\"std\");\nconst Item = @import(\"item.zig\").Item;\n");
            try write(dir, "src/tally.zig", "const std = @import(\"std\");\nconst Item = @import(\"item.zig\").Item;\n");
            try write(dir, "src/item.zig", "pub const Item = struct { qty: u32, tags: []const []const u8 };\n");
        },
        .grown => {
            try plant(arena, dir, .tally);
            _ = try gnarl(arena, dir, &.{ "--update-baseline", "." });
            try write(dir, "tally.zig", try grown(arena, before));
        },
        .raised => {
            try write(dir, "tally.zig", before);
            try write(dir, "report.zig", try main.branchy(arena, "report", 19));
            _ = try gnarl(arena, dir, &.{ "--update-baseline", "." });
            try write(dir, "tally.zig", try grown(arena, before));
            try write(dir, "report.zig", try main.branchy(arena, "report", 17));
            try write(dir, "parse.zig", try std.mem.concat(arena, u8, &.{ &@as([39]u8, @splat('\n')), try main.branchy(arena, "parse", 15) }));
        },
        .dropped => {
            try write(dir, "src/wire.zig", "fn kind(code: u8) u8 {\n    return code & 7;\n}\n");
            // The entry docs/ci.md shows above the example.
            const entry = (try blocks(arena, try read(arena, "docs/ci.md"), ""))[0].text;
            try write(dir, "complexity.baseline", entry);
        },
        .older => {
            try plant(arena, dir, .tally);
            _ = try gnarl(arena, dir, &.{ "--update-baseline", "." });
            try write(dir, "complexity.zon", ".{ .gnarl = \"0.10.1\" }\n");
        },
        .older_moved => {
            const many = try std.mem.join(arena, "", &@as([14][]const u8, @splat("            if (c) {}\n")));
            try write(dir, "src/x.zig", try std.mem.concat(arena, u8, &.{ "fn walk(c: bool) void {\n    while (c) {\n        if (c) {\n", many, "        }\n    }\n}\n" }));
            try write(dir, "src/y.zig", try main.branchy(arena, "keys", 17));
            _ = try gnarl(arena, dir, &.{ "--update-baseline", "." });
            // As if that release had counted a level more in one, and the
            // other as it was then.
            const now = try dir.readFileAlloc(std.testing.io, "complexity.baseline", arena, .limited(1 << 20));
            try write(dir, "complexity.baseline", try std.mem.replaceOwned(u8, arena, now, "\t3\t1\t1\n", "\t4\t1\t1\n"));
            try write(dir, "src/y.zig", try main.branchy(arena, "keys", 7));
            try write(dir, "complexity.zon", ".{ .gnarl = \"0.10.1\" }\n");
        },
    }
}

/// `tally` with one more thing asked of `strict`: a branch, which costs 1.
fn grown(arena: Allocator, tally: []const u8) ![]const u8 {
    const out = try std.mem.replaceOwned(u8, arena, tally, "if (strict) {", "if (strict and wanted.len > 0) {");
    try std.testing.expect(!std.mem.eql(u8, tally, out));
    return out;
}

fn write(dir: Io.Dir, path: []const u8, data: []const u8) !void {
    const io = std.testing.io;
    if (std.Io.Dir.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
    try dir.writeFile(io, .{ .sub_path = path, .data = data });
}

fn read(arena: Allocator, path: []const u8) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(std.testing.io, path, arena, .limited(1 << 20));
}

const Block = struct {
    /// Where its first line is, from 1.
    line: usize,
    text: []const u8,
};

/// The fenced blocks of `document` marked `language`; "" for those that
/// are marked as none.
fn blocks(arena: Allocator, document: []const u8, language: []const u8) ![]const Block {
    var out: std.ArrayList(Block) = .empty;
    var lines = std.mem.splitScalar(u8, document, '\n');
    var number: usize = 0;
    var opened: ?struct { language: []const u8, line: usize, start: usize } = null;
    while (true) {
        const start = lines.index orelse break;
        const line = lines.next().?;
        number += 1;
        const mark = std.mem.cutPrefix(u8, line, "```") orelse continue;
        if (opened) |o| {
            if (std.mem.eql(u8, o.language, language)) try out.append(arena, .{ .line = o.line, .text = document[o.start..start] });
            opened = null;
        } else opened = .{ .language = mark, .line = number + 1, .start = lines.index orelse document.len };
    }
    return out.items;
}

/// Whether `printed` is what `shown` shows: the same lines, but that a
/// line of `...`, or a comment that starts so, stands for any number.
fn shows(shown: []const u8, printed: []const u8) bool {
    if (shown.len == 0) return printed.len == 0;
    const line, const rest = cutLine(shown);
    var left = printed;
    if (isLeftOut(line)) {
        while (!shows(rest, left)) : (_, left = cutLine(left)) if (left.len == 0) return false;
        return true;
    }
    if (printed.len == 0) return false;
    const got, left = cutLine(printed);
    return std.mem.eql(u8, got, line) and shows(rest, left);
}

/// The first line of `text`, and what is after it.
fn cutLine(text: []const u8) struct { []const u8, []const u8 } {
    return std.mem.cutScalar(u8, text, '\n') orelse .{ text, "" };
}

fn isLeftOut(line: []const u8) bool {
    const text = std.mem.trimStart(u8, line, " ");
    return std.mem.eql(u8, text, "...") or std.mem.startsWith(u8, text, "// ...");
}

test shows {
    const printed = "a\nb\nc\nd\n";
    for ([_][]const u8{ "a\nb\nc\nd\n", "...\nd\n", "a\n...\n", "a\n  ...\nd\n", "...\nb\n...\n", "a\nb\n...\nc\nd" }) |shown| {
        try std.testing.expect(shows(shown, printed));
    }
    // A line left out unmarked, at the start, in the middle or at the
    // end; one that is not there; and two the wrong way round.
    for ([_][]const u8{ "b\nc\nd\n", "a\nc\nd\n", "a\nb\nc\n", "a\nx\nc\nd\n", "...\nx\n...\n", "...\nc\nb\n...\n" }) |shown| {
        try std.testing.expect(!shows(shown, printed));
    }
}
