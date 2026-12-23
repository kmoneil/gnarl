//! --diff REF: the functions a change touched, each with its numbers
//! before and after.
//!
//! The change is from the commit REF to the work tree, uncommitted edits
//! included; an untracked file git does not ignore counts as added. A
//! function is known by its path and qualified name, as the baseline
//! knows it, and it is touched when its own source differs: the text of
//! any function declared inside it is not its own. So a function that
//! only moved within its file is not touched, and an edit to a nested
//! function does not touch the one around it.
//!
//! A function that moved to another file would be removed from one and
//! added to the other, and a file split or renamed would bury the day's
//! real changes under them. So a removed and an added function are paired
//! (`pairMoves`): by name and own text as `moved`, kept apart from the
//! changes and out of the count of those over a critical limit; or, moved
//! and changed, by a name only they have, as the change it was, saying
//! where it came from.

const std = @import("std");
const Io = std.Io;
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;
const Writer = Io.Writer;

const baseline = @import("baseline.zig");
const children = @import("children.zig");
const formats = @import("formats.zig");
const Code = formats.Code;
const functions = @import("functions.zig");
const measure = @import("measure.zig");
const messages = @import("messages.zig");
const report = @import("report.zig");
const thresholds = @import("thresholds.zig");
const walk = @import("walk.zig");
const Class = thresholds.Class;
const Classes = thresholds.Classes;
const Metric = thresholds.Metric;
const Thresholds = thresholds.Thresholds;
const Trip = thresholds.Trip;

const metrics = std.enums.values(Metric);

/// What a change did to a function, in the order a diff lists them.
pub const Change = enum {
    /// A number went up and none down.
    worse,
    /// Some numbers went up and some down: often a refactor that moved
    /// the cost, as an extraction that made a function far simpler at the
    /// price of a parameter.
    mixed,
    added,
    /// Its text changed, its numbers did not.
    same,
    /// A number went down and none up.
    better,
    removed,
    /// Moved to another file, its text as it was.
    moved,
};

pub const Values = struct {
    cyclomatic: u32,
    cognitive: u32,
    lines: u32,
    nesting: u32,
    params: u32,
    params_weighted: u32,

    fn of(row: report.Row) Values {
        var v: Values = undefined;
        inline for (metrics) |m| @field(v, @tagName(m)) = @field(row, @tagName(m));
        return v;
    }

    fn get(v: Values, metric: Metric) u32 {
        return switch (metric) {
            inline else => |m| @field(v, @tagName(m)),
        };
    }
};

pub const Touched = struct {
    path: []const u8,
    /// Where it is now; for a removed function, where it was.
    line: u32,
    name: []const u8,
    kind: functions.Kind,
    class: Class,
    change: Change,
    /// Null for an added function.
    before: ?Values,
    /// Null for a removed function.
    after: ?Values,
    /// The limits its numbers after the change are over.
    trips: []const Trip,
    /// Whether, after the change, it is a flat dispatch, held to no
    /// cyclomatic limit.
    dispatch: bool = false,
    /// Where it was, when it came from another file: for a function
    /// `moved`, or one moved and changed. Null otherwise.
    from: ?Place = null,
};

pub const Place = struct { path: []const u8, line: u32 };

/// What `compareFile` gathers over a diff's files, for `pairMoves`.
pub const Collected = struct {
    touched: std.ArrayList(Touched) = .empty,
    /// A hash of each touched function's own text, in step with
    /// `touched`: what tells a function that moved from one that changed.
    owns: std.ArrayList(u64) = .empty,

    fn add(c: *Collected, arena: Allocator, t: Touched, own_text: []const u8) Allocator.Error!void {
        try c.touched.append(arena, t);
        try c.owns.append(arena, std.hash.Wyhash.hash(0, own_text));
    }
};

pub const File = struct {
    /// As gnarl prints it, relative to the current directory: `../a.zig`
    /// for one above it.
    path: []const u8,
    /// git's name for its bytes at the commit, to ask `Blobs` for; null
    /// for a file added.
    old: ?[]const u8,
    /// Whether the work tree has it no more.
    removed: bool = false,
};

/// The most of a file's bytes read: `Ast` offsets are 32-bit.
const max_blob_bytes = std.math.maxInt(u32);

const Git = struct { ok: bool, stdout: []const u8, stderr: []const u8 };

const Error = Allocator.Error || Io.Cancelable;

/// Runs git in the current directory. Null when there is no git to run.
fn git(arena: Allocator, io: Io, argv: []const []const u8) Error!?Git {
    const r = std.process.run(arena, io, .{ .argv = argv }) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return null,
    };
    const ok = switch (r.term) {
        .exited => |code| code == 0,
        else => false,
    };
    return .{ .ok = ok, .stdout = r.stdout, .stderr = r.stderr };
}

/// Whether `git rev-parse --is-inside-work-tree` answered yes. Inside a
/// repository's .git directory it exits 0 all the same and says `false`.
fn inWorkTree(answer: Git) bool {
    return answer.ok and std.mem.eql(u8, std.mem.trimEnd(u8, answer.stdout, "\r\n"), "true");
}

test "inWorkTree: yes is `true`, not the exit status alone" {
    try std.testing.expect(inWorkTree(.{ .ok = true, .stdout = "true\n", .stderr = "" }));
    try std.testing.expect(inWorkTree(.{ .ok = true, .stdout = "true\r\n", .stderr = "" }));
    try std.testing.expect(!inWorkTree(.{ .ok = true, .stdout = "false\n", .stderr = "" }));
    try std.testing.expect(!inWorkTree(.{ .ok = false, .stdout = "", .stderr = "fatal: not a git repository\n" }));
}

/// The .zig files the change from `ref` to the work tree touches under
/// `paths`, or in the whole work tree when there are none, sorted, as walk
/// would list them (no hidden or build-output paths, nothing `excludes`
/// leaves out). Null when git cannot say; why is said in `said`.
pub fn changedFiles(arena: Allocator, io: Io, ref: []const u8, paths: []const []const u8, excludes: walk.Excludes, said: *messages.Messages) Error!?[]const File {
    const inside = try git(arena, io, &.{ "git", "rev-parse", "--is-inside-work-tree" }) orelse {
        try said.fail("--diff", "git is not there to ask what changed", .{});
        return null;
    };
    if (!inWorkTree(inside)) {
        try said.fail("--diff", "the current directory is not in a git work tree", .{});
        return null;
    }
    const commit = (try git(arena, io, &.{ "git", "rev-parse", "--verify", "--quiet", try arena.print("{s}^{{commit}}", .{ref}) })).?;
    if (!commit.ok) {
        try said.fail(ref, "not a commit git knows here", .{});
        return null;
    }

    // Both lists are asked for from the top of the work tree, and the
    // current directory's place in it with them.
    const place = (try git(arena, io, &.{ "git", "rev-parse", "--show-prefix" })).?;
    var found: Found = .{ .arena = arena, .prefix = std.mem.trimEnd(u8, place.stdout, "\r\n"), .excludes = excludes.paths };
    const within: []const []const u8 = if (paths.len > 0) paths else &.{":/"};
    var argv: std.ArrayList([]const u8) = .empty;
    // `diff.relative` would have it leave out what is above.
    try argv.appendSlice(arena, &.{ "git", "-c", "diff.relative=false", "diff", "--raw", "--no-abbrev", "--no-renames", "-z", ref, "--" });
    try argv.appendSlice(arena, within);
    const changed = (try git(arena, io, argv.items)).?;
    if (!changed.ok) {
        try said.fail("--diff", "git diff: {s}", .{std.mem.trim(u8, changed.stderr, " \n")});
        return null;
    }
    try found.addChanges(changed.stdout);

    argv.clearRetainingCapacity();
    try argv.appendSlice(arena, &.{ "git", "ls-files", "--others", "--exclude-standard", "--full-name", "-z", "--" });
    try argv.appendSlice(arena, within);
    const untracked = (try git(arena, io, argv.items)).?;
    if (untracked.ok) {
        var new = std.mem.splitScalar(u8, untracked.stdout, 0);
        while (new.next()) |path| if (path.len > 0) {
            const name = try found.nameOf(path) orelse continue;
            if (!try isLink(io, name)) try found.files.append(arena, .{ .path = name, .old = null });
        };
    }
    try dropGlobbed(arena, &found.files, paths, excludes.globs);
    std.mem.sort(File, found.files.items, {}, byPath);
    return found.files.items;
}

/// The files git names, gathered as gnarl names them.
const Found = struct {
    arena: Allocator,
    /// The current directory from the top of the work tree, as git gives
    /// it: `a/b/`, or "" at the top.
    prefix: []const u8,
    excludes: []const []const u8,
    files: std.ArrayList(File) = .empty,

    /// Adds each file `git diff --raw -z` names: for each,
    /// `:<mode> <mode> <blob> <blob> <status>` and its path, each ended by
    /// a zero byte, the first of a pair being the commit's side. A
    /// symbolic link or a submodule is no file on its side, as the walk
    /// has it.
    fn addChanges(f: *Found, raw: []const u8) Allocator.Error!void {
        var it = std.mem.splitScalar(u8, raw, 0);
        while (it.next()) |entry| {
            var fields = std.mem.tokenizeAny(u8, entry, ": ");
            const was = isFile(fields.next() orelse continue);
            const is = isFile(fields.next() orelse continue);
            const blob = fields.next() orelse continue;
            const path = it.next() orelse return;
            if (!was and !is) continue;
            const name = try f.nameOf(path) orelse continue;
            try f.files.append(f.arena, .{ .path = name, .old = if (was) blob else null, .removed = !is });
        }
    }

    /// `path`, from the top of the work tree, as gnarl names it; null for
    /// one the diff leaves out.
    fn nameOf(f: *const Found, path: []const u8) Allocator.Error!?[]const u8 {
        const up, const below = fromPrefix(f.prefix, path);
        if (!std.mem.endsWith(u8, path, ".zig") or walk.skipped(below)) return null;
        var name: std.ArrayList(u8) = .empty;
        for (0..up) |_| try name.appendSlice(f.arena, "../");
        try name.appendSlice(f.arena, below);
        const clean = try std.Io.Dir.path.resolveAlloc(f.arena, &.{name.items});
        return if (walk.excluded(clean, f.excludes)) null else clean;
    }
};

/// Whether git's `mode` is a file's: 100644 or 100755, and not a link's
/// (120000), a submodule's (160000) or that of nothing there (000000).
fn isFile(mode: []const u8) bool {
    return std.mem.startsWith(u8, mode, "100");
}

fn isLink(io: Io, path: []const u8) Io.Cancelable!bool {
    const stat = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.Canceled => |e| return e,
        // Reading it says what is wrong.
        else => return false,
    };
    return stat.kind == .sym_link;
}

test "addChanges: files on the side they are files, by blob; links, submodules and what is left out are not" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var found: Found = .{ .arena = arena, .prefix = "", .excludes = &.{"out"} };
    try found.addChanges(":100644 100644 aa 00 M\x00edited.zig\x00" ++
        ":000000 100755 00 00 A\x00added.zig\x00" ++
        ":100644 000000 bb 00 D\x00gone.zig\x00" ++
        ":100644 120000 cc 00 T\x00now_a_link.zig\x00" ++
        ":120000 100644 dd 00 T\x00was_a_link.zig\x00" ++
        ":120000 120000 ee 00 M\x00link.zig\x00" ++
        ":160000 160000 ff 00 M\x00module.zig\x00" ++
        ":100644 100644 ab 00 M\x00two\nlines.zig\x00" ++
        ":100644 100644 ac 00 M\x00.hidden/a.zig\x00" ++
        ":100644 100644 ad 00 M\x00out/a.zig\x00" ++
        ":100644 100644 ae 00 M\x00notes.txt\x00");
    var got: std.ArrayList(u8) = .empty;
    for (found.files.items) |file| try got.print(arena, "{s} {?s}{s}\n", .{ file.path, file.old, if (file.removed) " removed" else "" });
    try std.testing.expectEqualStrings(
        \\edited.zig aa
        \\added.zig null
        \\gone.zig bb removed
        \\now_a_link.zig cc removed
        \\was_a_link.zig null
        \\two
        \\lines.zig ab
        \\
    , got.items);
}

/// The way from the directory `prefix` to `path`, both from the top of the
/// work tree: how many directories up, and then what path down.
fn fromPrefix(prefix: []const u8, path: []const u8) struct { usize, []const u8 } {
    var shared: usize = 0;
    for (prefix, 0..) |byte, i| {
        if (i == path.len or path[i] != byte) break;
        if (byte == '/') shared = i + 1;
    }
    return .{ std.mem.countScalar(u8, prefix[shared..], '/'), path[shared..] };
}

test "fromPrefix: up to what both are in, and down" {
    for ([_]struct { []const u8, []const u8, usize, []const u8 }{
        .{ "", "a/b.zig", 0, "a/b.zig" },
        .{ "a/", "a/b.zig", 0, "b.zig" },
        .{ "a/", "top.zig", 1, "top.zig" },
        .{ "a/b/", "a/c/x.zig", 1, "c/x.zig" },
        .{ "a/b/", "x/y.zig", 2, "x/y.zig" },
        // A name that only begins alike.
        .{ "ab/", "abc.zig", 1, "abc.zig" },
        .{ "ab/", "a/x.zig", 1, "a/x.zig" },
    }) |case| {
        const up, const below = fromPrefix(case[0], case[1]);
        try std.testing.expectEqual(case[2], up);
        try std.testing.expectEqualStrings(case[3], below);
    }
}

/// Leaves out of `files` what one of `globs` covers below the path among
/// `paths` each was found under, as `walk.collect` does.
fn dropGlobbed(arena: Allocator, files: *std.ArrayList(File), paths: []const []const u8, globs: []const []const u8) Allocator.Error!void {
    if (globs.len == 0) return;
    const roots = try arena.alloc([]const u8, paths.len);
    for (paths, roots) |path, *root| root.* = try std.Io.Dir.path.resolveAlloc(arena, &.{path});
    var kept: usize = 0;
    for (files.items) |file| {
        if (walk.globbed(walk.rootOf(roots, file.path) orelse ".", file.path, globs)) continue;
        files.items[kept] = file;
        kept += 1;
    }
    files.shrinkRetainingCapacity(kept);
}

test "dropGlobbed: what a glob covers below the path named, not the path named" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Cleaned, as changedFiles cleans what git lists: `\` on Windows.
    const all = [_]File{
        .{ .path = try std.Io.Dir.path.resolveAlloc(arena, &.{"src/a.zig"}), .old = "aa" },
        .{ .path = try std.Io.Dir.path.resolveAlloc(arena, &.{"test/golden/f.zig"}), .old = "bb" },
    };
    var files: std.ArrayList(File) = .empty;
    try files.appendSlice(arena, &all);
    try dropGlobbed(arena, &files, &.{"."}, &.{"test/golden"});
    try std.testing.expectEqual(1, files.items.len);
    try std.testing.expectEqualStrings("aa", files.items[0].old.?);

    files.clearRetainingCapacity();
    try files.appendSlice(arena, &all);
    try dropGlobbed(arena, &files, &.{ ".", "test/golden" }, &.{"test/golden"});
    try std.testing.expectEqual(2, files.items.len);
}

fn byPath(_: void, a: File, b: File) bool {
    return std.mem.order(u8, a.path, b.path) == .lt;
}

/// What git keeps, asked for by name of one `git cat-file --batch`, which
/// is started by the first question and runs until `stop`: a git started
/// for each file is most of what a large diff costs. Holds its own
/// buffers, so it is not to be moved once asked.
pub const Blobs = struct {
    io: Io,
    /// Where git runs: the current directory, but for a test.
    cwd: std.process.Child.Cwd = .inherit,
    child: ?std.process.Child = null,
    asking: Io.File.Writer = undefined,
    answers: Io.File.Reader = undefined,
    asking_buffer: [128]u8 = undefined,
    answers_buffer: [4096]u8 = undefined,

    /// The blob `name`, ready to parse; null when git has none by that
    /// name, or gave no answer.
    pub fn read(b: *Blobs, arena: Allocator, name: []const u8) Error!?[:0]u8 {
        return b.ask(arena, name) catch |err| {
            // Nothing says how much of an answer is still to come, so the
            // next question is for a git of its own.
            const canceled = b.child != null and
                ((b.asking.err orelse error.Unexpected) == error.Canceled or (b.answers.err orelse error.Unexpected) == error.Canceled);
            b.stop();
            if (canceled) return error.Canceled;
            return switch (err) {
                error.OutOfMemory, error.Canceled => |e| e,
                else => null,
            };
        };
    }

    pub fn stop(b: *Blobs) void {
        if (b.child) |*child| child.kill(b.io);
        b.child = null;
    }

    fn ask(b: *Blobs, arena: Allocator, name: []const u8) !?[:0]u8 {
        if (b.child == null) try b.start();
        try b.asking.interface.print("{s}\n", .{name});
        try b.asking.interface.flush();
        const r = &b.answers.interface;
        // `<name> blob <bytes>`, the bytes and a newline; or
        // `<name> missing`.
        var words = std.mem.tokenizeAny(u8, try r.takeDelimiterInclusive('\n'), " \n");
        _ = words.next();
        const kind = words.next() orelse return error.NoAnswer;
        if (std.mem.eql(u8, kind, "missing")) return null;
        const size = try std.fmt.parseInt(u64, words.next() orelse return error.NoAnswer, 10);
        if (size > max_blob_bytes) return error.TooLarge;
        const source = try arena.allocSentinel(u8, @intCast(size), 0);
        try r.readSliceAll(source);
        if (try r.takeByte() != '\n') return error.NoAnswer;
        return source;
    }

    fn start(b: *Blobs) !void {
        const child = try std.process.spawn(b.io, .{
            .argv = &.{ "git", "cat-file", "--batch" },
            .cwd = b.cwd,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        b.asking = .initStreaming(child.stdin.?, b.io, &b.asking_buffer);
        b.answers = .initStreaming(child.stdout.?, b.io, &b.answers_buffer);
        b.child = child;
    }
};

test "Blobs: each by its name, whatever its size; one git has not, and the next all the same" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try walk.needGit(arena, io);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const long = @as([9000]u8, @splat('x')) ++ "\n";
    const texts = [_][]const u8{ "", "one\n", long, "no newline", "missing\n" };
    _ = try std.process.run(arena, io, .{ .argv = &.{ "git", "init", "-q" }, .cwd = .{ .dir = tmp.dir } });
    var names: [texts.len][]const u8 = undefined;
    for (texts, &names) |data, *name| {
        try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = data });
        const r = try std.process.run(arena, io, .{ .argv = &.{ "git", "hash-object", "-w", "--no-filters", "f" }, .cwd = .{ .dir = tmp.dir } });
        name.* = std.mem.trimEnd(u8, r.stdout, "\r\n");
    }

    var blobs: Blobs = .{ .io = io, .cwd = .{ .dir = tmp.dir } };
    defer blobs.stop();
    for (0..2) |_| {
        for (names, texts) |name, text| {
            try std.testing.expectEqualStrings(text, (try blobs.read(arena, name)).?);
            try std.testing.expectEqual(null, try blobs.read(arena, "1111111111111111111111111111111111111111"));
        }
        // One git was started for them all; stopped, another is.
        const child = blobs.child.?.id;
        _ = try blobs.read(arena, names[1]);
        try std.testing.expectEqual(child, blobs.child.?.id);
        blobs.stop();
    }

    // With no repository to ask of, there is no answer.
    var nowhere: Blobs = .{ .io = io, .cwd = .{ .path = "/" } };
    defer nowhere.stop();
    try std.testing.expectEqual(null, try nowhere.read(arena, names[1]));
}

/// One side of a file: its functions' rows, keys and own text.
const Side = struct {
    rows: []const report.Row = &.{},
    keys: []const []const u8 = &.{},
    texts: []const []const u8 = &.{},
};

fn side(arena: Allocator, scratch: Allocator, path: []const u8, tree: *const Ast, file_class: Class) Allocator.Error!Side {
    var rows: std.ArrayList(report.Row) = .empty;
    try measure.file(arena, scratch, path, tree, file_class, &rows);
    // Only the rows outlive the file; the keys and texts are compared and
    // dropped.
    const listed = try functions.list(scratch, tree);
    const texts = try scratch.alloc([]const u8, listed.len);
    for (listed, texts) |function, *text| text.* = try ownText(scratch, scratch, tree, function.node);
    return .{ .rows = rows.items, .keys = try baseline.keys(scratch, rows.items), .texts = texts };
}

/// The source of `function` without the functions declared inside it, each
/// line ending as `\n`: git keeps a file with those, and may write it out
/// to the work tree with `\r\n` (`core.autocrlf`).
fn ownText(arena: Allocator, scratch: Allocator, tree: *const Ast, function: Ast.Node.Index) Allocator.Error![]const u8 {
    var cuts: std.ArrayList([2]u32) = .empty;
    var stack: std.ArrayList(Ast.Node.Index) = .empty;
    try children.append(scratch, tree, function, &stack);
    while (stack.pop()) |node| switch (tree.nodeTag(node)) {
        .fn_decl, .test_decl => {
            const last = tree.lastToken(node);
            try cuts.append(scratch, .{ tree.tokenStart(tree.firstToken(node)), tree.tokenStart(last) + @as(u32, @intCast(tree.tokenSlice(last).len)) });
        },
        else => try children.append(scratch, tree, node, &stack),
    };
    std.mem.sort([2]u32, cuts.items, {}, cutBefore);
    const last = tree.lastToken(function);
    const end = tree.tokenStart(last) + tree.tokenSlice(last).len;
    var pos: usize = tree.tokenStart(tree.firstToken(function));
    var out: std.ArrayList(u8) = .empty;
    for (cuts.items) |cut| {
        try appendLines(arena, &out, tree.source[pos..cut[0]]);
        pos = cut[1];
    }
    try appendLines(arena, &out, tree.source[pos..end]);
    return out.items;
}

/// Appends `text` to `out`, each `\r\n` in it as `\n`.
fn appendLines(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    var rest = text;
    while (std.mem.find(u8, rest, "\r\n")) |i| {
        try out.appendSlice(arena, rest[0..i]);
        rest = rest[i + 1 ..];
    }
    try out.appendSlice(arena, rest);
}

fn cutBefore(_: void, a: [2]u32, b: [2]u32) bool {
    return a[0] < b[0];
}

/// Appends to `out` what the change did to the functions of one file:
/// `before` is the file at the commit, `after` in the work tree, either
/// null when the file is not there.
pub fn compareFile(
    arena: Allocator,
    scratch: Allocator,
    path: []const u8,
    before: ?*const Ast,
    after: ?*const Ast,
    /// The file's; each function is held to its own, as
    /// `Class.forFunction` gives it.
    file_class: Class,
    classes: thresholds.Classes,
    out: *Collected,
) Allocator.Error!void {
    const old: Side = if (before) |t| try side(arena, scratch, path, t, file_class) else .{};
    const new: Side = if (after) |t| try side(arena, scratch, path, t, file_class) else .{};
    var index: std.StringHashMapUnmanaged(usize) = .empty;
    for (old.keys, 0..) |key, i| try index.put(scratch, key, i);
    const matched = try scratch.alloc(bool, old.rows.len);
    @memset(matched, false);

    for (new.rows, new.keys, new.texts) |row, key, text| {
        const now = Values.of(row);
        var change: Change = .added;
        var was: ?Values = null;
        if (index.get(key)) |i| {
            matched[i] = true;
            if (std.mem.eql(u8, text, old.texts[i])) continue;
            was = Values.of(old.rows[i]);
            change = compare(was.?, now);
        }
        var values: std.EnumArray(Metric, u32) = .initUndefined();
        for (metrics) |m| values.set(m, now.get(m));
        const judged = classes.get(row.class).judge(values);
        try out.add(arena, .{ .path = path, .line = row.line, .name = row.name, .kind = row.kind, .class = row.class, .change = change, .before = was, .after = now, .trips = try arena.dupe(Trip, judged.trips()), .dispatch = judged.dispatch }, text);
    }
    for (old.rows, old.texts, matched) |row, text, m| if (!m) {
        try out.add(arena, .{ .path = path, .line = row.line, .name = row.name, .kind = row.kind, .class = row.class, .change = .removed, .before = Values.of(row), .after = null, .trips = &.{} }, text);
    };
}

/// Pairs each removed function with an added one that is the same
/// function in another file, and returns what is left, in `collected`'s
/// own list. First by name and own text: `moved`. Then, of those left, by
/// a name only one removed and one added function have: moved and
/// changed, compared as any change is. The two of a pair are always in
/// different files: in one file a name is never both removed and added,
/// since a function there is known by its name and its place among those
/// of that name.
pub fn pairMoves(arena: Allocator, collected: *Collected) Allocator.Error![]Touched {
    const all = collected.touched.items;
    const gone = try arena.alloc(bool, all.len);
    @memset(gone, false);
    try pairByText(arena, all, collected.owns.items, gone);
    try pairByName(arena, all, gone);
    var kept: usize = 0;
    for (all, gone) |t, g| if (!g) {
        all[kept] = t;
        kept += 1;
    };
    return all[0..kept];
}

/// Pairs a removed and an added function of the same name and own text:
/// the added one becomes `moved`, and the removed one goes.
fn pairByText(arena: Allocator, all: []Touched, owns: []const u64, gone: []bool) Allocator.Error!void {
    // The added functions by name and text, each key's in order.
    var added: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty;
    for (all, owns, 0..) |t, own, i| if (t.change == .added) {
        const entry = try added.getOrPut(arena, try textKey(arena, t.name, own));
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(arena, i);
    };
    for (all, owns, 0..) |r, own, i| if (r.change == .removed) {
        const candidates = added.getPtr(try textKey(arena, r.name, own)) orelse continue;
        if (candidates.items.len == 0) continue;
        const a = candidates.orderedRemove(0);
        gone[i] = true;
        all[a].change = .moved;
        all[a].before = r.before;
        all[a].from = .{ .path = r.path, .line = r.line };
    };
}

fn textKey(arena: Allocator, name: []const u8, own: u64) Allocator.Error![]const u8 {
    return arena.print("{s}\x00{x}", .{ name, own });
}

/// Which function of those a name is looked up among has it: one, or
/// more than one.
const Holder = union(enum) { one: usize, many };

/// Pairs a removed and an added function by a name none of the others
/// left has: the added one is compared with the removed, and says where
/// it came from.
fn pairByName(arena: Allocator, all: []Touched, gone: []bool) Allocator.Error!void {
    var removed: std.StringHashMapUnmanaged(Holder) = .empty;
    var added: std.StringHashMapUnmanaged(Holder) = .empty;
    for (all, gone, 0..) |t, g, i| {
        if (g) continue;
        const names = switch (t.change) {
            .removed => &removed,
            .added => &added,
            else => continue,
        };
        const entry = try names.getOrPut(arena, t.name);
        entry.value_ptr.* = if (entry.found_existing) .many else .{ .one = i };
    }
    var it = removed.iterator();
    while (it.next()) |entry| {
        const r = switch (entry.value_ptr.*) {
            .one => |i| i,
            .many => continue,
        };
        const a = switch (added.get(entry.key_ptr.*) orelse continue) {
            .one => |i| i,
            .many => continue,
        };
        gone[r] = true;
        all[a].change = compare(all[r].before.?, all[a].after.?);
        all[a].before = all[r].before;
        all[a].from = .{ .path = all[r].path, .line = all[r].line };
    }
}

/// What makes one touched function worse than another: its critical and
/// warning trips after, then how much each metric rose.
fn severity(t: Touched) [2 + metrics.len]i64 {
    var out: [2 + metrics.len]i64 = @splat(0);
    for (t.trips) |trip| out[if (trip.level == .critical) 0 else 1] += 1;
    for (metrics, 0..) |m, i| {
        const now: i64 = if (t.after) |v| v.get(m) else 0;
        const was: i64 = if (t.before) |v| v.get(m) else 0;
        out[2 + i] = now - was;
    }
    return out;
}

fn compare(was: Values, now: Values) Change {
    var up = false;
    var down = false;
    for (metrics) |m| {
        if (now.get(m) > was.get(m)) up = true;
        if (now.get(m) < was.get(m)) down = true;
    }
    if (up and down) return .mixed;
    return if (up) .worse else if (down) .better else .same;
}

/// Worse first, then mixed, added, the same, better and removed. Within
/// worse, mixed and added, the worst first: the most critical limits passed, then the
/// most warnings, then the most each number rose (from nothing, for an
/// added function), cyclomatic first. Then by place.
pub fn sort(touched: []Touched) void {
    std.mem.sort(Touched, touched, {}, listedBefore);
}

fn listedBefore(_: void, a: Touched, b: Touched) bool {
    if (a.change != b.change) return @backingInt(a.change) < @backingInt(b.change);
    if (a.change == .worse or a.change == .mixed or a.change == .added) {
        for (severity(a), severity(b)) |x, y| {
            if (x != y) return x > y;
        }
    }
    return switch (std.mem.order(u8, a.path, b.path)) {
        .lt => true,
        .gt => false,
        .eq => a.line < b.line,
    };
}

/// What to do next, after a diff's counts: the --explain for the worst of
/// those that got worse, or with none, of the mixed; or that nothing got
/// worse. `touched` is sorted, so the first is that worst.
/// How many of `touched`, as they are now, are over a critical limit. A
/// function that only moved is not counted: its numbers are what they
/// were.
pub fn countCritical(touched: []const Touched) usize {
    var n: usize = 0;
    for (touched) |t| {
        if (t.change == .moved) continue;
        for (t.trips) |trip| if (trip.level == .critical) {
            n += 1;
            break;
        };
    }
    return n;
}

/// Whether the change leaves any function it touched over a critical
/// limit, so the loop's last step needs no --check of its own.
fn writeCritical(w: *Writer, n: usize) Writer.Error!void {
    if (n == 0) return w.writeAll("None of them is over a critical limit now.");
    try w.print("{d} of them {s} over a critical limit now.", .{ n, if (n == 1) "is" else "are" });
}

fn writeNext(w: *Writer, touched: []const Touched, n: Counts) Writer.Error!void {
    const first = touched[0];
    if (n.worse > 0) {
        try w.print("gnarl --explain {s}:{d} says why {s}, the worst of those that got worse, scores what it does now.", .{ first.path, first.line, first.name });
    } else if (n.mixed > 0) {
        try w.print("Nothing got only worse; of the mixed, some numbers up and some down, gnarl --explain {s}:{d} says why {s}, the worst, scores what it does now.", .{ first.path, first.line, first.name });
    } else try w.writeAll("Nothing got worse.");
}

pub const Counts = struct { worse: usize = 0, mixed: usize = 0, added: usize = 0, same: usize = 0, better: usize = 0, removed: usize = 0, moved: usize = 0 };

fn count(touched: []const Touched) Counts {
    var c: Counts = .{};
    for (touched) |t| switch (t.change) {
        inline else => |change| @field(c, @tagName(change)) += 1,
    };
    return c;
}

/// What a diff says besides its functions.
pub const Context = struct {
    version: []const u8,
    ref: []const u8,
    /// How many files the change touched.
    files: usize,
    classes: Classes,
    messages: []const messages.Message = &.{},
};

pub fn write(w: *Writer, format: report.Format, touched: []const Touched, c: Context) Writer.Error!void {
    switch (format) {
        .text => try writeTable(w, touched, c, .text),
        .md => try writeTable(w, touched, c, .md),
        .json => try writeJson(w, touched, c),
        .xml => try writeXml(w, touched, c),
        .csv => try writeDelimited(w, .csv, touched),
        .tsv => try writeDelimited(w, .tsv, touched),
    }
}

const headers = [_][]const u8{ "change", "cyclomatic", "cognitive", "lines", "nesting", "params", "weighted", "location", "function" };
/// Where `location` is in `headers`: after the change and each metric.
const location_column = 1 + metrics.len;
comptime {
    std.debug.assert(std.mem.eql(u8, headers[location_column], "location"));
}

/// A metric's cell: `12 -> 16!!` when it moved, the one number when it
/// did not or the function is added or removed, marked as the report marks
/// it.
fn cell(buffer: []u8, t: Touched, metric: Metric) []const u8 {
    var w: Writer = .fixed(buffer);
    const mark = if (metric == .cyclomatic and t.dispatch) " dispatch" else for (t.trips) |trip| {
        if (trip.metric == metric) break if (trip.level == .critical) "!!" else "!";
    } else "";
    if (t.before) |b| {
        if (t.after) |a| {
            if (b.get(metric) != a.get(metric)) {
                w.print("{d} -> {d}{s}", .{ b.get(metric), a.get(metric), mark }) catch unreachable;
            } else w.print("{d}{s}", .{ a.get(metric), mark }) catch unreachable;
        } else w.print("{d}", .{b.get(metric)}) catch unreachable;
    } else w.print("{d}{s}", .{ t.after.?.get(metric), mark }) catch unreachable;
    return w.buffered();
}

/// Each column's width: its header's, or its widest cell's.
fn widthsOf(touched: []const Touched) [headers.len]usize {
    var cells: [64]u8 = undefined;
    var widths: [headers.len]usize = undefined;
    for (headers, &widths) |h, *width| width.* = h.len;
    for (touched) |t| {
        widths[0] = @max(widths[0], @tagName(t.change).len);
        for (metrics, 1..) |m, i| widths[i] = @max(widths[i], cell(&cells, t, m).len);
        widths[location_column] = @max(widths[location_column], std.fmt.count("{s}:{d}", .{ t.path, t.line }));
    }
    return widths;
}

fn writeRowsText(w: *Writer, touched: []const Touched) Writer.Error!void {
    var cells: [64]u8 = undefined;
    const widths = widthsOf(touched);
    for (headers[0 .. headers.len - 1], widths[0 .. headers.len - 1]) |h, width| {
        try w.writeAll(h);
        try w.splatByteAll(' ', width - h.len + 2);
    }
    try w.writeAll("function\n");
    for (touched) |t| {
        try w.writeAll(@tagName(t.change));
        try w.splatByteAll(' ', widths[0] - @tagName(t.change).len + 2);
        for (metrics, 1..) |m, i| {
            const text = cell(&cells, t, m);
            try w.writeAll(text);
            try w.splatByteAll(' ', widths[i] - text.len + 2);
        }
        try w.print("{s}:{d}", .{ t.path, t.line });
        try w.splatByteAll(' ', widths[location_column] - std.fmt.count("{s}:{d}", .{ t.path, t.line }) + 2);
        try w.writeAll(t.name);
        if (t.from) |f| try w.print(" (moved from {s}:{d})", .{ f.path, f.line });
        try w.writeByte('\n');
    }
}

fn writeRowsMarkdown(w: *Writer, touched: []const Touched) Writer.Error!void {
    var cells: [64]u8 = undefined;
    try w.writeAll("|");
    for (headers) |h| try w.print(" {s} |", .{h});
    try w.writeAll("\n| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- | --- |\n");
    for (touched) |t| {
        try w.print("| {t} |", .{t.change});
        for (metrics) |m| try w.print(" {s} |", .{cell(&cells, t, m)});
        try w.print(" {f} | {f}", .{ Code{ .text = t.path, .line = t.line }, Code{ .text = t.name } });
        if (t.from) |f| try w.print(" (moved from {f})", .{Code{ .text = f.path, .line = f.line }});
        try w.writeAll(" |\n");
    }
}

fn writeTable(w: *Writer, touched: []const Touched, c: Context, kind: enum { text, md }) Writer.Error!void {
    if (touched.len > 0) {
        switch (kind) {
            .text => try writeRowsText(w, touched),
            .md => try writeRowsMarkdown(w, touched),
        }
        try w.writeByte('\n');
    }
    // Each line of the summary; in Markdown, each its own paragraph.
    const gap = if (kind == .md) "\n\n" else "\n";
    if (touched.len == 0) return w.print("No function touched since {s}.\n", .{c.ref});
    const n = count(touched);
    try w.print("{d} function{s} touched in {d} file{s} since {s}: {d} worse, {d} mixed, {d} added, {d} the same, {d} better, {d} removed, {d} moved.", .{
        touched.len, plural(touched.len), c.files, plural(c.files), c.ref, n.worse, n.mixed, n.added, n.same, n.better, n.removed, n.moved,
    });
    try w.writeAll(gap);
    try writeNext(w, touched, n);
    try w.writeAll(gap);
    try writeCritical(w, countCritical(touched));
    for (std.enums.values(Class)) |class| {
        for (touched) |t| {
            if (t.class == class) break;
        } else continue;
        try w.writeAll(gap);
        try report.writeThresholds(w, c.classes, class);
    }
    try w.writeByte('\n');
}

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

fn writeJson(w: *Writer, touched: []const Touched, c: Context) Writer.Error!void {
    try w.print("{{\"schema\":{d},\"gnarl\":", .{report.schema});
    try std.json.Stringify.value(c.version, .{}, w);
    try w.writeAll(",\"ref\":");
    try std.json.Stringify.value(c.ref, .{}, w);
    try w.print(",\"files\":{d},\"changes\":", .{c.files});
    try std.json.Stringify.value(count(touched), .{}, w);
    try w.print(",\"critical\":{d}", .{countCritical(touched)});
    try w.writeAll(",\"thresholds\":");
    try std.json.Stringify.value(c.classes, .{}, w);
    try messages.writeJson(w, c.messages);
    try w.writeAll(",\"functions\":[");
    for (touched, 0..) |t, i| {
        try w.writeAll(if (i == 0) "\n" else ",\n");
        try std.json.Stringify.value(t, .{}, w);
    }
    try w.writeAll(if (touched.len > 0) "\n]}\n" else "]}\n");
}

fn writeXml(w: *Writer, touched: []const Touched, c: Context) Writer.Error!void {
    try w.writeAll("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<gnarl");
    try formats.attrInt(w, "schema", report.schema);
    try formats.attr(w, "version", c.version);
    try formats.attr(w, "ref", c.ref);
    try formats.attrInt(w, "files", c.files);
    try formats.attrInt(w, "critical", countCritical(touched));
    try w.writeAll(">\n  <changes");
    const n = count(touched);
    inline for (comptime std.enums.values(Change)) |change| try formats.attrInt(w, @tagName(change), @field(n, @tagName(change)));
    try w.writeAll("/>\n");
    try report.writeThresholdsXml(w, c.classes);
    try messages.writeXml(w, c.messages);
    try w.writeAll("  <functions>\n");
    for (touched) |t| {
        try w.writeAll("    <function");
        try formats.attr(w, "path", t.path);
        try formats.attrInt(w, "line", t.line);
        try formats.attr(w, "name", t.name);
        try formats.attr(w, "kind", @tagName(t.kind));
        try formats.attr(w, "class", @tagName(t.class));
        try formats.attr(w, "change", @tagName(t.change));
        try formats.attrBool(w, "dispatch", t.dispatch);
        try w.writeAll(">\n");
        inline for (.{ "before", "after" }) |which| {
            if (@field(t, which)) |v| {
                try w.writeAll("      <" ++ which);
                inline for (metrics) |m| try formats.attrInt(w, @tagName(m), @field(v, @tagName(m)));
                try w.writeAll("/>\n");
            }
        }
        for (t.trips) |trip| {
            try w.writeAll("      <trip");
            try formats.attr(w, "metric", @tagName(trip.metric));
            try formats.attr(w, "level", @tagName(trip.level));
            try formats.attrInt(w, "limit", trip.limit);
            try w.writeAll("/>\n");
        }
        if (t.from) |f| {
            try w.writeAll("      <from");
            try formats.attr(w, "path", f.path);
            try formats.attrInt(w, "line", f.line);
            try w.writeAll("/>\n");
        }
        try w.writeAll("    </function>\n");
    }
    try w.writeAll("  </functions>\n</gnarl>\n");
}

pub const delimited_columns = [_][]const u8{
    "path",              "line",             "name",             "kind",            "class",                  "change",
    "cyclomatic_before", "cyclomatic_after", "cognitive_before", "cognitive_after", "lines_before",           "lines_after",
    "nesting_before",    "nesting_after",    "params_before",    "params_after",    "params_weighted_before", "params_weighted_after",
    "over",              "from",             "dispatch",
};

/// A header, then a row per function; a side the function does not have
/// is empty.
fn writeDelimited(w: *Writer, kind: formats.Delimited, touched: []const Touched) Writer.Error!void {
    try formats.header(w, kind, &delimited_columns);
    for (touched) |t| {
        try formats.field(w, kind, true, t.path);
        try formats.fieldInt(w, kind, false, t.line);
        try formats.field(w, kind, false, t.name);
        try formats.field(w, kind, false, @tagName(t.kind));
        try formats.field(w, kind, false, @tagName(t.class));
        try formats.field(w, kind, false, @tagName(t.change));
        for (metrics) |m| {
            inline for (.{ "before", "after" }) |which| {
                if (@field(t, which)) |v| try formats.fieldInt(w, kind, false, v.get(m)) else try formats.field(w, kind, false, "");
            }
        }
        try writeOverFrom(w, kind, t);
        try w.writeByte('\n');
    }
}

/// A row's last two fields: the limits it is over, as `metric:level:limit`
/// each, and where it came from, as `path:line`.
fn writeOverFrom(w: *Writer, kind: formats.Delimited, t: Touched) Writer.Error!void {
    try formats.fieldPrint(w, kind, false, "{f}", .{thresholds.TripList{ .trips = t.trips }});
    if (t.from) |f| {
        try formats.fieldPrint(w, kind, false, "{s}:{d}", .{ f.path, f.line });
    } else try formats.field(w, kind, false, "");
    try formats.field(w, kind, false, if (t.dispatch) "true" else "false");
}

fn parse(gpa: Allocator, source: [:0]const u8) !Ast {
    const tree = try Ast.parse(gpa, source, .{});
    if (tree.errors.len > 0) return error.ExampleDoesNotParse;
    return tree;
}

test "compareFile: worse, added, the same, better, removed; moved or nested-only is not touched" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var old = try parse(gpa,
        \\fn grows(c: bool) void {
        \\    if (c) {}
        \\}
        \\fn shrinks(c: bool) void {
        \\    if (c) {}
        \\    if (c) {}
        \\}
        \\fn comment() void {}
        \\fn moves() void {}
        \\fn outer() void {
        \\    const S = struct {
        \\        fn inner() void {}
        \\    };
        \\    _ = S;
        \\}
        \\fn dropped() void {}
        \\fn trades(c: bool) void {
        \\    if (c) {}
        \\    if (c) {}
        \\}
    );
    defer old.deinit(gpa);
    var new = try parse(gpa,
        \\fn grows(c: bool) void {
        \\    if (c) {}
        \\    if (c) {}
        \\}
        \\fn shrinks(c: bool) void {
        \\    if (c) {}
        \\}
        \\fn comment() void {
        \\    // now it says why
        \\}
        \\
        \\
        \\fn moves() void {}
        \\fn outer() void {
        \\    const S = struct {
        \\        fn inner(c: bool) void {
        \\            if (c) {}
        \\        }
        \\    };
        \\    _ = S;
        \\}
        \\fn fresh() void {}
        \\fn trades(c: bool, d: bool) void {
        \\    if (c and d) {}
        \\}
    );
    defer new.deinit(gpa);
    var collected: Collected = .{};
    try compareFile(arena, arena, "a.zig", &old, &new, .normal, Classes.defaults, &collected);
    const touched = try pairMoves(arena, &collected);
    sort(touched);
    var got: std.ArrayList(u8) = .empty;
    for (touched) |t| try got.print(arena, "{t} {s} {d}\n", .{ t.change, t.name, t.line });
    // moves only moved; outer only had a nested function change. Of the
    // two worse, inner rose in nesting too, so it is the worse. trades
    // took a parameter for a line: mixed.
    try std.testing.expectEqualStrings(
        \\worse outer.S.inner 16
        \\worse grows 1
        \\mixed trades 23
        \\added fresh 22
        \\same comment 8
        \\better shrinks 5
        \\removed dropped 16
        \\
    , got.items);
}

test "pairMoves: moved as it was, moved and changed, and what has no one partner" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // a.zig and b.zig are gone; c.zig is new.
    var a = try parse(gpa,
        \\fn travels() void {}
        \\fn grows(c: bool) void {
        \\    if (c) {}
        \\}
        \\fn init() void {}
        \\fn dropped() void {}
    );
    defer a.deinit(gpa);
    var b = try parse(gpa,
        \\fn init() void {}
    );
    defer b.deinit(gpa);
    var c = try parse(gpa,
        \\fn travels() void {}
        \\fn grows(c: bool) void {
        \\    if (c) {}
        \\    if (c) {}
        \\}
        \\fn init() void {
        \\    start();
        \\}
        \\fn fresh() void {}
    );
    defer c.deinit(gpa);
    var collected: Collected = .{};
    try compareFile(arena, arena, "a.zig", &a, null, .normal, Classes.defaults, &collected);
    try compareFile(arena, arena, "b.zig", &b, null, .normal, Classes.defaults, &collected);
    try compareFile(arena, arena, "c.zig", null, &c, .normal, Classes.defaults, &collected);
    const touched = try pairMoves(arena, &collected);
    sort(touched);
    var got: std.ArrayList(u8) = .empty;
    for (touched) |t| {
        try got.print(arena, "{t} {s}:{d} {s}", .{ t.change, t.path, t.line, t.name });
        if (t.from) |f| try got.print(arena, " from {s}:{d}", .{ f.path, f.line });
        try got.append(arena, '\n');
    }
    // travels has the same text: moved. grows changed, and no other
    // function of its name came or went: worse, from where it was. Two
    // init went and one came, so which it was is a guess: none is paired.
    try std.testing.expectEqualStrings(
        \\worse c.zig:2 grows from a.zig:2
        \\added c.zig:6 init
        \\added c.zig:9 fresh
        \\removed a.zig:5 init
        \\removed a.zig:6 dropped
        \\removed b.zig:1 init
        \\moved c.zig:1 travels from a.zig:1
        \\
    , got.items);
    // Moved as it was, it is not counted over a critical limit: its
    // numbers did not change.
    var moved = touched[touched.len - 1];
    moved.trips = &.{.{ .metric = .cyclomatic, .level = .critical, .limit = 15 }};
    try std.testing.expectEqual(0, countCritical(&.{moved}));
}

test "write: csv and tsv hold where a function moved from, however long the path" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deep: [1600]u8 = @splat('d');
    const long = &deep ++ "/a.zig";
    const now: Values = .{ .cyclomatic = 1, .cognitive = 0, .lines = 1, .nesting = 0, .params = 0, .params_weighted = 0 };
    const moved: Touched = .{ .path = "b.zig", .line = 1, .name = "f", .kind = .@"fn", .class = .normal, .change = .moved, .before = now, .after = now, .trips = &.{}, .dispatch = false, .from = .{ .path = long, .line = 17 } };
    for ([_]report.Format{ .csv, .tsv }) |format| {
        var out: Writer.Allocating = .init(arena);
        try write(&out.writer, format, &.{moved}, .{ .version = "0.0.0", .ref = "HEAD", .files = 2, .classes = .defaults, .messages = &.{} });
        const rows = try formats.readDelimited(arena, if (format == .csv) .csv else .tsv, out.written());
        try std.testing.expectEqualStrings(long ++ ":17", rows[1][19]);
    }
}

test "write: a name or path holding a | or a backtick keeps its Markdown row whole" {
    const now: Values = .{ .cyclomatic = 1, .cognitive = 0, .lines = 1, .nesting = 0, .params = 0, .params_weighted = 0 };
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try write(&out.writer, .md, &.{.{ .path = "a|b.zig", .line = 3, .name = "test \"a|`b`\"", .kind = .@"test", .class = .tests, .change = .same, .before = now, .after = now, .trips = &.{}, .from = .{ .path = "x|y.zig", .line = 1 } }}, .{ .version = "0.0.0", .ref = "HEAD", .files = 1, .classes = .defaults, .messages = &.{} });
    try formats.expectWholeTables(out.written());
    try std.testing.expect(std.mem.find(u8, out.written(), "| `a\\|b.zig:3` | ``test \"a\\|`b`\"`` (moved from `x\\|y.zig:1`) |\n") != null);
}

test "write: a flat dispatch's cyclomatic is marked dispatch, not ! or !!" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before: Values = .{ .cyclomatic = 13, .cognitive = 1, .lines = 14, .nesting = 1, .params = 1, .params_weighted = 1 };
    var after = before;
    after.cyclomatic = 14;
    const touched = [_]Touched{.{ .path = "a.zig", .line = 1, .name = "kind", .kind = .@"fn", .class = .normal, .change = .worse, .before = before, .after = after, .trips = &.{}, .dispatch = true }};
    const context: Context = .{ .version = "0.0.0", .ref = "main", .files = 1, .classes = .defaults };
    var text: Writer.Allocating = .init(arena);
    try write(&text.writer, .text, &touched, context);
    try std.testing.expect(std.mem.find(u8, text.written(), "\nworse   13 -> 14 dispatch  1 ") != null);
    try std.testing.expect(std.mem.find(u8, text.written(), "\nNone of them is over a critical limit now.\n") != null);
    var csv: Writer.Allocating = .init(arena);
    try write(&csv.writer, .csv, &touched, context);
    try std.testing.expect(std.mem.endsWith(u8, csv.written(), ",,,true\n"));
}

test "write: the table, and the summary saying when nothing got worse" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before: Values = .{ .cyclomatic = 12, .cognitive = 9, .lines = 40, .nesting = 3, .params = 2, .params_weighted = 2 };
    var after = before;
    after.cyclomatic = 16;
    const touched = [_]Touched{
        .{ .path = "a.zig", .line = 3, .name = "grows", .kind = .@"fn", .class = .normal, .change = .worse, .before = before, .after = after, .trips = &.{.{ .metric = .cyclomatic, .level = .critical, .limit = 15 }} },
        .{ .path = "b.zig", .line = 9, .name = "gone", .kind = .@"fn", .class = .normal, .change = .removed, .before = before, .after = null, .trips = &.{} },
    };
    const context: Context = .{ .version = "0.0.0", .ref = "main", .files = 2, .classes = .defaults };
    var out: Writer.Allocating = .init(arena);
    try write(&out.writer, .text, &touched, context);
    try std.testing.expectEqualStrings(
        \\change   cyclomatic  cognitive  lines  nesting  params  weighted  location  function
        \\worse    12 -> 16!!  9          40     3        2       2         a.zig:3   grows
        \\removed  12          9          40     3        2       2         b.zig:9   gone
        \\
        \\2 functions touched in 2 files since main: 1 worse, 0 mixed, 0 added, 0 the same, 0 better, 1 removed, 0 moved.
        \\gnarl --explain a.zig:3 says why grows, the worst of those that got worse, scores what it does now.
        \\1 of them is over a critical limit now.
        \\Thresholds for normal code (warning, critical): cyclomatic 10, 15; cognitive 15, 25; lines 50, 100; nesting 4; params 4.
        \\
    , out.written());

    var better: Writer.Allocating = .init(arena);
    try write(&better.writer, .text, touched[1..], context);
    try std.testing.expect(std.mem.find(u8, better.written(), "\nNothing got worse.\n") != null);

    // Simpler at the price of a parameter: mixed, and said so.
    var traded = after;
    traded.cyclomatic = 4;
    traded.params = 3;
    const mixed = [_]Touched{.{ .path = "a.zig", .line = 3, .name = "trades", .kind = .@"fn", .class = .normal, .change = .mixed, .before = before, .after = traded, .trips = &.{} }};
    var some: Writer.Allocating = .init(arena);
    try write(&some.writer, .text, &mixed, context);
    try std.testing.expect(std.mem.find(u8, some.written(), "\nmixed   12 -> 4 ") != null);
    try std.testing.expect(std.mem.find(u8, some.written(), ": 0 worse, 1 mixed, ") != null);
    try std.testing.expect(std.mem.find(u8, some.written(), "\nNothing got only worse; of the mixed, some numbers up and some down, gnarl --explain a.zig:3 says why trades, the worst, scores what it does now.\n") != null);

    var none: Writer.Allocating = .init(arena);
    try write(&none.writer, .md, &.{}, context);
    try std.testing.expectEqualStrings("No function touched since main.\n", none.written());

    // The others read back.
    var json: Writer.Allocating = .init(arena);
    try write(&json.writer, .json, &touched, context);
    const Doc = struct { schema: u32, gnarl: []const u8, ref: []const u8, files: usize, changes: Counts, critical: usize, thresholds: Classes, errors: []const std.json.Value, warnings: []const std.json.Value, notes: []const std.json.Value, functions: []const Touched };
    const doc = try std.json.parseFromSliceLeaky(Doc, arena, json.written(), .{});
    try std.testing.expectEqual(1, doc.changes.worse);
    try std.testing.expectEqual(1, doc.critical);
    try std.testing.expectEqual(16, doc.functions[0].after.?.cyclomatic);
    try std.testing.expectEqual(null, doc.functions[1].after);

    var xml: Writer.Allocating = .init(arena);
    try write(&xml.writer, .xml, &touched, context);
    const root = try formats.readXml(arena, xml.written());
    try std.testing.expectEqualStrings("main", root.get("ref").?);
    try std.testing.expectEqualStrings("16", root.child("functions").?.children[0].child("after").?.get("cyclomatic").?);

    var tsv: Writer.Allocating = .init(arena);
    try write(&tsv.writer, .tsv, &touched, context);
    const table = try formats.readDelimited(arena, .tsv, tsv.written());
    try std.testing.expectEqualStrings("12", table[1][6]);
    try std.testing.expectEqualStrings("16", table[1][7]);
    try std.testing.expectEqualStrings("", table[2][7]);
}
