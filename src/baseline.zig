//! The baseline: the functions over a critical threshold when it was
//! written, with their numbers. Held to it, --check fails only what is new
//! or worse: each metric of a function may go up to its critical limit, or
//! to the baseline's number if that is higher. So existing debt does not
//! block a change, new debt does, and debt may only shrink.
//!
//! The file is plain text, a line per function, sorted, so that a change
//! to it reads as a diff. Lines starting `#` are comments. Each other line
//! is tab-separated: the path (with `/`), the qualified name, then
//! cyclomatic, cognitive, lines, nesting, params and params_weighted. A tab, newline,
//! carriage return or backslash in a field is written `\t`, `\n`, `\r` or
//! `\\`.
//!
//! A comment is a person's: why a function is over its limit and kept so.
//! The `#` lines directly above an entry, with no blank line between, are
//! that entry's: a rewrite keeps them above it wherever it sorts, and drops
//! them only with it. A comment above no entry (a blank line or the end of
//! the file follows it) is the file's, and a rewrite keeps it under the
//! header.
//!
//! A function is known by its path and its qualified name, so a rename or
//! a move to another file is a new function. A second function of the same
//! name in one file is `name#2`, a third `name#3`, by order in the file.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const decimal = @import("decimal.zig");
const formats = @import("formats.zig");
const Row = @import("report.zig").Row;
const thresholds = @import("thresholds.zig");
const Classes = thresholds.Classes;
const Metric = thresholds.Metric;

/// Where gnarl looks when no file is named.
pub const default_path = "complexity.baseline";

/// The comment the file starts with.
pub const header =
    \\# gnarl baseline: the functions over a critical threshold when it was
    \\# written. gnarl --check fails a function that is new and over one, or
    \\# above its number here; gnarl --update-baseline rewrites this file.
    \\# path, name, cyclomatic, cognitive, lines, nesting, params, params_weighted
    \\
;

const metrics = std.enums.values(Metric);

pub const Entry = struct {
    /// The path with `/`, then a tab, then the name with its `#n`, if any.
    key: []const u8,
    values: [metrics.len]u32,
    /// The `#` lines directly above it in the file, each as written.
    comment: []const []const u8 = &.{},
};

pub const Baseline = struct {
    entries: []const Entry,
    by_key: std.StringHashMapUnmanaged(usize),
    /// The comments above no entry, each a run of `#` lines, in the
    /// file's order. The header is not one.
    loose: []const []const []const u8 = &.{},

    pub fn get(b: Baseline, key: []const u8) ?Entry {
        const i = b.by_key.get(key) orelse return null;
        return b.entries[i];
    }
};

/// Why a baseline file cannot be used, and on which line.
pub const Problem = struct { line: u32, message: []const u8 };

/// Reads a baseline file. On `error.Invalid`, `problem` says what is wrong
/// and where. Allocated with `arena`.
pub fn parse(arena: Allocator, text: []const u8, problem: *Problem) error{ OutOfMemory, Invalid }!Baseline {
    var entries: std.ArrayList(Entry) = .empty;
    var by_key: std.StringHashMapUnmanaged(usize) = .empty;
    var comments: Comments = .{};
    // A byte order mark, as some editors save a file with.
    var lines = std.mem.splitScalar(u8, std.mem.cutPrefix(u8, text, "\u{FEFF}") orelse text, '\n');
    var number: u32 = 0;
    while (lines.next()) |raw| {
        number += 1;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) {
            try comments.gap(arena);
            continue;
        }
        if (line[0] == '#') {
            try comments.line(arena, line);
            continue;
        }
        var entry = switch (try parseLine(arena, line)) {
            .entry => |entry| entry,
            .bad => |message| return fail(problem, number, message),
        };
        entry.comment = try comments.above(arena);
        const seen = try by_key.getOrPut(arena, entry.key);
        if (seen.found_existing) return fail(problem, number, "a function given twice");
        seen.value_ptr.* = entries.items.len;
        try entries.append(arena, entry);
    }
    try comments.gap(arena);
    return .{ .entries = entries.items, .by_key = by_key, .loose = comments.loose.items };
}

/// The `#` lines of a baseline file, as it is read from the top: whose
/// each is.
const Comments = struct {
    /// The header's lines not yet met, while the file is still in it.
    header_left: ?std.mem.TokenIterator(u8, .scalar) = std.mem.tokenizeScalar(u8, header, '\n'),
    /// The run of `#` lines being read: the next entry's, if one follows
    /// it directly.
    run: std.ArrayList([]const u8) = .empty,
    /// The runs above no entry.
    loose: std.ArrayList([]const []const u8) = .empty,

    /// A `#` line: the header's, where the header is, or the run's.
    fn line(c: *Comments, arena: Allocator, text: []const u8) Allocator.Error!void {
        if (c.header_left) |*left| {
            if (left.next()) |expected| if (std.mem.eql(u8, expected, text)) return;
            c.header_left = null;
        }
        try c.run.append(arena, text);
    }

    /// A blank line, or the end of the file: the run is above no entry.
    fn gap(c: *Comments, arena: Allocator) Allocator.Error!void {
        c.header_left = null;
        if (c.run.items.len > 0) try c.loose.append(arena, try c.run.toOwnedSlice(arena));
    }

    /// An entry: the run is its comment.
    fn above(c: *Comments, arena: Allocator) Allocator.Error![]const []const u8 {
        c.header_left = null;
        return c.run.toOwnedSlice(arena);
    }
};

/// A line of a baseline file read: its entry, or why it cannot be.
const Line = union(enum) { entry: Entry, bad: []const u8 };

fn parseLine(arena: Allocator, line: []const u8) Allocator.Error!Line {
    var fields: [2 + metrics.len][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, line, '\t');
    while (it.next()) |field| : (n += 1) {
        if (n == fields.len) return .{ .bad = "more than 8 fields" };
        fields[n] = unescape(arena, field) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.BadEscape => return .{ .bad = "a backslash that is not \\t, \\n, \\r or \\\\" },
        };
    }
    // Written before cognitive complexity was measured.
    if (n == fields.len - 1) return .{ .bad = "7 fields, a baseline from before cognitive complexity; gnarl --update-baseline rewrites it" };
    if (n != fields.len) return .{ .bad = "fewer than 8 fields: path, name and the six metrics, tab-separated" };
    var entry: Entry = .{ .key = try std.mem.concat(arena, u8, &.{ fields[0], "\t", fields[1] }), .values = undefined };
    for (&entry.values, fields[2..]) |*value, field| {
        value.* = decimal.parse(u32, field) catch return .{ .bad = "a metric that is not a number" };
    }
    return .{ .entry = entry };
}

fn fail(problem: *Problem, line: u32, message: []const u8) error{Invalid} {
    problem.* = .{ .line = line, .message = message };
    return error.Invalid;
}

fn unescape(arena: Allocator, field: []const u8) error{ OutOfMemory, BadEscape }![]const u8 {
    if (std.mem.findScalar(u8, field, '\\') == null) return field;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < field.len) : (i += 1) {
        if (field[i] != '\\') {
            try out.append(arena, field[i]);
            continue;
        }
        i += 1;
        if (i == field.len) return error.BadEscape;
        try out.append(arena, switch (field[i]) {
            't' => '\t',
            'n' => '\n',
            'r' => '\r',
            '\\' => '\\',
            else => return error.BadEscape,
        });
    }
    return out.items;
}

/// Each row's key, in the order of `rows`: its path with `/`, a tab, and
/// its name, with `#n` for the nth function of that name in its file.
pub fn keys(arena: Allocator, rows: []const Row) Allocator.Error![]const []const u8 {
    // By place, so that #2 is the second in the file whatever the rank.
    const order = try arena.alloc(usize, rows.len);
    for (order, 0..) |*o, i| o.* = i;
    std.mem.sort(usize, order, rows, byPlace);
    const out = try arena.alloc([]const u8, rows.len);
    var seen: std.StringHashMapUnmanaged(u32) = .empty;
    for (order) |i| {
        const row = rows[i];
        const plain = try std.mem.concat(arena, u8, &.{ try slashed(arena, row.path), "\t", row.name });
        const count = try seen.getOrPut(arena, plain);
        count.value_ptr.* = if (count.found_existing) count.value_ptr.* + 1 else 1;
        out[i] = if (count.value_ptr.* == 1) plain else try arena.print("{s}#{d}", .{ plain, count.value_ptr.* });
    }
    return out;
}

fn byPlace(rows: []const Row, a: usize, b: usize) bool {
    return switch (std.mem.order(u8, rows[a].path, rows[b].path)) {
        .lt => true,
        .gt => false,
        .eq => rows[a].line < rows[b].line,
    };
}

/// `path` with `/` for the platform's separator, so a baseline written on
/// one platform holds on another.
fn slashed(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    if (std.Io.Dir.path.sep == '/') return path;
    return std.mem.replaceOwned(u8, arena, path, &.{std.Io.Dir.path.sep}, "/");
}

/// The baseline a run writes.
pub const Next = struct {
    /// Sorted, each with the comment the one replaced had above it.
    entries: []const Entry,
    /// The comments of the one replaced that were above no entry.
    loose: []const []const []const u8,
    /// How many of `entries` are functions of the run's rows.
    written: usize,
    /// The entries of the one replaced that had a comment and are not in
    /// this one: their comments go with them.
    lost: []const Entry,
};

/// The baseline of `rows`, ranked against their classes: each function
/// over a critical threshold, and the entries `kept`, of files no row is
/// of, sorted together. Each comment of `was`, the baseline it replaces,
/// stays with its entry.
pub fn next(arena: Allocator, rows: []const Row, kept: []const Entry, was: ?Baseline) Allocator.Error!Next {
    const row_keys = try keys(arena, rows);
    var lines: std.ArrayList(Entry) = .empty;
    try lines.appendSlice(arena, kept);
    for (rows, row_keys) |row, key| if (thresholds.anyCritical(row.trips)) {
        const held = if (was) |b| b.get(key) else null;
        try lines.append(arena, .{ .key = key, .values = values(row), .comment = if (held) |h| h.comment else &.{} });
    };
    std.mem.sort(Entry, lines.items, {}, byKey);
    return .{
        .entries = lines.items,
        .loose = if (was) |b| b.loose else &.{},
        .written = lines.items.len - kept.len,
        .lost = if (was) |b| try commentsLost(arena, b.entries, lines.items) else &.{},
    };
}

/// Those of `old` with a comment that are not in `new`.
fn commentsLost(arena: Allocator, old: []const Entry, new: []const Entry) Allocator.Error![]const Entry {
    var there: std.StringHashMapUnmanaged(void) = .empty;
    for (new) |entry| try there.put(arena, entry.key, {});
    var lost: std.ArrayList(Entry) = .empty;
    for (old) |entry| {
        if (entry.comment.len > 0 and !there.contains(entry.key)) try lost.append(arena, entry);
    }
    return lost.items;
}

/// Writes `n` as the file: the header, the comments above no entry, each
/// with a blank line under it so that it stays above none, then each
/// entry under its comment.
pub fn render(w: *Writer, n: Next) Writer.Error!void {
    try w.writeAll(header);
    for (n.loose) |comment| {
        for (comment) |line| try w.print("{s}\n", .{line});
        try w.writeByte('\n');
    }
    for (n.entries) |entry| {
        for (entry.comment) |line| try w.print("{s}\n", .{line});
        const tab = std.mem.findScalar(u8, entry.key, '\t').?;
        try formats.field(w, .tsv, true, entry.key[0..tab]);
        try formats.field(w, .tsv, false, entry.key[tab + 1 ..]);
        for (entry.values) |value| try formats.fieldInt(w, .tsv, false, value);
        try w.writeByte('\n');
    }
}

/// What a rewrite does to an entry of the baseline it replaces.
pub const Change = struct {
    key: []const u8,
    what: What,
    /// Whether a comment above the entry goes with it.
    comment: bool = false,

    pub const What = union(enum) {
        /// Not held, and now is: at these numbers.
        added: [metrics.len]u32,
        /// Held at other numbers.
        moved: struct { was: [metrics.len]u32, now: [metrics.len]u32 },
        /// Dropped: its function is within every limit that holds it.
        within,
        /// Dropped: its function is not there.
        gone,
    };

    /// As a line names it: `path  name: nesting 4 -> 3`.
    pub fn describe(c: Change, arena: Allocator) Allocator.Error![]const u8 {
        var line: std.ArrayList(u8) = .empty;
        try line.print(arena, "{s}: ", .{try named(arena, c.key)});
        switch (c.what) {
            .added => |now| {
                try line.appendSlice(arena, "added at");
                for (metrics, now, 0..) |metric, value, m| try line.print(arena, "{s} {t} {d}", .{ if (m == 0) "" else ",", metric, value });
            },
            .moved => |moved| try appendMoves(arena, &line, moved.was, moved.now),
            .within => try line.appendSlice(arena, "dropped (within its limits now)"),
            .gone => try line.appendSlice(arena, "dropped (gone: renamed, moved or deleted)"),
        }
        if (c.comment) try line.appendSlice(arena, ", and the comment above it");
        return line.items;
    }

    /// Each metric whose number is not what it was, as `nesting 4 -> 3`.
    fn appendMoves(arena: Allocator, line: *std.ArrayList(u8), all_was: [metrics.len]u32, all_now: [metrics.len]u32) Allocator.Error!void {
        var first = true;
        for (metrics, all_was, all_now) |metric, was, now| if (was != now) {
            try line.print(arena, "{s}{t} {d} -> {d}", .{ if (first) "" else ", ", metric, was, now });
            first = false;
        };
    }
};

/// Each entry that `n`, written over `was`, adds, moves or drops, by key.
/// `rows` are what `n` was made of: a dropped entry whose function is
/// among them is within its limits, and any other is gone.
pub fn changes(arena: Allocator, was: Baseline, n: Next, rows: []const Row) Allocator.Error![]const Change {
    var out: std.ArrayList(Change) = .empty;
    var there: std.StringHashMapUnmanaged(void) = .empty;
    for (n.entries) |entry| {
        try there.put(arena, entry.key, {});
        const held = was.get(entry.key) orelse {
            try out.append(arena, .{ .key = entry.key, .what = .{ .added = entry.values } });
            continue;
        };
        if (!std.mem.eql(u32, &held.values, &entry.values)) {
            try out.append(arena, .{ .key = entry.key, .what = .{ .moved = .{ .was = held.values, .now = entry.values } } });
        }
    }
    var present: std.StringHashMapUnmanaged(void) = .empty;
    for (try keys(arena, rows)) |key| try present.put(arena, key, {});
    for (was.entries) |entry| if (!there.contains(entry.key)) {
        try out.append(arena, .{ .key = entry.key, .what = if (present.contains(entry.key)) .within else .gone, .comment = entry.comment.len > 0 });
    };
    std.mem.sort(Change, out.items, {}, struct {
        fn before(_: void, a: Change, b: Change) bool {
            return std.mem.order(u8, a.key, b.key) == .lt;
        }
    }.before);
    return out.items;
}

/// `key`'s path and name, as a message names a baselined function.
pub fn named(arena: Allocator, key: []const u8) Allocator.Error![]const u8 {
    const tab = std.mem.findScalar(u8, key, '\t').?;
    return arena.print("{s}  {s}", .{ key[0..tab], key[tab + 1 ..] });
}

fn byKey(_: void, a: Entry, b: Entry) bool {
    return std.mem.order(u8, a.key, b.key) == .lt;
}

/// `row`'s numbers, in the order a baseline entry holds them.
fn values(row: Row) [metrics.len]u32 {
    var out: [metrics.len]u32 = undefined;
    inline for (metrics, 0..) |metric, m| out[m] = @field(row, @tagName(metric));
    return out;
}

/// A metric of a function that --check fails.
pub const Failure = struct {
    path: []const u8,
    line: u32,
    name: []const u8,
    metric: Metric,
    value: u32,
    /// Its critical limit.
    limit: u32,
    /// The baseline's number for it, when the baseline holds the function.
    baselined: ?u32,

    /// Whether `a` and `b` are of one function: failures are grouped by
    /// function, so the next of `a`'s.
    pub fn sameFunction(a: Failure, b: Failure) bool {
        return a.line == b.line and std.mem.eql(u8, a.path, b.path) and std.mem.eql(u8, a.name, b.name);
    }
};

pub const Ratchet = struct {
    /// Worst first, as the rows are.
    failures: []const Failure,
    /// Baselined functions still over a critical limit, but under the
    /// baseline's number on a metric: --update-baseline would tighten the
    /// ratchet.
    improved: usize,
    /// Baselined functions now within every critical limit: their entries
    /// hold nothing back but let them grow, and --update-baseline drops
    /// them.
    unneeded: usize,
    /// Baselined functions still over a critical limit, neither worse nor
    /// better, whose numbers moved where a number holds nothing back:
    /// within a metric's critical limit, or on one with none.
    /// --update-baseline writes the new numbers, which change nothing
    /// --check lets through.
    idle: usize,
    /// Baselined functions no longer there: of a file read, renamed, moved
    /// or deleted; of a file not read under a path given, its file deleted,
    /// excluded or ignored.
    gone: usize,
};

/// What a run read, which is all --check may take a baselined function
/// for gone in: one of a file outside it is not.
pub const Read = struct {
    /// The files read.
    files: []const []const u8,
    /// The paths the run was given, cleaned: a baselined function of a
    /// file under one that was not read is gone with its file.
    roots: []const []const u8,
};

/// What --check finds in `rows`, ranked worst first, against `base`, or
/// against the critical limits alone with no baseline. What the run
/// `read` bounds what is taken for gone.
pub fn ratchet(arena: Allocator, rows: []const Row, classes: Classes, base: ?Baseline, read: Read) Allocator.Error!Ratchet {
    const row_keys = try keys(arena, rows);
    var failures: std.ArrayList(Failure) = .empty;
    var improved: usize = 0;
    var unneeded: usize = 0;
    var idle: usize = 0;
    var present: std.StringHashMapUnmanaged(void) = .empty;
    for (rows, row_keys) |row, key| {
        try present.put(arena, key, {});
        const held = if (base) |b| b.get(key) else null;
        const s = try judge(arena, row, held, classes.get(row.class), &failures);
        const h = held orelse continue;
        if (s.failed) continue;
        if (!s.over) {
            unneeded += 1;
        } else if (s.better) {
            improved += 1;
        } else if (!std.mem.eql(u32, &h.values, &values(row))) idle += 1;
    }
    const gone = if (base) |b| try countGone(arena, b, present, read) else 0;
    return .{ .failures = failures.items, .improved = improved, .unneeded = unneeded, .idle = idle, .gone = gone };
}

/// How many of `base`'s functions are gone: of a file read and not
/// `present`, or of a file not read under a path given.
fn countGone(arena: Allocator, base: Baseline, present: std.StringHashMapUnmanaged(void), read: Read) Allocator.Error!usize {
    const reached: Reached = try .init(arena, read);
    var gone: usize = 0;
    for (base.entries) |entry| {
        const is_gone = switch (reached.of(entry)) {
            .read => !present.contains(entry.key),
            .under => true,
            .outside => false,
        };
        if (is_gone) gone += 1;
    }
    return gone;
}

/// The entries of `base` of a file outside what the run `read`: not read,
/// and under no path given. The run says nothing of them, so
/// --update-baseline keeps them.
pub fn outside(arena: Allocator, base: Baseline, read: Read) Allocator.Error![]const Entry {
    const reached: Reached = try .init(arena, read);
    var out: std.ArrayList(Entry) = .empty;
    for (base.entries) |entry| if (reached.of(entry) == .outside) try out.append(arena, entry);
    return out.items;
}

/// Where the file of a baselined function stands in what a run read.
const Reach = enum {
    /// Read: its functions are among the rows.
    read,
    /// Not read, but under a path given: deleted, excluded or ignored.
    under,
    /// Not read, and under no path given.
    outside,
};

/// What a run read, with `/`, to say where a file stands in it.
const Reached = struct {
    files: std.StringHashMapUnmanaged(void),
    roots: []const []const u8,

    fn init(arena: Allocator, read: Read) Allocator.Error!Reached {
        var files: std.StringHashMapUnmanaged(void) = .empty;
        for (read.files) |path| try files.put(arena, try slashed(arena, path), {});
        const roots = try arena.alloc([]const u8, read.roots.len);
        for (read.roots, roots) |root, *r| r.* = try slashed(arena, root);
        return .{ .files = files, .roots = roots };
    }

    fn of(r: Reached, entry: Entry) Reach {
        const path = entry.key[0..std.mem.findScalar(u8, entry.key, '\t').?];
        if (r.files.contains(path)) return .read;
        return if (underAny(r.roots, path)) .under else .outside;
    }
};

/// Whether `path` is one of `roots` or inside one, all with `/`. `.`
/// holds every relative path that does not climb out of it.
fn underAny(roots: []const []const u8, path: []const u8) bool {
    for (roots) |root| {
        if (std.mem.eql(u8, root, ".")) {
            const climbs = std.mem.eql(u8, path, "..") or std.mem.startsWith(u8, path, "../");
            if (!climbs and !std.Io.Dir.path.isAbsolute(path)) return true;
        } else if (std.mem.startsWith(u8, path, root)) {
            // A root that ends in `/` is a file system's root.
            if (path.len == root.len or root[root.len - 1] == '/' or path[root.len] == '/') return true;
        }
    }
    return false;
}

/// How a function stands against its limits and its baseline entry.
const Standing = struct {
    /// Over what it may be on a metric.
    failed: bool = false,
    /// Over a critical limit on a metric.
    over: bool = false,
    /// Under its baseline's number on a metric that is over its limit.
    better: bool = false,

    /// Holds `row`'s `metric`, `value`, to its critical `limit`, or to its
    /// baseline's number, `baselined`, when that is higher; a failure
    /// appended to `failures`.
    fn hold(s: *Standing, arena: Allocator, row: Row, metric: Metric, value: u32, limit: u32, baselined: ?u32, failures: *std.ArrayList(Failure)) Allocator.Error!void {
        s.over = s.over or value > limit;
        const allowed = if (baselined) |b| @max(limit, b) else limit;
        if (value > allowed) {
            s.failed = true;
            try failures.append(arena, .{ .path = row.path, .line = row.line, .name = row.name, .metric = metric, .value = value, .limit = limit, .baselined = baselined });
        } else if (baselined) |b| {
            if (b > limit and value < b) s.better = true;
        }
    }
};

/// How `row` stands, held to `limits` and the entry `held`; each metric it
/// fails on appended to `failures`. A flat dispatch's cyclomatic is held
/// to nothing.
fn judge(arena: Allocator, row: Row, held: ?Entry, limits: thresholds.Thresholds, failures: *std.ArrayList(Failure)) Allocator.Error!Standing {
    var s: Standing = .{};
    const dispatch = limits.isDispatch(row.cyclomatic, row.cognitive);
    inline for (metrics, 0..) |metric, m| {
        const limit = limits.of(metric).critical;
        if (limit != null and !(dispatch and metric == .cyclomatic)) {
            try s.hold(arena, row, metric, @field(row, @tagName(metric)), limit.?, if (held) |h| h.values[m] else null, failures);
        }
    }
    return s;
}

/// How many functions `failures` names; they are grouped by function.
pub fn functionsFailing(failures: []const Failure) usize {
    var n: usize = 0;
    for (failures, 0..) |f, i| {
        if (i == 0 or !failures[i - 1].sameFunction(f)) n += 1;
    }
    return n;
}

/// A row whose cognitive, 20, is past its warning: so no flat dispatch,
/// and its cyclomatic is held.
fn sampleRow(path: []const u8, line: u32, name: []const u8, cyclomatic: u32, lines: u32) Row {
    return .{ .path = path, .line = line, .column = 4, .name = name, .kind = .@"fn", .cyclomatic = cyclomatic, .cognitive = 20, .lines = lines, .nesting = 0, .params = 0, .params_weighted = 0 };
}

/// A run given src/a.zig alone.
const read_a: Read = .{ .files = &.{"src/a.zig"}, .roots = &.{"src/a.zig"} };

test "write, then read back: the functions over a critical threshold, sorted, a second of one name #2" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rows = [_]Row{
        sampleRow("src/b.zig", 40, "parse", 30, 20),
        sampleRow("src/a.zig", 9, "small", 2, 3),
        sampleRow("src/a.zig", 50, "S.a", 16, 10),
        sampleRow("src/a.zig", 12, "S.a", 20, 120),
        sampleRow("src/a.zig", 70, "test \"tab\there\"", 40, 3),
    };
    try @import("report.zig").rank(arena, &rows, .defaults);
    var out: std.Io.Writer.Allocating = .init(arena);
    const first = try next(arena, &rows, &.{}, null);
    try std.testing.expectEqual(4, first.written);
    try render(&out.writer, first);
    try std.testing.expectEqualStrings(header ++
        "src/a.zig\tS.a\t20\t20\t120\t0\t0\t0\n" ++
        "src/a.zig\tS.a#2\t16\t20\t10\t0\t0\t0\n" ++
        "src/a.zig\ttest \"tab\\there\"\t40\t20\t3\t0\t0\t0\n" ++
        "src/b.zig\tparse\t30\t20\t20\t0\t0\t0\n", out.written());

    var problem: Problem = undefined;
    const b = try parse(arena, out.written(), &problem);
    try std.testing.expectEqual(4, b.entries.len);
    try std.testing.expectEqual(16, b.get("src/a.zig\tS.a#2").?.values[0]);
    try std.testing.expectEqual(40, b.get("src/a.zig\ttest \"tab\there\"").?.values[0]);

    // Entries kept from files no row is of go in among them, in order,
    // escaped as they were read, and are not counted as written.
    const kept = [_]Entry{
        .{ .key = "build.zig\tbuild", .values = .{ 16, 17, 18, 1, 1, 1 } },
        .{ .key = "src/aa.zig\tf\tg", .values = .{ 20, 0, 0, 0, 0, 0 } },
    };
    var again: std.Io.Writer.Allocating = .init(arena);
    const second = try next(arena, &rows, &kept, null);
    try std.testing.expectEqual(4, second.written);
    try render(&again.writer, second);
    try std.testing.expectEqualStrings(header ++
        "build.zig\tbuild\t16\t17\t18\t1\t1\t1\n" ++
        "src/a.zig\tS.a\t20\t20\t120\t0\t0\t0\n" ++
        "src/a.zig\tS.a#2\t16\t20\t10\t0\t0\t0\n" ++
        "src/a.zig\ttest \"tab\\there\"\t40\t20\t3\t0\t0\t0\n" ++
        "src/aa.zig\tf\\tg\t20\t0\t0\t0\t0\t0\n" ++
        "src/b.zig\tparse\t30\t20\t20\t0\t0\t0\n", again.written());
}

test "a comment directly above an entry is its own: kept above it, sorted with it, dropped with it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: Problem = undefined;
    // Out of order, with \r\n on a line, a comment of two lines, one above
    // a function that is gone, one above a file outside the run, and three
    // above no entry: under the header, in the middle, and at the end.
    const was = try parse(arena, header ++
        "# the file's own, since a blank line follows\n" ++
        "\n" ++
        "# parse: a table in all but name;\r\n" ++
        "# kept flat on purpose.\n" ++
        "src/b.zig\tparse\t30\t20\t20\t0\t0\t0\n" ++
        "# gone: was to be split\n" ++
        "src/a.zig\tgone\t30\t20\t20\t0\t0\t0\n" ++
        "src/a.zig\tS.a\t25\t20\t120\t0\t0\t0\n" ++
        "# in the middle\n" ++
        "\n" ++
        "# build: the build script's\n" ++
        "build.zig\tbuild\t16\t17\t18\t1\t1\t1\n" ++
        "# at the end", &problem);
    try std.testing.expectEqual(3, was.loose.len);
    try std.testing.expectEqual(2, was.get("src/b.zig\tparse").?.comment.len);
    try std.testing.expectEqual(0, was.get("src/a.zig\tS.a").?.comment.len);

    var rows = [_]Row{
        sampleRow("src/b.zig", 40, "parse", 30, 20),
        sampleRow("src/a.zig", 12, "S.a", 20, 120),
    };
    try @import("report.zig").rank(arena, &rows, .defaults);
    const kept = try outside(arena, was, .{ .files = &.{ "src/a.zig", "src/b.zig" }, .roots = &.{"src"} });
    const n = try next(arena, &rows, kept, was);
    try std.testing.expectEqual(2, n.written);
    try std.testing.expectEqual(1, n.lost.len);
    try std.testing.expectEqualStrings("src/a.zig\tgone", n.lost[0].key);
    try std.testing.expectEqualStrings("# gone: was to be split", n.lost[0].comment[0]);
    var out: std.Io.Writer.Allocating = .init(arena);
    try render(&out.writer, n);
    const written = header ++
        "# the file's own, since a blank line follows\n" ++
        "\n" ++
        "# in the middle\n" ++
        "\n" ++
        "# at the end\n" ++
        "\n" ++
        "# build: the build script's\n" ++
        "build.zig\tbuild\t16\t17\t18\t1\t1\t1\n" ++
        "src/a.zig\tS.a\t20\t20\t120\t0\t0\t0\n" ++
        "# parse: a table in all but name;\n" ++
        "# kept flat on purpose.\n" ++
        "src/b.zig\tparse\t30\t20\t20\t0\t0\t0\n";
    try std.testing.expectEqualStrings(written, out.written());

    // Written again from what was written, it is the same file.
    const reread = try parse(arena, written, &problem);
    const same = try next(arena, &rows, try outside(arena, reread, .{ .files = &.{ "src/a.zig", "src/b.zig" }, .roots = &.{"src"} }), reread);
    try std.testing.expectEqual(0, same.lost.len);
    var again: std.Io.Writer.Allocating = .init(arena);
    try render(&again.writer, same);
    try std.testing.expectEqualStrings(written, again.written());
}

test "changes: what a rewrite adds, moves and drops, each as a line names it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: Problem = undefined;
    const was = try parse(arena, "src/a.zig\tsame\t20\t20\t10\t0\t0\t0\n" ++
        "src/a.zig\tmoved\t30\t20\t20\t4\t0\t0\n" ++
        "# settled: why\n" ++
        "src/a.zig\tsettled\t20\t20\t10\t0\t0\t0\n" ++
        "src/a.zig\tgone\t20\t20\t10\t0\t0\t0\n" ++
        "src/other.zig\telsewhere\t50\t0\t10\t0\t0\t0\n", &problem);
    var rows = [_]Row{
        sampleRow("src/a.zig", 1, "same", 20, 10),
        sampleRow("src/a.zig", 20, "moved", 28, 20),
        sampleRow("src/a.zig", 40, "settled", 12, 10),
        sampleRow("src/a.zig", 60, "new", 16, 10),
    };
    rows[1].nesting = 3;
    try @import("report.zig").rank(arena, &rows, .defaults);
    const n = try next(arena, &rows, try outside(arena, was, read_a), was);
    const found = try changes(arena, was, n, &rows);
    const lines = [_][]const u8{
        "src/a.zig  gone: dropped (gone: renamed, moved or deleted)",
        "src/a.zig  moved: cyclomatic 30 -> 28, nesting 4 -> 3",
        "src/a.zig  new: added at cyclomatic 16, cognitive 20, lines 10, nesting 0, params 0, params_weighted 0",
        "src/a.zig  settled: dropped (within its limits now), and the comment above it",
    };
    try std.testing.expectEqual(lines.len, found.len);
    for (lines, found) |line, change| try std.testing.expectEqualStrings(line, try change.describe(arena));
    // Written over what it wrote, nothing changes.
    var out: std.Io.Writer.Allocating = .init(arena);
    try render(&out.writer, n);
    const again = try parse(arena, out.written(), &problem);
    try std.testing.expectEqual(0, (try changes(arena, again, try next(arena, &rows, try outside(arena, again, read_a), again), &rows)).len);
}

test "parse: the header is no comment, whole or cut short; a line of it changed is one" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: Problem = undefined;
    const entry = "a.zig\tf\t17\t16\t18\t1\t1\t1\n";
    const whole = try parse(arena, header ++ entry, &problem);
    try std.testing.expectEqual(0, whole.entries[0].comment.len);
    try std.testing.expectEqual(0, whole.loose.len);
    // Its first line alone, then a reason.
    const first_line = "# gnarl baseline: the functions over a critical threshold when it was\n";
    const short = try parse(arena, first_line ++ "# f: why\n" ++ entry, &problem);
    try std.testing.expectEqualSlices(u8, "# f: why", short.entries[0].comment[0]);
    try std.testing.expectEqual(1, short.entries[0].comment.len);
    // A line that is the header's, but not where the header is.
    const later = try parse(arena, header ++ "\n" ++ first_line ++ entry, &problem);
    try std.testing.expectEqual(1, later.entries[0].comment.len);
    // Nor is one of its lines under a line that is not its own.
    const third_line = "# above its number here; gnarl --update-baseline rewrites this file.\n";
    const broken = try parse(arena, first_line ++ "# f: why\n" ++ third_line ++ entry, &problem);
    try std.testing.expectEqual(2, broken.entries[0].comment.len);
    // No header at all.
    const none = try parse(arena, "# f: why\n" ++ entry ++ "# g\n\n", &problem);
    try std.testing.expectEqual(1, none.entries[0].comment.len);
    try std.testing.expectEqual(1, none.loose.len);
}

test "parse: a bad line says which and why" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: Problem = undefined;
    try std.testing.expectError(error.Invalid, parse(arena, "# x\nsrc/a.zig\tf\t1\t2\n", &problem));
    try std.testing.expectEqual(2, problem.line);
    try std.testing.expectError(error.Invalid, parse(arena, "a\tf\t1\t2\t3\t4\t5\tsix\n", &problem));
    try std.testing.expectEqualStrings("a metric that is not a number", problem.message);
    try std.testing.expectError(error.Invalid, parse(arena, "a\tf\t+1\t1_0\t3\t4\t5\t6\n", &problem));
    try std.testing.expectEqualStrings("a metric that is not a number", problem.message);
    for ([_][]const u8{ "a\tf\t1\t2\t3\t4\t5\t6\t7\n", "a\tf\t1\t2\t3\t4\t5\t6\t\n", "a\tf\t1\t2\t3\t4\t5\t6\t7\t8\t9\n" }) |text| {
        try std.testing.expectError(error.Invalid, parse(arena, text, &problem));
        try std.testing.expectEqualStrings("more than 8 fields", problem.message);
    }
    // A line of the format before cognitive complexity says how to rewrite it.
    try std.testing.expectError(error.Invalid, parse(arena, "a\tf\t1\t1\t1\t1\t1\n", &problem));
    try std.testing.expectEqualStrings("7 fields, a baseline from before cognitive complexity; gnarl --update-baseline rewrites it", problem.message);
    try std.testing.expectError(error.Invalid, parse(arena, "a\tf\t1\t1\t1\t1\t1\t1\na\tf\t2\t2\t2\t2\t2\t2\n", &problem));
    try std.testing.expectEqualStrings("a function given twice", problem.message);
    try std.testing.expectEqual(0, (try parse(arena, "", &problem)).entries.len);
    // A byte order mark is no part of its first line, whatever that is.
    for ([_][]const u8{ "\u{FEFF}# x\na\tf\t1\t1\t1\t1\t1\t1\n", "\u{FEFF}a\tf\t1\t1\t1\t1\t1\t1\n" }) |text| {
        try std.testing.expect((try parse(arena, text, &problem)).get("a\tf") != null);
    }
}

test "ratchet: new over a limit, above its baseline, newly over another; within limits, anything goes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: Problem = undefined;
    // Held: worse at cyclomatic 30, lines 120; kept at 20, 60; improved
    // from 40; gone; and one in a file not read this time.
    const base = try parse(arena, "src/a.zig\tworse\t30\t0\t120\t0\t0\t0\n" ++
        "src/a.zig\tkept\t20\t0\t60\t0\t0\t0\n" ++
        "src/a.zig\tbetter\t40\t0\t10\t0\t0\t0\n" ++
        "src/a.zig\tgone\t50\t0\t10\t0\t0\t0\n" ++
        "src/a.zig\tsettled\t20\t0\t10\t0\t0\t0\n" ++
        "src/other.zig\telsewhere\t50\t0\t10\t0\t0\t0\n", &problem);
    var rows = [_]Row{
        sampleRow("src/a.zig", 1, "worse", 31, 120),
        sampleRow("src/a.zig", 20, "kept", 20, 101),
        sampleRow("src/a.zig", 40, "better", 25, 10),
        sampleRow("src/a.zig", 60, "new", 16, 10),
        sampleRow("src/a.zig", 80, "fine", 15, 100),
        sampleRow("src/a.zig", 100, "settled", 12, 10),
    };
    try @import("report.zig").rank(arena, &rows, .defaults);
    const r = try ratchet(arena, &rows, .defaults, base, read_a);
    // worse: cyclomatic 31 over its 30. kept: lines 101 crosses 100, which
    // its baseline (60) did not. new: 16 over 15, not baselined.
    try std.testing.expectEqual(3, r.failures.len);
    try std.testing.expectEqual(3, functionsFailing(r.failures));
    for (r.failures) |f| {
        if (std.mem.eql(u8, f.name, "worse")) try std.testing.expectEqual(Failure{ .path = f.path, .line = 1, .name = f.name, .metric = .cyclomatic, .value = 31, .limit = 15, .baselined = 30 }, f);
        if (std.mem.eql(u8, f.name, "kept")) try std.testing.expectEqual(.lines, f.metric);
        if (std.mem.eql(u8, f.name, "new")) try std.testing.expectEqual(null, f.baselined);
    }
    // better is still over its limit, settled within every one.
    try std.testing.expectEqual(1, r.improved);
    try std.testing.expectEqual(1, r.unneeded);
    try std.testing.expectEqual(1, r.gone);

    // With no baseline, every critical crossing fails.
    const plain = try ratchet(arena, &rows, .defaults, null, read_a);
    // worse and kept on two metrics each, better and new on one.
    try std.testing.expectEqual(6, plain.failures.len);
    try std.testing.expectEqual(4, functionsFailing(plain.failures));
}

test "ratchet: a held function whose numbers move only within their limits is idle" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: Problem = undefined;
    // Each over its cyclomatic limit, 15, at 20, as it was.
    const base = try parse(arena, "src/a.zig\tdrifts\t20\t20\t49\t0\t0\t0\n" ++
        "src/a.zig\tstill\t20\t20\t10\t0\t0\t0\n" ++
        "src/a.zig\tboth\t20\t20\t10\t0\t0\t0\n", &problem);
    var rows = [_]Row{
        // Lines 49 to 50, far under their limit, 100: idle.
        sampleRow("src/a.zig", 1, "drifts", 20, 50),
        // Nothing moved: not idle.
        sampleRow("src/a.zig", 20, "still", 20, 10),
        // Better on cyclomatic, lines up within their limit: improved,
        // not idle.
        sampleRow("src/a.zig", 40, "both", 19, 60),
    };
    try @import("report.zig").rank(arena, &rows, .defaults);
    const r = try ratchet(arena, &rows, .defaults, base, read_a);
    try std.testing.expectEqual(0, r.failures.len);
    try std.testing.expectEqual(1, r.idle);
    try std.testing.expectEqual(1, r.improved);
}

test "ratchet: gone, of a file read, or of a file not read under a path given" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: Problem = undefined;
    const base = try parse(arena, "src/a.zig\there\t20\t0\t10\t0\t0\t0\n" ++
        "src/a.zig\tmissing\t20\t0\t10\t0\t0\t0\n" ++
        "src/deleted.zig\tparse\t20\t0\t10\t0\t0\t0\n" ++
        "src/core/deleted.zig\tread\t20\t0\t10\t0\t0\t0\n" ++
        "srcs/b.zig\tbeside\t20\t0\t10\t0\t0\t0\n" ++
        "build.zig\tbuild\t20\t0\t10\t0\t0\t0\n" ++
        "../up.zig\tclimbs\t20\t0\t10\t0\t0\t0\n", &problem);
    var rows = [_]Row{sampleRow("src/a.zig", 1, "here", 20, 10)};
    try @import("report.zig").rank(arena, &rows, .defaults);
    const gone = struct {
        fn of(a: Allocator, rs: []const Row, b: Baseline, roots: []const []const u8) !usize {
            return (try ratchet(a, rs, .defaults, b, .{ .files = &.{"src/a.zig"}, .roots = roots })).gone;
        }
    }.of;
    // src/a.zig named alone: only its own missing function.
    try std.testing.expectEqual(1, try gone(arena, &rows, base, &.{"src/a.zig"}));
    // src: its two deleted files too, at any depth; srcs/ is not in it.
    try std.testing.expectEqual(3, try gone(arena, &rows, base, &.{"src"}));
    // .: every relative path but one that climbs out of it.
    try std.testing.expectEqual(5, try gone(arena, &rows, base, &.{"."}));
    // No path, only a file of a function named: as src/a.zig alone.
    try std.testing.expectEqual(1, try gone(arena, &rows, base, &.{}));

    // What is neither read nor gone is outside: --update-baseline keeps it.
    const kept = try outside(arena, base, .{ .files = &.{"src/a.zig"}, .roots = &.{"src"} });
    try std.testing.expectEqual(3, kept.len);
    try std.testing.expectEqualStrings("srcs/b.zig\tbeside", kept[0].key);
    try std.testing.expectEqualStrings("build.zig\tbuild", kept[1].key);
    try std.testing.expectEqualStrings("../up.zig\tclimbs", kept[2].key);
    try std.testing.expectEqual(1, (try outside(arena, base, .{ .files = &.{"src/a.zig"}, .roots = &.{"."} })).len);
}

test "ratchet: a flat dispatch is held to its other limits, not cyclomatic's" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var flat = sampleRow("src/a.zig", 1, "visit", 37, 32);
    flat.cognitive = 12;
    var long = sampleRow("src/a.zig", 40, "table", 33, 244);
    long.cognitive = 3;
    var rows = [_]Row{ flat, long };
    try @import("report.zig").rank(arena, &rows, .defaults);
    // visit: cyclomatic 37 with cognitive 12, within its warning: nothing
    // fails. table: a dispatch too, but its 244 lines are over 100.
    const r = try ratchet(arena, &rows, .defaults, null, read_a);
    try std.testing.expectEqual(1, r.failures.len);
    try std.testing.expectEqualStrings("table", r.failures[0].name);
    try std.testing.expectEqual(.lines, r.failures[0].metric);
    // Baselined at its cyclomatic of old, a dispatch's entry holds back
    // nothing: it is within every limit that holds it.
    var problem: Problem = undefined;
    const base = try parse(arena, "src/a.zig\tvisit\t40\t20\t32\t0\t0\t0\n", &problem);
    const visit = for (&rows, 0..) |row, i| {
        if (std.mem.eql(u8, row.name, "visit")) break i;
    } else unreachable;
    try std.testing.expectEqual(1, (try ratchet(arena, rows[visit .. visit + 1], .defaults, base, read_a)).unneeded);
}
