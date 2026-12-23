//! complexity.zon: which paths are hot and which cold, and the thresholds
//! that differ from the defaults.
//!
//!     .{
//!         .gnarl = "0.7.0",
//!         .hot = .{ "src/scan.zig", "src/parse/**" },
//!         .normal = .{"src/**"},
//!         .cold = .{ "build.zig", "test/**" },
//!         .exclude = .{ "test/fixtures", "**/*_gen.zig" },
//!         .thresholds = .{
//!             .hot = .{ .cyclomatic = .{ .warning = 6, .critical = 10 } },
//!             .normal = .{ .params_weighted = .{ .warning = 6 } },
//!             .tests = .{ .lines = .{ .warning = 150 } },
//!         },
//!     }
//!
//! Every field may be left out. The globs (see glob.zig) are matched
//! against paths as gnarl prints them, relative to the current directory;
//! one written as no path is, as `src/` or `./src`, is an error.
//! A path both a hot and a cold glob match is hot; one a `.normal` glob
//! matches, and no hot or cold one, is normal; one no glob matches is
//! normal too. With a `.normal` list, even `.{}`, every file is to be
//! named: one no glob matches is unclassed, which `--check` fails and
//! every other run warns of, so a new file left off the lists is seen.
//! A metric named under a class replaces both its limits there; a
//! metric not named keeps the class's default. Test code (test_code.zig)
//! is held to `.tests`, whatever its file's class. What an `.exclude` glob
//! matches, or what is inside it, is not read when gnarl walks a directory
//! above it, as what git ignores is not; named outright, it is read.
//!
//! `.gnarl` names the release the code is judged by. A gnarl that counts
//! otherwise (counting.zig) will not run `--check`, and warns on every
//! other run.

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;

const counting = @import("counting.zig");
const glob = @import("glob.zig");
const thresholds = @import("thresholds.zig");
const Class = thresholds.Class;
const Classes = thresholds.Classes;
const Limit = thresholds.Limit;
const Metric = thresholds.Metric;

/// Where gnarl looks when no file is named.
pub const default_path = "complexity.zon";

pub const Config = struct {
    /// The release the code is judged by, if the file names one.
    gnarl: ?std.SemanticVersion = null,
    hot: []const []const u8 = &.{},
    /// Null when the file has no `.normal` list: then a file no glob
    /// matches is normal, and nothing is said of it.
    normal: ?[]const []const u8 = null,
    cold: []const []const u8 = &.{},
    exclude: []const []const u8 = &.{},
    classes: Classes = .defaults,

    /// The class of the file at `path` and the glob that gave it: the
    /// first hot glob that matches, else the first cold one, else the
    /// first normal one; normal with no glob when none does.
    pub fn classify(c: Config, path: []const u8) Classed {
        inline for (.{ .{ "hot", Class.hot }, .{ "cold", Class.cold } }) |pair| {
            for (@field(c, pair[0])) |pattern| if (glob.match(pattern, path)) return .{ .class = pair[1], .glob = pattern };
        }
        for (c.normal orelse &.{}) |pattern| if (glob.match(pattern, path)) return .{ .class = .normal, .glob = pattern };
        return .{ .class = .normal };
    }

    pub fn classOf(c: Config, path: []const u8) Class {
        return c.classify(path).class;
    }

    /// Whether the file at `path` is in no class when the file asks that
    /// every one be in one: it has a `.normal` list, and no glob matches.
    pub fn unclassed(c: Config, path: []const u8) bool {
        return c.normal != null and c.classify(path).glob == null;
    }
};

/// A file's class, and the glob of complexity.zon that gave it.
pub const Classed = struct {
    class: Class,
    /// Null when no glob matches the file: it is normal by default.
    glob: ?[]const u8 = null,
};

/// The file as written.
const File = struct {
    gnarl: ?[]const u8 = null,
    hot: []const []const u8 = &.{},
    normal: ?[]const []const u8 = null,
    cold: []const []const u8 = &.{},
    exclude: []const []const u8 = &.{},
    thresholds: struct {
        hot: Overrides = .{},
        normal: Overrides = .{},
        cold: Overrides = .{},
        tests: Overrides = .{},
    } = .{},
};

const Overrides = struct {
    cyclomatic: ?Limit = null,
    cognitive: ?Limit = null,
    lines: ?Limit = null,
    nesting: ?Limit = null,
    params: ?Limit = null,
    params_weighted: ?Limit = null,
};

/// Why a file that parses cannot be used, and where in it, both from 1,
/// when it is one place.
pub const Problem = struct { message: []const u8, line: ?u32 = null, column: ?u32 = null };

/// Reads `source`. On `error.ParseZon`, `diagnostics` says what is wrong
/// where; on `error.Invalid`, `problem` does. Allocated with `arena`.
pub fn parse(
    gpa: Allocator,
    arena: Allocator,
    source: [:0]const u8,
    diagnostics: *std.zon.parse.Diagnostics,
    problem: *Problem,
) error{ OutOfMemory, ParseZon, Invalid }!Config {
    const file = try std.zon.parse.fromSlice(File, .{ .gpa = gpa, .arena = arena, .source = source, .diagnostics = diagnostics });
    var config: Config = .{ .hot = file.hot, .normal = file.normal, .cold = file.cold, .exclude = file.exclude };
    problem.* = .{ .message = "" };
    inline for (.{ "hot", "cold", "exclude" }) |list| try checkGlobs(gpa, arena, source, list, @field(file, list), problem);
    try checkGlobs(gpa, arena, source, "normal", file.normal orelse &.{}, problem);
    config.gnarl = try release(arena, file.gnarl, problem);
    inline for (comptime std.enums.values(Class)) |class| {
        const overrides = @field(file.thresholds, @tagName(class));
        const t = config.classes.getPtr(class);
        inline for (comptime std.enums.values(Metric)) |metric| {
            if (@field(overrides, @tagName(metric))) |limit| {
                try checkLimit(arena, class, metric, limit, problem);
                @field(t, @tagName(metric)) = limit;
            }
        }
    }
    return config;
}

/// Sees that `limit` warns before it is critical.
fn checkLimit(arena: Allocator, class: Class, metric: Metric, limit: Limit, problem: *Problem) error{ OutOfMemory, Invalid }!void {
    const warning = limit.warning orelse return;
    const critical = limit.critical orelse return;
    if (warning < critical) return;
    problem.message = try arena.print("thresholds.{t}.{t}: the warning limit, {d}, is not below the critical one, {d}", .{ class, metric, warning, critical });
    return error.Invalid;
}

/// Sees that a path could be written as each of `globs` is, the list
/// `list` of the file.
fn checkGlobs(gpa: Allocator, arena: Allocator, source: [:0]const u8, list: []const u8, globs: []const []const u8, problem: *Problem) error{ OutOfMemory, Invalid }!void {
    for (globs, 0..) |pattern, i| {
        if (pattern.len > glob.max_len) {
            problem.* = try placeOf(gpa, source, list, i);
            problem.message = try arena.print(".{s}: a glob of {d} bytes: at most {d} are read", .{ list, pattern.len, glob.max_len });
            return error.Invalid;
        }
        const clean = try glob.cleaned(arena, pattern) orelse continue;
        // What is in a directory excluded is excluded with it; a class is
        // given to files.
        const directory = std.mem.endsWith(u8, pattern, "/") and !std.mem.eql(u8, list, "exclude");
        const instead = if (clean.len == 0) "**" else if (directory) try std.mem.concat(arena, u8, &.{ clean, "/**" }) else clean;
        problem.* = try placeOf(gpa, source, list, i);
        problem.message = try arena.print(".{s}: no path is written as \"{s}\" is, so it matches none: write \"{s}\"", .{ list, pattern, instead });
        return error.Invalid;
    }
}

/// Where the string `index` of the list `field` is in `source`, which has
/// it; with no place if it cannot be found again, and no message.
fn placeOf(gpa: Allocator, source: [:0]const u8, field: []const u8, index: usize) Allocator.Error!Problem {
    var tree = try Ast.parse(gpa, source, .{ .mode = .zon });
    defer tree.deinit(gpa);
    var fields_buffer: [2]Ast.Node.Index = undefined;
    var items_buffer: [2]Ast.Node.Index = undefined;
    const file = tree.fullStructInit(&fields_buffer, tree.nodeData(.root).node) orelse return .{ .message = "" };
    for (file.ast.fields) |value| {
        // `.hot = .{`: the name is two tokens before what it is given.
        if (!std.mem.eql(u8, tree.tokenSlice(tree.firstToken(value) - 2), field)) continue;
        const list = tree.fullArrayInit(&items_buffer, value) orelse continue;
        const at = tree.tokenLocation(0, tree.firstToken(list.ast.elements[index]));
        return .{ .message = "", .line = @intCast(at.line + 1), .column = @intCast(at.column + 1) };
    }
    return .{ .message = "" };
}

/// `.gnarl`'s text as a release, or null for none: a whole version, with
/// no pre-release or build part, and not before the first release.
fn release(arena: Allocator, given: ?[]const u8, problem: *Problem) error{ OutOfMemory, Invalid }!?std.SemanticVersion {
    const text = given orelse return null;
    const version = std.SemanticVersion.parse(text) catch null;
    if (version == null or version.?.pre != null or version.?.build != null) {
        problem.message = try arena.print(".gnarl = \"{s}\" is not a release: write one as gnarl --version prints it, three numbers and nothing else", .{text});
        return error.Invalid;
    }
    if (counting.since(version.?) == null) {
        problem.message = try arena.print(".gnarl = \"{s}\" is before every release: the first is 0.1.0", .{text});
        return error.Invalid;
    }
    return version.?;
}

test "an empty file is the defaults: everything normal" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    var problem: Problem = undefined;
    const config = try parse(std.testing.allocator, arena_state.allocator(), ".{}", &diagnostics, &problem);
    try std.testing.expectEqual(.normal, config.classOf("src/scan.zig"));
    try std.testing.expectEqualDeep(Classes.defaults, config.classes);
}

test "globs give the classes; hot wins over cold" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    var problem: Problem = undefined;
    const config = try parse(std.testing.allocator, arena_state.allocator(),
        \\.{
        \\    .hot = .{ "src/scan.zig", "src/fast/**" },
        \\    .cold = .{ "build.zig", "src/**" },
        \\}
    , &diagnostics, &problem);
    try std.testing.expectEqual(.hot, config.classOf("src/scan.zig"));
    try std.testing.expectEqual(.hot, config.classOf("src/fast/deep/a.zig"));
    try std.testing.expectEqual(.cold, config.classOf("src/other.zig"));
    try std.testing.expectEqual(.cold, config.classOf("build.zig"));
    try std.testing.expectEqual(.normal, config.classOf("tools/gen.zig"));
    // No .normal list: a file no glob matches is normal, and not unclassed.
    try std.testing.expectEqual(null, config.classify("tools/gen.zig").glob);
    try std.testing.expect(!config.unclassed("tools/gen.zig"));
}

test "a .normal list: normal after hot and cold, and a file no glob matches is unclassed" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    var problem: Problem = undefined;
    const config = try parse(std.testing.allocator, arena,
        \\.{
        \\    .hot = .{ "src/scan.zig" },
        \\    .normal = .{ "src/**", "build.zig" },
        \\    .cold = .{ "build.zig", "tools/**" },
        \\}
    , &diagnostics, &problem);
    try std.testing.expectEqualDeep(Classed{ .class = .hot, .glob = "src/scan.zig" }, config.classify("src/scan.zig"));
    try std.testing.expectEqualDeep(Classed{ .class = .normal, .glob = "src/**" }, config.classify("src/cli/args.zig"));
    // Cold before normal, as hot before both.
    try std.testing.expectEqualDeep(Classed{ .class = .cold, .glob = "build.zig" }, config.classify("build.zig"));
    try std.testing.expectEqualDeep(Classed{ .class = .cold, .glob = "tools/**" }, config.classify("tools/gen.zig"));
    // Matched by nothing: held to normal's limits, and unclassed.
    try std.testing.expectEqualDeep(Classed{ .class = .normal }, config.classify("bench/run.zig"));
    try std.testing.expect(config.unclassed("bench/run.zig"));
    try std.testing.expect(!config.unclassed("src/scan.zig"));
    try std.testing.expect(!config.unclassed("build.zig"));

    // An empty list asks it too: every file hot or cold.
    const empty = try parse(std.testing.allocator, arena, ".{ .hot = .{\"a.zig\"}, .normal = .{} }", &diagnostics, &problem);
    try std.testing.expect(empty.unclassed("b.zig"));
    try std.testing.expect(!empty.unclassed("a.zig"));
}

test "exclude: globs, read as written" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    var problem: Problem = undefined;
    const config = try parse(std.testing.allocator, arena_state.allocator(), ".{ .exclude = .{ \"test/golden\", \"**/*_gen.zig\" } }", &diagnostics, &problem);
    try std.testing.expectEqual(2, config.exclude.len);
    try std.testing.expectEqualStrings("**/*_gen.zig", config.exclude[1]);
}

test "a glob no path could match is an error that says where, and what to write" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { [:0]const u8, u32, u32, []const u8 }{
        .{ ".{ .exclude = .{\"proj/sub/\"} }", 1, 17, ".exclude: no path is written as \"proj/sub/\" is, so it matches none: write \"proj/sub\"" },
        .{ ".{ .exclude = .{\"./proj/sub\"} }", 1, 17, ".exclude: no path is written as \"./proj/sub\" is, so it matches none: write \"proj/sub\"" },
        .{ ".{ .hot = .{ \"src/a.zig\", \"proj/sub/\" } }", 1, 27, ".hot: no path is written as \"proj/sub/\" is, so it matches none: write \"proj/sub/**\"" },
        .{ ".{\n    .hot = .{\"a.zig\"},\n    .cold = .{\n        \"b.zig\",\n        \"c.zig\",\n        \"./proj/**\",\n    },\n}", 6, 9, ".cold: no path is written as \"./proj/**\" is, so it matches none: write \"proj/**\"" },
        .{ ".{ .normal = .{\"\"} }", 1, 16, ".normal: no path is written as \"\" is, so it matches none: write \"**\"" },
    }) |case| {
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        var problem: Problem = undefined;
        try std.testing.expectError(error.Invalid, parse(std.testing.allocator, arena, case[0], &diagnostics, &problem));
        try std.testing.expectEqualStrings(case[3], problem.message);
        try std.testing.expectEqual(case[1], problem.line);
        try std.testing.expectEqual(case[2], problem.column);
    }
}

test "a glob longer than match reads is an error" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    var problem: Problem = undefined;
    const most = @as([glob.max_len]u8, @splat('*'));
    const fits = try parse(std.testing.allocator, arena, ".{ .cold = .{\"" ++ most ++ "\"} }", &diagnostics, &problem);
    try std.testing.expectEqual(.cold, fits.classOf("src/a.zig"));
    try std.testing.expectError(error.Invalid, parse(std.testing.allocator, arena, ".{ .cold = .{\"" ++ most ++ "*\"} }", &diagnostics, &problem));
    try std.testing.expectEqualStrings(".cold: a glob of 4097 bytes: at most 4096 are read", problem.message);
    try std.testing.expectEqual(14, problem.column);
}

test "a metric named under a class replaces both its limits; the rest keep the defaults" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    var problem: Problem = undefined;
    const config = try parse(std.testing.allocator, arena_state.allocator(),
        \\.{ .thresholds = .{
        \\    .hot = .{ .cyclomatic = .{ .warning = 6 } },
        \\    .normal = .{ .params_weighted = .{ .warning = 6, .critical = 9 } },
        \\} }
    , &diagnostics, &problem);
    try std.testing.expectEqual(Limit{ .warning = 6, .critical = null }, config.classes.hot.cyclomatic);
    try std.testing.expectEqual(Classes.defaults.hot.lines, config.classes.hot.lines);
    try std.testing.expectEqual(Limit{ .warning = 6, .critical = 9 }, config.classes.normal.params_weighted);
    try std.testing.expectEqualDeep(Classes.defaults.cold, config.classes.cold);
}

test "a misspelled field is an error that says where; a warning not below its critical one too" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    var problem: Problem = undefined;
    try std.testing.expectError(error.ParseZon, parse(std.testing.allocator, arena, ".{ .hott = .{\"a.zig\"} }", &diagnostics, &problem));
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.print("{f}", .{diagnostics.fmt("complexity.zon")});
    try std.testing.expect(std.mem.startsWith(u8, out.written(), "complexity.zon:1:5: error: unexpected field 'hott'\n"));

    try std.testing.expectError(error.Invalid, parse(std.testing.allocator, arena, ".{ .thresholds = .{ .cold = .{ .lines = .{ .warning = 90, .critical = 90 } } } }", &diagnostics, &problem));
    try std.testing.expectEqualStrings("thresholds.cold.lines: the warning limit, 90, is not below the critical one, 90", problem.message);
}

test "gnarl: a release, as --version prints it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    var problem: Problem = undefined;
    const config = try parse(std.testing.allocator, arena, ".{ .gnarl = \"0.6.1\" }", &diagnostics, &problem);
    try std.testing.expectEqual(std.SemanticVersion{ .major = 0, .minor = 6, .patch = 1 }, config.gnarl.?);
    try std.testing.expectEqual(null, (try parse(std.testing.allocator, arena, ".{}", &diagnostics, &problem)).gnarl);

    for ([_][]const u8{ "0.6", "v0.6.0", "0.7.0-dev", "0.6.0+abc", "" }) |text| {
        const source = try arena.printSentinel(".{{ .gnarl = \"{s}\" }}", .{text}, 0);
        try std.testing.expectError(error.Invalid, parse(std.testing.allocator, arena, source, &diagnostics, &problem));
        try std.testing.expectEqualStrings(
            try arena.print(".gnarl = \"{s}\" is not a release: write one as gnarl --version prints it, three numbers and nothing else", .{text}),
            problem.message,
        );
    }
    try std.testing.expectError(error.Invalid, parse(std.testing.allocator, arena, ".{ .gnarl = \"0.0.9\" }", &diagnostics, &problem));
    try std.testing.expectEqualStrings(".gnarl = \"0.0.9\" is before every release: the first is 0.1.0", problem.message);
}
