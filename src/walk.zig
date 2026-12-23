//! Turns the path arguments into the list of files to read.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const glob = @import("glob.zig");
const messages = @import("messages.zig");

/// Appends what `arg`, relative to `base`, names to `files`: `arg` itself if
/// it is a file, whatever its extension, or every `.zig` file under it if it
/// is a directory, as `arg` joined with the path inside it. Hidden files
/// under it are not listed, and directories that are hidden or hold build
/// output or fetched packages are not walked into.
///
/// Each path is cleaned the way `std.fs.path.resolveAlloc` does it, on the
/// text alone: `.`, `..` and repeated separators collapse, and on Windows
/// every separator becomes `\`. So one file reached two ways, `gnarl .
/// src/a.zig`, is one string, and is read and reported once. The
/// appended paths are allocated with `arena`.
///
/// What `excludes` leaves out is not listed or walked into; see
/// `Excludes`.
///
/// In a git work tree, a directory's files are those git does not ignore,
/// as git itself says: tracked files, and untracked ones no ignore rule
/// covers, so scratch, vendored copies and generated code a repository
/// ignores are not read. A directory that is itself ignored is read whole,
/// since it was named on purpose, and so is a file named outright. Outside
/// a work tree, or with `options.git` off, every file is listed; and so it
/// is in one when git cannot say what it ignores, which is warned of.
///
/// A symbolic link found under a directory is not followed, to a file or a
/// directory: what it leads to is read where it is. One named outright is.
///
/// A directory that cannot be entered is said in `said`, as an error, and
/// the rest is listed. The error returned is one with `arg` itself.
pub fn collect(
    arena: Allocator,
    io: Io,
    base: Io.Dir,
    arg: []const u8,
    excludes: Excludes,
    files: *std.ArrayList([]const u8),
    said: *messages.Messages,
    options: Options,
) !void {
    const stat = try base.statFile(io, arg, .{});
    const root = try std.Io.Dir.path.resolveAlloc(arena, &.{arg});
    if (excluded(root, excludes.paths)) return;
    if (stat.kind != .directory) {
        try files.append(arena, root);
        return;
    }
    const c: Collecting = .{ .arena = arena, .io = io, .base = base, .arg = arg, .root = root, .excludes = excludes, .files = files, .said = said };
    if (!options.git) return c.walked();
    switch (try askGit(arena, io, base, arg)) {
        .all => return c.walked(),
        .files => |f| return c.listed(f.paths, f.complaint),
        .unknown => |why| {
            try c.walked();
            try said.add(.{ .level = .warning, .path = root, .text = try arena.print("what git ignores is read here too, as git could not say what that is: {s}", .{why}) });
        },
    }
}

/// One directory named, being collected: what `collect` lists of it.
const Collecting = struct {
    arena: Allocator,
    io: Io,
    base: Io.Dir,
    /// As named, and cleaned.
    arg: []const u8,
    root: []const u8,
    excludes: Excludes,
    files: *std.ArrayList([]const u8),
    said: *messages.Messages,

    /// The .zig files of those git lists under the directory, relative
    /// to it, that the walk would reach and nothing leaves out. What git
    /// complained of is passed on when it is not what is said here.
    fn listed(c: Collecting, inside_paths: []const []const u8, complaint: []const u8) !void {
        var shut: std.StringHashMapUnmanaged(void) = .empty;
        for (inside_paths) |inside| {
            if (!std.mem.endsWith(u8, inside, ".zig") or skipped(inside)) continue;
            const path = try std.Io.Dir.path.resolveAlloc(c.arena, &.{ c.arg, inside });
            if (c.excludes.under(c.root, path)) continue;
            if (try c.isFile(path, &shut)) try c.files.append(c.arena, path);
        }
        if (complaint.len == 0 or shut.count() > 0) return;
        try c.said.add(.{ .level = .warning, .path = c.root, .text = try c.arena.print("git may not have listed every file here: {s}", .{complaint}) });
    }

    /// What `entry` is, asked of it: some file systems (network and FUSE
    /// mounts among them) give no kind with a directory's names. Null when
    /// it is gone, or cannot be told, which is said.
    fn kindOf(c: Collecting, entry: Io.Dir.Walker.Entry) !?Io.File.Kind {
        const stat = entry.dir.statFile(c.io, entry.basename, .{ .follow_symlinks = false }) catch |err| {
            switch (err) {
                error.Canceled => |e| return e,
                error.FileNotFound => {},
                else => try c.said.fail(try std.Io.Dir.path.resolveAlloc(c.arena, &.{ c.arg, entry.path }), "{s}", .{messages.reason(err)}),
            }
            return null;
        };
        return stat.kind;
    }

    /// Whether a file is at `path`, which git lists. Why it cannot be told
    /// is said, once for each directory that keeps it from being: `shut`
    /// holds those said.
    fn isFile(c: Collecting, path: []const u8, shut: *std.StringHashMapUnmanaged(void)) !bool {
        const stat = c.base.statFile(c.io, path, .{ .follow_symlinks = false }) catch |err| {
            switch (err) {
                error.Canceled => |e| return e,
                // Tracked, and deleted from the work tree.
                error.FileNotFound, error.NotDir => {},
                error.AccessDenied, error.PermissionDenied => {
                    const dir = try c.shutDir(path);
                    if (!(try shut.getOrPut(c.arena, dir)).found_existing) try c.said.fail(dir, "{s}", .{messages.reason(err)});
                },
                else => try c.said.fail(path, "{s}", .{messages.reason(err)}),
            }
            return false;
        };
        return stat.kind == .file or stat.kind == .unknown;
    }

    /// The directory that keeps `path`, under the one named, from being
    /// looked at: the outermost whose inside cannot be.
    fn shutDir(c: Collecting, path: []const u8) Io.Cancelable![]const u8 {
        var shut = c.root;
        const below = if (std.mem.eql(u8, c.root, ".")) 0 else c.root.len + 1;
        for (path[below..], below..) |byte, i| {
            if (!std.Io.Dir.path.isSep(byte)) continue;
            _ = c.base.statFile(c.io, path[0..i], .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.Canceled => |e| return e,
                else => break,
            };
            shut = path[0..i];
        }
        return shut;
    }

    /// The .zig files under the directory, walked, skipping what the walk
    /// skips and nothing leaves out.
    fn walked(c: Collecting) !void {
        var dir = try c.base.openDir(c.io, c.arg, .{ .iterate = true });
        defer dir.close(c.io);
        var walker = try dir.walkSelectively(c.arena);
        defer walker.deinit();
        while (true) {
            const entry = walker.next(c.io) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |e| return e,
                // The walker goes on with the directory's siblings.
                else => {
                    try c.said.fail(c.root, "a directory in it could not be listed to its end: {s}", .{messages.reason(err)});
                    continue;
                },
            } orelse return;
            try c.found(&walker, entry);
        }
    }

    /// Lists `named`, or walks into it.
    fn found(c: Collecting, walker: *Io.Dir.SelectiveWalker, named: Io.Dir.Walker.Entry) !void {
        // Hidden, or build output, whatever it is.
        if (skipDir(named.basename)) return;
        var entry = named;
        if (entry.kind == .unknown) entry.kind = try c.kindOf(entry) orelse return;
        const wanted = switch (entry.kind) {
            .directory => true,
            // Of no kind even when asked: reading it says what it is not.
            .file, .unknown => std.mem.endsWith(u8, entry.basename, ".zig"),
            else => false,
        };
        if (!wanted) return;
        const path = try std.Io.Dir.path.resolveAlloc(c.arena, &.{ c.arg, entry.path });
        if (c.excludes.under(c.root, path)) return;
        if (entry.kind != .directory) return c.files.append(c.arena, path);
        walker.enter(c.io, entry) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => try c.said.fail(path, "{s}", .{messages.reason(err)}),
        };
    }
};

pub const Options = struct {
    /// Leave out what git ignores, in a git work tree.
    git: bool = true,
};

/// What a walk leaves out besides what it always skips.
pub const Excludes = struct {
    /// The paths `--exclude` names, cleaned as `collect` cleans what it
    /// lists: neither they nor anything inside them is read, even when
    /// named outright.
    paths: []const []const u8 = &.{},
    /// The globs complexity.zon's `.exclude` gives: what one matches, or
    /// what is inside it, is left out when found under a directory named,
    /// as what git ignores is, and read when named outright.
    globs: []const []const u8 = &.{},

    /// Whether `path`, found under the path `root` named, is left out.
    pub fn under(e: Excludes, root: []const u8, path: []const u8) bool {
        return excluded(path, e.paths) or globbed(root, path, e.globs);
    }
};

/// `arg`, a path given relative to `base` or absolute, as one inside `base`
/// when it leads there: `.` for `base` itself. So a path under it is one
/// string however it was spelled, whole, out through `..` and back, or by
/// way of a link to `base`. One that leads elsewhere, or that never left
/// `base`, is as it was given.
pub fn fromBase(arena: Allocator, io: Io, base: Io.Dir, arg: []const u8) (Allocator.Error || Io.Cancelable)![]const u8 {
    if (!try outside(arena, arg)) return arg;
    const here = base.realPathFileAlloc(io, ".", arena) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return arg,
    };
    const whole = try std.Io.Dir.path.resolveAlloc(arena, &.{ here, arg });
    // The directory on the way to it that is `base`.
    var parts = std.Io.Dir.path.componentIterator(whole);
    while (parts.next()) |part| {
        const real = Io.Dir.cwd().realPathFileAlloc(io, part.path, arena) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => continue,
        };
        if (!std.mem.eql(u8, real, here)) continue;
        return if (part.path.len == whole.len) "." else whole[part.path.len + 1 ..];
    }
    return arg;
}

/// Whether `arg` is written as leading out of the directory it is relative
/// to: absolute, or through `..`.
pub fn outside(arena: Allocator, arg: []const u8) Allocator.Error!bool {
    const clean = try std.Io.Dir.path.resolveAlloc(arena, &.{arg});
    if (std.Io.Dir.path.isAbsolute(clean)) return true;
    const rest = std.mem.cutPrefix(u8, clean, "..") orelse return false;
    return rest.len == 0 or std.Io.Dir.path.isSep(rest[0]);
}

/// Whether one of `globs` matches `path`, or a directory it is in that is
/// below `root`, the path named that it was found under. `path` itself,
/// named outright, is never globbed.
pub fn globbed(root: []const u8, path: []const u8, globs: []const []const u8) bool {
    if (std.mem.eql(u8, root, path)) return false;
    // Paths found under `.` do not start with it.
    const base = if (std.mem.eql(u8, root, ".")) 0 else root.len;
    for (globs) |pattern| {
        if (glob.match(pattern, path)) return true;
        for (path[base..], base..) |c, i| {
            if (i > base and std.Io.Dir.path.isSep(c) and glob.match(pattern, path[0..i])) return true;
        }
    }
    return false;
}

/// Of the cleaned `roots`, the one `path` is found under: the deepest
/// that is it or holds it, `.` holding every relative path. Null if none.
pub fn rootOf(roots: []const []const u8, path: []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    for (roots) |root| {
        const holds = std.mem.eql(u8, root, ".") or std.mem.eql(u8, root, path) or
            (path.len > root.len and std.mem.startsWith(u8, path, root) and std.Io.Dir.path.isSep(path[root.len]));
        if (holds and (best == null or root.len > best.?.len)) best = root;
    }
    return best;
}

/// What git says of the files under a directory.
const Answer = union(enum) {
    /// Those it does not ignore, relative to the directory, as it lists
    /// them (with `/`); and what it complained of while it did, "" for
    /// nothing.
    files: struct { paths: []const []const u8, complaint: []const u8 },
    /// It leaves none out: the directory is in no work tree, or is itself
    /// ignored.
    all,
    /// There is a repository, and it could not say: why.
    unknown: []const u8,
};

/// Asks git which of the files under the directory `dir` it ignores.
fn askGit(arena: Allocator, io: Io, base: Io.Dir, dir: []const u8) (Allocator.Error || Io.Cancelable)!Answer {
    const question: Question = .{ .arena = arena, .io = io, .base = base, .dir = dir };
    // 0 when `dir` is ignored, 1 when not, 128 outside a work tree.
    const ignored = switch (try question.ask(&.{ "check-ignore", "-q", "." })) {
        .exited => |r| r,
        .failed => |why| return question.unanswered(why),
    };
    switch (ignored.code) {
        0 => return .all,
        1 => {},
        else => return question.unanswered(ignored.stderr),
    }
    const listing = switch (try question.ask(&.{ "ls-files", "--cached", "--others", "--exclude-standard", "-z" })) {
        .exited => |r| r,
        .failed => |why| return question.unanswered(why),
    };
    if (listing.code != 0) return question.unanswered(listing.stderr);
    var paths: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, listing.stdout, 0);
    while (it.next()) |path| if (path.len > 0) try paths.append(arena, path);
    return .{ .files = .{ .paths = paths.items, .complaint = firstLine(listing.stderr) } };
}

/// Questions for git about the directory `dir`.
const Question = struct {
    arena: Allocator,
    io: Io,
    base: Io.Dir,
    dir: []const u8,

    const Reply = union(enum) {
        exited: struct { code: u8, stdout: []const u8, stderr: []const u8 },
        /// It did not run, or not to its end: why.
        failed: []const u8,
    };

    fn ask(q: Question, args: []const []const u8) (Allocator.Error || Io.Cancelable)!Reply {
        const r = std.process.run(q.arena, q.io, .{
            .argv = try std.mem.concat(q.arena, []const u8, &.{ &.{ "git", "-C", q.dir }, args }),
            // The current directory's handle is not one a child can change
            // to: it inherits it instead.
            .cwd = if (q.base.handle == Io.Dir.cwd().handle) .inherit else .{ .dir = q.base },
        }) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            error.FileNotFound => return .{ .failed = "git did not run: it is not on the PATH" },
            else => return .{ .failed = try q.arena.print("git did not run: {s}", .{messages.reason(err)}) },
        };
        return switch (r.term) {
            .exited => |code| .{ .exited = .{ .code = code, .stdout = r.stdout, .stderr = r.stderr } },
            else => .{ .failed = try q.arena.print("git {s} was stopped", .{args[0]}) },
        };
    }

    /// The answer when git gave none, for the reason `why`: in no
    /// repository there is nothing it ignores. What git prints is in the
    /// language it is set to, so it is a `.git` in `dir` or above it that
    /// tells the two apart.
    fn unanswered(q: Question, why: []const u8) (Allocator.Error || Io.Cancelable)!Answer {
        var at: []const u8 = q.base.realPathFileAlloc(q.io, q.dir, q.arena) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => return .all,
        };
        while (true) {
            const marker = try std.Io.Dir.path.join(q.arena, &.{ at, ".git" });
            if (Io.Dir.cwd().access(q.io, marker, .{})) return .{ .unknown = firstLine(why) } else |err| switch (err) {
                error.Canceled => |e| return e,
                else => {},
            }
            at = std.Io.Dir.path.dirname(at) orelse return .all;
        }
    }
};

/// The first line of what git printed, which says what went wrong; the
/// rest is what to do about it.
fn firstLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \r\n");
    return std.mem.trimEnd(u8, trimmed[0 .. std.mem.findScalar(u8, trimmed, '\n') orelse trimmed.len], "\r");
}

test "firstLine: what git says went wrong, not what to do about it" {
    try std.testing.expectEqualStrings("fatal: it is so", firstLine("fatal: it is so\r\nTo change that:\r\n\r\n\tgit config\r\n"));
    try std.testing.expectEqualStrings("git did not run: permission denied", firstLine("git did not run: permission denied"));
    try std.testing.expectEqualStrings("", firstLine("\n"));
}

/// Whether a path git lists, with `/`, is one the walk would not reach: a
/// hidden file, or one inside a directory it does not walk into.
pub fn skipped(path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0) continue;
        if (it.peek() == null) return part[0] == '.';
        if (skipDir(part)) return true;
    }
    return false;
}

/// Whether `path` is one of `excludes`, or inside one.
pub fn excluded(path: []const u8, excludes: []const []const u8) bool {
    for (excludes) |exclude| {
        if (!std.mem.startsWith(u8, path, exclude)) continue;
        if (path.len == exclude.len or std.Io.Dir.path.isSep(path[exclude.len])) return true;
    }
    return false;
}

/// Sorts `files` and drops repeats, so output order is stable and a file
/// named twice is checked once.
pub fn sortUnique(files: *std.ArrayList([]const u8)) void {
    std.mem.sort([]const u8, files.items, {}, lessThan);
    var kept: usize = 0;
    for (files.items) |path| {
        if (kept > 0 and std.mem.eql(u8, files.items[kept - 1], path)) continue;
        files.items[kept] = path;
        kept += 1;
    }
    files.shrinkRetainingCapacity(kept);
}

fn skipDir(name: []const u8) bool {
    return name[0] == '.' or
        std.mem.eql(u8, name, "zig-out") or
        std.mem.eql(u8, name, "zig-pkg") or
        std.mem.eql(u8, name, "zig-cache");
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// For the tests: skips the one that calls it when there is no git to run,
/// or fails it under `-Drequire-git`.
pub fn needGit(arena: Allocator, io: Io) !void {
    const missing = if (@import("test_options").require_git) error.GitIsMissing else error.SkipZigTest;
    const git = std.process.run(arena, io, .{ .argv = &.{ "git", "--version" } }) catch return missing;
    if (git.term != .exited or git.term.exited != 0) return missing;
}

/// `collect`, for a test where nothing should be said.
fn quietly(arena: Allocator, io: Io, base: Io.Dir, arg: []const u8, excludes: Excludes, files: *std.ArrayList([]const u8), options: Options) !void {
    var said: messages.Messages = .{ .arena = arena, .echo = false };
    try collect(arena, io, base, arg, excludes, files, &said, options);
    for (said.items.items) |m| std.debug.print("said: {s}: {s}\n", .{ m.path, m.text });
    try std.testing.expectEqual(0, said.items.items.len);
}

test "collect: a link found under a directory is not followed, in a work tree or out of one; one named is" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try needGit(arena, io);

    try tmp.dir.createDirPath(io, "proj/sub");
    try tmp.dir.createDirPath(io, "other");
    for ([_][]const u8{ "proj/a.zig", "proj/sub/b.zig", "other/c.zig" }) |sub_path| {
        try tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = "" });
    }
    // Windows lets few accounts make one.
    tmp.dir.symLink(io, "sub/b.zig", "proj/link.zig", .{}) catch return error.SkipZigTest;
    try tmp.dir.symLink(io, "../other", "proj/linked", .{ .is_directory = true });
    var proj = try tmp.dir.openDir(io, "proj", .{});
    defer proj.close(io);
    const init = try std.process.run(arena, io, .{ .argv = &.{ "git", "init", "-q" }, .cwd = .{ .dir = proj } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, init.term);

    for ([_]Options{ .{}, .{ .git = false } }) |options| {
        var files: std.ArrayList([]const u8) = .empty;
        try quietly(arena, io, tmp.dir, "proj", .{}, &files, options);
        sortUnique(&files);
        try expectPaths(arena, &.{ "proj/a.zig", "proj/sub/b.zig" }, files.items);

        files.clearRetainingCapacity();
        try quietly(arena, io, tmp.dir, "proj/link.zig", .{}, &files, options);
        try quietly(arena, io, tmp.dir, "proj/linked", .{}, &files, options);
        sortUnique(&files);
        try expectPaths(arena, &.{ "proj/link.zig", "proj/linked/c.zig" }, files.items);
    }
}

test "an entry the file system gives no kind for is asked what it is" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "proj/a.zig", "proj/notes.txt", "proj/.hidden.zig", "proj/sub/deep/b.zig", "proj/zig-out/c.zig", "proj/.git/d.zig", "proj/out/e.zig" }) |path| {
        try tmp.dir.createDirPath(io, std.Io.Dir.path.dirname(path).?);
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "" });
    }
    // Windows lets few accounts make one.
    tmp.dir.symLink(io, "a.zig", "proj/link.zig", .{}) catch {};

    var files: std.ArrayList([]const u8) = .empty;
    var said: messages.Messages = .{ .arena = arena, .echo = false };
    const out = try std.Io.Dir.path.resolveAlloc(arena, &.{"proj/out"});
    const c: Collecting = .{ .arena = arena, .io = io, .base = tmp.dir, .arg = "proj", .root = "proj", .excludes = .{ .paths = &.{out} }, .files = &files, .said = &said };
    var dir = try tmp.dir.openDir(io, "proj", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walkSelectively(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        var blank = entry;
        blank.kind = .unknown;
        // Gone between its name and its kind.
        if (std.mem.eql(u8, entry.basename, "notes.txt")) try entry.dir.deleteFile(io, "notes.txt");
        try c.found(&walker, blank);
    }
    sortUnique(&files);
    try expectPaths(arena, &.{ "proj/a.zig", "proj/sub/deep/b.zig" }, files.items);
    try std.testing.expectEqual(0, said.items.items.len);
}

test "collect: .zig files under a directory, skipping build output and hidden files and dirs" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{
        "proj/a.zig",
        "proj/._a.zig",
        "proj/notes.txt",
        "proj/build.zig.zon",
        "proj/sub/b.zig",
        "proj/sub/.#b.zig",
        "proj/zig-out/c.zig",
        "proj/zig-pkg/d.zig",
        "proj/zig-cache/g.zig",
        "proj/.zig-cache/e.zig",
        "proj/.git/f.zig",
    }) |sub_path| {
        if (std.Io.Dir.path.dirname(sub_path)) |parent| try tmp.dir.createDirPath(io, parent);
        try tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = "" });
    }

    var files: std.ArrayList([]const u8) = .empty;
    try quietly(arena, io, tmp.dir, "proj", .{}, &files, .{ .git = false });
    try quietly(arena, io, tmp.dir, "proj/notes.txt", .{}, &files, .{ .git = false });
    // Named outright, a hidden file is still listed.
    try quietly(arena, io, tmp.dir, "proj/sub/.#b.zig", .{}, &files, .{ .git = false });
    sortUnique(&files);

    try expectPaths(arena, &.{ "proj/a.zig", "proj/notes.txt", "proj/sub/.#b.zig", "proj/sub/b.zig" }, files.items);
}

test "collect: one file reached several ways is listed once" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.createDirPath(io, "proj/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/a.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/sub/b.zig", .data = "" });

    var files: std.ArrayList([]const u8) = .empty;
    // A leading `./`, a trailing separator, `/` where Windows uses `\`, and
    // a file both walked to and named.
    try quietly(arena, io, tmp.dir, "./proj/", .{}, &files, .{ .git = false });
    try quietly(arena, io, tmp.dir, "proj/a.zig", .{}, &files, .{ .git = false });
    try quietly(arena, io, tmp.dir, "proj", .{}, &files, .{ .git = false });
    sortUnique(&files);

    try expectPaths(arena, &.{ "proj/a.zig", "proj/sub/b.zig" }, files.items);
}

/// `expected` is written with `/`; each is compared in the native form.
fn expectPaths(arena: Allocator, expected: []const []const u8, actual: []const []const u8) !void {
    errdefer for (actual) |path| std.debug.print("got {s}\n", .{path});
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| {
        try std.testing.expectEqualStrings(try std.Io.Dir.path.resolveAlloc(arena, &.{want}), got);
    }
}

test "collect: a missing path is an error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var files: std.ArrayList([]const u8) = .empty;
    try std.testing.expectError(
        error.FileNotFound,
        quietly(std.testing.allocator, std.testing.io, tmp.dir, "nope", .{}, &files, .{ .git = false }),
    );
}

test "collect: in a git work tree, what git ignores is left out; named outright, it is read" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try needGit(arena, io);

    try tmp.dir.createDirPath(io, "proj");
    for ([_][2][]const u8{
        .{ "proj/.gitignore", "_tmp/\nkept/\n" },
        .{ "proj/a.zig", "" },
        .{ "proj/sub/c.zig", "" },
        .{ "proj/_tmp/b.zig", "" },
        .{ "proj/kept/forced.zig", "" },
        .{ "proj/gone.zig", "" },
        .{ "proj/.hidden/d.zig", "" },
        .{ "proj/zig-out/e.zig", "" },
    }) |file| {
        if (std.Io.Dir.path.dirname(file[0])) |parent| try tmp.dir.createDirPath(io, parent);
        try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    }
    var proj = try tmp.dir.openDir(io, "proj", .{});
    defer proj.close(io);
    for ([_][]const []const u8{
        &.{ "git", "init", "-q" },
        // Tracked though its directory is ignored, and tracked then
        // deleted from the work tree.
        &.{ "git", "add", "-f", "kept/forced.zig", "gone.zig" },
    }) |argv| {
        const r = try std.process.run(arena, io, .{ .argv = argv, .cwd = .{ .dir = proj } });
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
    }
    try tmp.dir.deleteFile(io, "proj/gone.zig");

    var files: std.ArrayList([]const u8) = .empty;
    try quietly(arena, io, tmp.dir, "proj", .{}, &files, .{});
    sortUnique(&files);
    try expectPaths(arena, &.{ "proj/a.zig", "proj/kept/forced.zig", "proj/sub/c.zig" }, files.items);

    // Named outright, an ignored file or directory is read.
    files.clearRetainingCapacity();
    try quietly(arena, io, tmp.dir, "proj/_tmp/b.zig", .{}, &files, .{});
    try quietly(arena, io, tmp.dir, "proj/kept", .{}, &files, .{});
    sortUnique(&files);
    try expectPaths(arena, &.{ "proj/_tmp/b.zig", "proj/kept/forced.zig" }, files.items);

    // With git off, every file is listed, as outside a work tree.
    files.clearRetainingCapacity();
    try quietly(arena, io, tmp.dir, "proj", .{}, &files, .{ .git = false });
    sortUnique(&files);
    try expectPaths(arena, &.{ "proj/_tmp/b.zig", "proj/a.zig", "proj/kept/forced.zig", "proj/sub/c.zig" }, files.items);
}

test "fromBase: a path that leads into the directory is relative to it, however it is spelled" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io, "proj/src");
    try tmp.dir.createDirPath(io, "project");
    var proj = try tmp.dir.openDir(io, "proj", .{});
    defer proj.close(io);
    const whole = try proj.realPathFileAlloc(io, ".", arena);

    for ([_][2][]const u8{
        .{ whole, "." },
        .{ try std.Io.Dir.path.join(arena, &.{ whole, "src", "a.zig" }), "src/a.zig" },
        .{ try std.Io.Dir.path.join(arena, &.{ whole, "..", "proj", "src" }), "src" },
        .{ "../proj", "." },
        .{ "../proj/src/a.zig", "src/a.zig" },
        .{ "src/../../proj/src", "src" },
        // Never outside: as given.
        .{ "./src/", "./src/" },
        .{ "..a/b.zig", "..a/b.zig" },
        // Elsewhere: as given.
        .{ "..", ".." },
        .{ "../project/a.zig", "../project/a.zig" },
        .{ "../nowhere/a.zig", "../nowhere/a.zig" },
    }) |case| {
        const got = try fromBase(arena, io, proj, case[0]);
        errdefer std.debug.print("given {s}\n", .{case[0]});
        const native = if (std.mem.eql(u8, case[0], case[1])) case[1] else try std.Io.Dir.path.resolveAlloc(arena, &.{case[1]});
        try std.testing.expectEqualStrings(native, got);
    }

    for ([_][]const u8{ whole, "..", "../proj", "src/../.." }) |arg| try std.testing.expect(try outside(arena, arg));
    for ([_][]const u8{ ".", "src/..", "..a/b.zig", "..." }) |arg| try std.testing.expect(!try outside(arena, arg));

    // By way of a link to it. Windows lets few accounts make one.
    tmp.dir.symLink(io, "proj", "link", .{ .is_directory = true }) catch return;
    try std.testing.expectEqualStrings("src", try fromBase(arena, io, proj, "../link/src"));
}

test "skipped: hidden files, and what is inside a directory the walk leaves" {
    try std.testing.expect(!skipped("a.zig"));
    try std.testing.expect(!skipped("src/a.zig"));
    try std.testing.expect(skipped(".a.zig"));
    try std.testing.expect(skipped("src/.#a.zig"));
    try std.testing.expect(skipped(".hidden/a.zig"));
    try std.testing.expect(skipped("x/zig-out/a.zig"));
    try std.testing.expect(skipped("zig-pkg/dep/a.zig"));
    try std.testing.expect(skipped("zig-cache/o/a.zig"));
}

test "collect: an excluded directory is not walked into, an excluded file not listed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{
        "proj/a.zig",
        "proj/_tmp/wt/a.zig",
        "proj/_tmpfile.zig",
        "proj/gen/b.zig",
        "proj/gen/c.zig",
    }) |sub_path| {
        if (std.Io.Dir.path.dirname(sub_path)) |parent| try tmp.dir.createDirPath(io, parent);
        try tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = "" });
    }

    const excludes = [_][]const u8{
        try std.Io.Dir.path.resolveAlloc(arena, &.{"proj/_tmp"}),
        try std.Io.Dir.path.resolveAlloc(arena, &.{"proj/gen/c.zig"}),
    };
    var files: std.ArrayList([]const u8) = .empty;
    try quietly(arena, io, tmp.dir, "proj", .{ .paths = &excludes }, &files, .{ .git = false });
    // Named outright, an excluded file is still skipped.
    try quietly(arena, io, tmp.dir, "proj/_tmp/wt/a.zig", .{ .paths = &excludes }, &files, .{ .git = false });
    sortUnique(&files);

    // `_tmpfile.zig` shares `_tmp`'s first letters but is not inside it.
    try expectPaths(arena, &.{ "proj/_tmpfile.zig", "proj/a.zig", "proj/gen/b.zig" }, files.items);
}

test "collect: what a complexity.zon glob matches is left out under a directory named, and read named outright" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{
        "proj/a.zig",
        "proj/fixtures/f.zig",
        "proj/fixtures/deep/g.zig",
        "proj/src/b.zig",
        "proj/src/b_gen.zig",
    }) |sub_path| {
        if (std.Io.Dir.path.dirname(sub_path)) |parent| try tmp.dir.createDirPath(io, parent);
        try tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = "" });
    }
    const excludes: Excludes = .{ .globs = &.{ "proj/fixtures", "**/*_gen.zig" } };

    var files: std.ArrayList([]const u8) = .empty;
    try quietly(arena, io, tmp.dir, "proj", excludes, &files, .{ .git = false });
    sortUnique(&files);
    try expectPaths(arena, &.{ "proj/a.zig", "proj/src/b.zig" }, files.items);

    // Named outright, the directory and the file are read.
    files.clearRetainingCapacity();
    try quietly(arena, io, tmp.dir, "proj/fixtures", excludes, &files, .{ .git = false });
    try quietly(arena, io, tmp.dir, "proj/src/b_gen.zig", excludes, &files, .{ .git = false });
    sortUnique(&files);
    try expectPaths(arena, &.{ "proj/fixtures/deep/g.zig", "proj/fixtures/f.zig", "proj/src/b_gen.zig" }, files.items);
}

test "globbed: the path or a directory it is in below the root; rootOf: the deepest root holding it" {
    const globs = [_][]const u8{"test/golden"};
    try std.testing.expect(globbed(".", "test/golden/a.zig", &globs));
    try std.testing.expect(globbed("test", "test/golden/a.zig", &globs));
    try std.testing.expect(!globbed("test/golden", "test/golden/a.zig", &globs));
    try std.testing.expect(!globbed("test/golden", "test/golden", &globs));
    try std.testing.expect(!globbed(".", "test/goldenrod.zig", &globs));
    try std.testing.expectEqualStrings("test/golden", rootOf(&.{ ".", "test/golden", "test" }, "test/golden/a.zig").?);
    try std.testing.expectEqualStrings(".", rootOf(&.{ ".", "src" }, "test/a.zig").?);
    try std.testing.expectEqual(null, rootOf(&.{"src"}, "srcs/a.zig"));
}
