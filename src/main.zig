//! The `gnarl` command: complexity metrics for each function in Zig source.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Ast = std.zig.Ast;

const build_options = @import("build_options");
const test_options = @import("test_options");
const baseline = @import("baseline.zig");
const config = @import("config.zig");
const counting = @import("counting.zig");
const decimal = @import("decimal.zig");
const diff = @import("diff.zig");
const explain = @import("explain.zig");
const fan = @import("fan.zig");
const formats = @import("formats.zig");
const plural = formats.plural;
const measure = @import("measure.zig");
const messages = @import("messages.zig");
const report = @import("report.zig");
const select = @import("select.zig");
const skill = @import("skill.zig");
const Classes = @import("thresholds.zig").Classes;
const utf8 = @import("utf8.zig");
const walk = @import("walk.zig");

/// The command lines gnarl takes: how --help begins, and all a usage
/// error, or gnarl run with nothing, prints of it.
const synopsis =
    \\Usage: gnarl [--exclude <path>]... [--config <file>] [--check]
    \\             [--baseline <file>] [--update-baseline [--dry-run]]
    \\             [--all] [--top <n>] [--function <function>]... [--no-ignore]
    \\             [--format <format>] [--json] <path>...
    \\       gnarl --explain <function>... [<path>...]
    \\       gnarl --diff <ref> [<path>...]
    \\       gnarl --files [--top <n>] <path>...
    \\       gnarl skill [<topic>... | --all | --install <dir>]
    \\       gnarl --version | --help
    \\
;

/// What a usage error prints after saying why: a line that matters should
/// not be the first of a hundred.
const synopsis_and_more = synopsis ++ "\ngnarl --help says more.\n";

/// What --help prints.
const usage = synopsis ++
    \\
    \\Measures every function and test block in each file named, and in
    \\every .zig file under each directory named (. for the current
    \\directory): cyclomatic complexity, cognitive complexity (how hard
    \\it is to follow: each structure 1, and 1 more for each level it sits
    \\in), logical lines, nesting depth and parameters (plain, and weighted
    \\with a type parameter and an anytype counted twice). One row per
    \\function over a threshold, worst first, and a summary of them all;
    \\a number over its warning threshold is marked !, over its critical
    \\one !!. Hidden files and directories, zig-out, zig-pkg and zig-cache
    \\are skipped, and in a git work tree what git ignores and any
    \\repository inside it (a submodule, a clone), unless the file or
    \\directory is named outright. So is a symbolic link: what it leads to
    \\is read where it is.
    \\
    \\gnarl reads only the paths it is given; with none, it prints the
    \\usage above and exits 2.
    \\Two need no path: a function named as path:line, which reads its own
    \\file, and --diff, which reads the files git says changed, in the
    \\whole work tree when no path is given.
    \\
    \\gnarl skill prints what an AI agent needs to work with gnarl: the
    \\loop, the names it gives, what catches agents out, and a line on each
    \\topic. gnarl skill <topic> prints a topic: counts (what each metric
    \\counts, with examples), output (every format's fields) or thresholds
    \\(the limits and complexity.zon). --all prints the whole guide.
    \\--install <dir> writes <dir>/gnarl/SKILL.md, which has the agent run
    \\gnarl skill, so it is never out of date.
    \\
    \\The thresholds depend on the class of code a file is in, hot, normal
    \\or cold, which complexity.zon in the current directory gives by globs,
    \\with any thresholds of its own. With no such file every file is normal.
    \\A file no glob matches is normal too; but with a .normal list, which
    \\names normal code as .hot and .cold name theirs, every file read is to
    \\be in a class, and one in none fails --check and is warned of on every
    \\other run, so a file left off the lists is seen.
    \\Test code is held to the tests class's thresholds whatever its file:
    \\a test block, and a function neither pub nor export that only test
    \\code in its file uses.
    \\Its .exclude globs leave out what they match, as what git ignores is:
    \\not read under a directory named, read when named outright.
    \\Its .gnarl names the release the code is judged by: a gnarl that
    \\counts otherwise will not run --check, and says what moving to it
    \\would change of the baseline; it warns on every other run.
    \\
    \\  --exclude <path>  Skip this file or directory, named as gnarl prints
    \\                    paths: relative to the current directory. May be
    \\                    given more than once.
    \\  --no-ignore       Read what git ignores too.
    \\  --config <file>   Read the classes and thresholds from this file
    \\                    rather than complexity.zon.
    \\  --check           Exit 1 if a function is over a critical threshold,
    \\                    or with a baseline, over its critical limit and
    \\                    above the baseline's number for it: new or worse.
    \\                    With a .normal list, a file read in no class too.
    \\                    Lists only what fails, so a pass prints nothing.
    \\  --baseline <file> The baseline --check holds to, or --update-baseline
    \\                    writes, rather than complexity.baseline (which
    \\                    --check holds to when it is there).
    \\  --update-baseline Write the baseline: each function now over a
    \\                    critical threshold, with its numbers, one a line.
    \\                    What it held of files outside the paths is kept,
    \\                    and a # comment directly above an entry with it.
    \\  --dry-run         With --update-baseline: write nothing, and say what
    \\                    it would change of the baseline there, entry by
    \\                    entry.
    \\  --all             List every function, within its limits or not.
    \\  --top <n>         List at most the n worst.
    \\  --function <function>
    \\                    List only this function, whatever its numbers,
    \\                    named as --explain takes it; its file need not be
    \\                    among the paths. May be given more than once.
    \\  --explain <function>
    \\                    Say why the function scores what it does, metric by
    \\                    metric, rather than report: each construct counted
    \\                    and where, the deepest nesting, the lines left out,
    \\                    each parameter, the regions that carry the cost,
    \\                    and for a function over a limit, the ranges worth
    \\                    lifting out. The function is path:line as the
    \\                    report prints it (or any line inside it), or its
    \\                    name or the end of it (record for Validator.record),
    \\                    looked for in the paths given. path:A-B says what
    \\                    lines A to B of the function around them cost, and
    \\                    about what moving them into a function of their own
    \\                    would leave. May be given more than once.
    \\  --diff <ref>      Rather than report, list each function the change
    \\                    from the commit <ref> to the work tree touched,
    \\                    uncommitted edits and new files included, with its
    \\                    numbers before and after: worse first, then mixed
    \\                    (some up, some down), added, the same, better and
    \\                    removed. With no path, the whole work tree.
    \\  --files           Rather than report functions, list each file: the
    \\                    files it imports (fan-out), the files read that
    \\                    import it (fan-in), the modules it imports, which
    \\                    gnarl does not follow, and its class with the glob
    \\                    that gave it; the most coupled first. Takes --top.
    \\  --format <format> text (the default, a table); md (a Markdown table,
    \\                    for a review); json or xml (every field and all
    \\                    that stderr says, versioned); csv or tsv (a header,
    \\                    then a row per function, or per explained item).
    \\  --json            The same as --format json.
    \\  --                Take each argument after it as a path: -x.zig, say.
    \\
    \\Exit status: 0 if every file was read (and, with --check, nothing
    \\fails it); 1 if --check found what does; 2 on a usage error, a
    \\configuration or baseline that cannot be used or written (or, under
    \\--check, a .gnarl that counts otherwise than this one), a path that
    \\could not be read or holds no .zig file, a file that does not parse,
    \\an --explain that names no function or more than one, or output that
    \\could not be written. The files that could be read are reported
    \\either way.
    \\
;

/// `Ast` offsets are 32-bit.
const max_source_bytes = std.math.maxInt(u32);
const max_config_bytes = 1 << 20;
const max_baseline_bytes = 1 << 28;

/// Says why the file at `path`, read up to `most` bytes, was not.
fn sayUnread(said: *messages.Messages, path: []const u8, err: anyerror, most: usize) std.mem.Allocator.Error!void {
    if (err != error.StreamTooLong) return said.fail(path, "{s}", .{messages.reason(err)});
    try said.fail(path, "not read: it is over {d} MiB, the most gnarl reads of such a file", .{most >> 20});
}

/// An error that ends the run is 2, as every run that could not do its job
/// is: returned from here it would be 1, which says that --check found
/// what fails.
pub fn main(init: std.process.Init) u8 {
    // Streaming, so that when stdout is a file the shell has already
    // written to, the report lands after what is there rather than over it.
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer: Io.File.Writer = .initStreaming(.stdout(), init.io, &stdout_buffer);
    return command(init, &stdout_writer) catch |err| {
        std.debug.print("gnarl: {s}\n", .{messages.reason(err)});
        return 2;
    };
}

/// Does what the command line asks for, and returns the exit status.
fn command(init: std.process.Init, stdout_writer: *Io.File.Writer) !u8 {
    const arena = init.arena.allocator();
    const args = (try init.minimal.args.toSlice(arena))[1..];
    const cwd = Io.Dir.cwd();
    const run = switch (try parseArgs(arena, args)) {
        .run => |run| try settled(arena, init.io, cwd, run),
        else => |asked| return answer(arena, init.io, stdout_writer, asked),
    };
    // Everything said on stderr, kept for the documents that carry it.
    var said: messages.Messages = .{ .arena = arena };
    const settings = try loadConfig(init.gpa, arena, init.io, cwd, run.config, &said) orelse
        return stopEarly(arena, stdout_writer, run, said.items.items);
    const refusal = try judgedOtherwise(arena, run, settings, &said);
    const c: Context = .{
        .gpa = init.gpa,
        .arena = arena,
        .io = init.io,
        .cwd = cwd,
        .run = run,
        .settings = settings,
        .said = &said,
        .stdout_writer = stdout_writer,
    };
    if (refusal) |r| return refuseCheck(c, r);
    try noteOutside(c);
    return switch (run.mode()) {
        .diff => |ref| runDiff(c, ref),
        .explain => runExplain(c),
        .files => runFiles(c),
        .report => runReport(c),
    };
}

/// `run` with each path given that leads into the current directory as one
/// relative to it, however it was spelled: classes, excludes, the baseline
/// and the functions named are all matched by the path as text.
fn settled(arena: std.mem.Allocator, io: Io, cwd: Io.Dir, run: Run) !Run {
    var out = run;
    inline for (.{ "paths", "excludes" }) |field| {
        const paths = try arena.dupe([]const u8, @field(run, field));
        for (paths) |*path| path.* = try walk.fromBase(arena, io, cwd, path.*);
        @field(out, field) = paths;
    }
    inline for (.{ "explain", "functions" }) |field| {
        const named = try arena.dupe([]const u8, @field(run, field));
        for (named) |*text| if (select.Selector.pathIn(text.*)) |path| {
            text.* = try std.mem.concat(arena, u8, &.{ try walk.fromBase(arena, io, cwd, path), text.*[path.len..] });
        };
        @field(out, field) = named;
    }
    return out;
}

/// Notes each path given that leads out of the current directory, when
/// there is something written from it that would have been expected to
/// reach there.
fn noteOutside(c: Context) !void {
    const what = try writtenFromHere(c) orelse return;
    var given: std.ArrayList([]const u8) = .empty;
    try given.appendSlice(c.arena, c.run.paths);
    for ([_][]const []const u8{ c.run.explain, c.run.functions }) |named| {
        for (named) |text| if (select.Selector.pathIn(text)) |path| try given.append(c.arena, path);
    }
    for (given.items) |path| if (try walk.outside(c.arena, path)) try c.said.add(.{
        .level = .note,
        .path = path,
        .text = try c.arena.print("outside the current directory, which {s} written from: what is there is held to them only where they name it by this path", .{what}),
    });
}

/// What the run holds files to by their paths from the current directory,
/// with its verb; null for nothing.
fn writtenFromHere(c: Context) !?[]const u8 {
    const s = c.settings;
    const globs = s.hot.len + s.cold.len + s.exclude.len > 0 or s.normal != null;
    const baselined = c.run.baselineFlags() or (c.run.check and try exists(c, baseline.default_path));
    if (globs and baselined) return "complexity.zon's globs and the baseline are";
    if (globs) return "complexity.zon's globs are";
    return if (baselined) "the baseline is" else null;
}

fn exists(c: Context, path: []const u8) !bool {
    c.cwd.access(c.io, path, .{}) catch |err| return if (err == error.Canceled) error.Canceled else false;
    return true;
}

/// A command that is not a run: the usage, the version, the skill, or why
/// the command line cannot be run.
fn answer(arena: std.mem.Allocator, io: Io, stdout_writer: *Io.File.Writer, asked: Command) u8 {
    var installed: []const u8 = "";
    switch (asked) {
        .run => unreachable,
        .help, .version => {},
        .skill => |what| if (what == .install) {
            installed = skill.install(arena, io, what.install) catch |err| {
                std.debug.print("gnarl: {s}: {t}\n", .{ what.install, err });
                return 2;
            };
        },
        .usage_error => |message| {
            if (message.len > 0) std.debug.print("gnarl: {s}\n\n", .{message});
            std.debug.print("{s}", .{synopsis_and_more});
            return 2;
        },
    }
    writeAnswer(&stdout_writer.interface, asked, installed) catch |err| return closedEarly(err, stdout_writer, 0);
    return 0;
}

/// Writes what was `asked` for: of the skill, the stub's path when it was
/// `installed`, or what of the guide was named.
fn writeAnswer(out: *Io.Writer, asked: Command, installed: []const u8) Io.Writer.Error!void {
    switch (asked) {
        .run, .usage_error => unreachable,
        .help => try out.writeAll(usage),
        .version => try out.print("gnarl {s}\n", .{build_options.version}),
        .skill => |what| switch (what) {
            // Without the blank line under it in the guide, before the first topic.
            .short => try out.writeAll(skill.short[0 .. skill.short.len - 1]),
            .all => try out.writeAll(skill.text),
            // Checked when parsed. A blank line between two, as in the guide.
            .topics => |wanted| for (wanted, 0..) |name, i| {
                if (i > 0) try out.writeByte('\n');
                try out.print("{s}\n", .{std.mem.trimEnd(u8, skill.topicOf(name).?, "\n")});
            },
            .install => try out.print("{s}\n", .{installed}),
        },
    }
    try out.flush();
}

/// What every kind of run reads from and writes to.
const Context = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: Io,
    cwd: Io.Dir,
    run: Run,
    settings: config.Config,
    /// Everything said on stderr, kept for the documents that carry it.
    said: *messages.Messages,
    stdout_writer: *Io.File.Writer,

    fn out(c: Context) *Io.Writer {
        return &c.stdout_writer.interface;
    }

    /// The configuration file read, or looked for: what a message about
    /// it names.
    fn configPath(c: Context) []const u8 {
        return c.run.config orelse config.default_path;
    }

    /// Flushes what was written, and returns `status`: a reader that
    /// stopped early is no failure.
    fn finish(c: Context, status: u8) !u8 {
        c.out().flush() catch |err| return closedEarly(err, c.stdout_writer, status);
        return status;
    }

    /// 2 when anything went wrong, else `otherwise`.
    fn exitStatus(c: Context, otherwise: u8) u8 {
        return if (c.said.errors() > 0) 2 else otherwise;
    }

    /// `source` parsed, or null when it does not parse: where and why is
    /// said, under `label`. Every source is mended here first, so every
    /// name and piece of it in a report is UTF-8.
    fn parse(c: Context, label: []const u8, source: [:0]u8) !?Ast {
        utf8.mend(source);
        var tree = try Ast.parse(c.gpa, source, .{});
        if (tree.errors.len == 0) return tree;
        // Freed however saying the errors goes.
        defer tree.deinit(c.gpa);
        try sayParseErrors(c.said, label, &tree);
        return null;
    }

    /// The file at `path`, read into `scratch` and parsed; null when it
    /// cannot be read or does not parse, which is said.
    fn readTree(c: Context, scratch: std.mem.Allocator, path: []const u8) !?Ast {
        const source = c.cwd.readFileAllocOptions(c.io, path, scratch, .limited(max_source_bytes), .of(u8), 0) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => {
                try sayUnread(c.said, path, err, max_source_bytes);
                return null;
            },
        };
        return c.parse(path, source);
    }
};

/// The files the paths name, and the file of each function named by
/// `path:line`, which needs no path besides. Sorted, each once; what
/// cannot be read is said.
fn collectFiles(c: Context, selectors: []const select.Selector) ![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    try paths.appendSlice(c.arena, c.run.paths);
    for (selectors) |s| switch (s) {
        .at => |at| try paths.append(c.arena, at.path),
        .name => {},
    };
    var files: std.ArrayList([]const u8) = .empty;
    for (paths.items) |arg| try collectPath(c, arg, &files);
    walk.sortUnique(&files);
    return nameable(c, []const u8, files.items);
}

/// Of `files`, paths or a diff's files, those whose path is UTF-8, which a
/// document can name; each other is said, and not read.
fn nameable(c: Context, comptime File: type, files: []const File) ![]const File {
    var out: std.ArrayList(File) = .empty;
    for (files) |file| {
        const path: []const u8 = if (File == diff.File) file.path else file;
        if (std.unicode.utf8ValidateSlice(path)) {
            try out.append(c.arena, file);
        } else try c.said.fail(path, "not read: its path is not UTF-8 (each ? is a byte that is not), so no report can name it; rename it, or --exclude it", .{});
    }
    return out.items;
}

fn collectPath(c: Context, arg: []const u8, files: *std.ArrayList([]const u8)) !void {
    const before = files.items.len;
    const errors = c.said.errors();
    walk.collect(c.arena, c.io, c.cwd, arg, .{ .paths = c.run.excludes, .globs = c.settings.exclude }, files, c.said, .{ .git = !c.run.no_ignore }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return c.said.fail(arg, "{s}", .{messages.reason(err)}),
    };
    // Listing nothing would read exactly like a directory with no
    // functions in it, unless what kept it from being listed was said.
    if (files.items.len == before and c.said.errors() == errors) {
        try c.said.fail(arg, "no .zig file to read (hidden files and directories, zig-out, zig-pkg, zig-cache, excluded paths and what git ignores are skipped)", .{});
    }
}

/// What `readFiles` read.
const Measured = struct {
    /// How many files were measured.
    files: usize = 0,
    /// The files measured that are in no class, when complexity.zon asks
    /// that each be in one.
    unclassed: []const []const u8 = &.{},
};

/// Reads and parses each of `files` and hands each tree to `sink.file`,
/// with the file's class and memory freed before the next file is read.
fn readFiles(c: Context, files: []const []const u8, sink: anytype) !Measured {
    var file_arena: std.heap.ArenaAllocator = .init(c.gpa);
    defer file_arena.deinit();
    var measured: usize = 0;
    var unclassed: std.ArrayList([]const u8) = .empty;
    for (files) |path| {
        _ = file_arena.reset(.retain_capacity);
        var tree = try c.readTree(file_arena.allocator(), path) orelse continue;
        defer tree.deinit(c.gpa);
        measured += 1;
        if (c.settings.unclassed(path)) try unclassed.append(c.arena, path);
        try sink.file(file_arena.allocator(), path, &tree, c.settings.classify(path));
    }
    return .{ .files = measured, .unclassed = unclassed.items };
}

/// Warns of the `unclassed` files read: in no class when complexity.zon's
/// `.normal` list asks that each be in one. `--check` fails them instead.
fn warnUnclassed(c: Context, unclassed: []const []const u8) !void {
    if (unclassed.len == 0) return;
    const one = unclassed.len == 1;
    try c.said.add(.{
        .level = .warning,
        .path = c.configPath(),
        .text = try c.arena.print("{d} file{s} read {s} in no class (no glob of .hot, .normal or .cold matches {s}): held to normal's limits for now, and --check fails {s}; add {s} to the class it belongs in", .{
            unclassed.len, plural(unclassed.len), if (one) "is" else "are", if (one) "it" else "them", if (one) "it" else "them", if (one) "it" else "each",
        }),
        .more = unclassed,
    });
}

/// What `readFiles` hands each tree to for --explain: the search for the
/// functions named.
const ExplainSink = struct {
    search: *explain.Search,
    arena: std.mem.Allocator,
    classes: Classes,

    pub fn file(s: ExplainSink, scratch: std.mem.Allocator, path: []const u8, tree: *const Ast, classed: config.Classed) !void {
        try s.search.file(s.arena, scratch, path, tree, classed.class, s.classes);
    }
};

/// What `readFiles` hands each tree to for the report: a row per
/// function, each held to its class.
const ReportSink = struct {
    rows: *std.ArrayList(report.Row),
    arena: std.mem.Allocator,

    pub fn file(s: ReportSink, scratch: std.mem.Allocator, path: []const u8, tree: *const Ast, classed: config.Classed) !void {
        try measure.file(s.arena, scratch, path, tree, classed.class, s.rows);
    }
};

/// What `readFiles` hands each tree to for --files: what each file
/// imports, and its class.
const FanSink = struct {
    files: *std.ArrayList(fan.File),
    arena: std.mem.Allocator,

    pub fn file(s: FanSink, _: std.mem.Allocator, path: []const u8, tree: *const Ast, classed: config.Classed) !void {
        var f = try fan.of(s.arena, path, tree);
        f.class = classed.class;
        // An escape in complexity.zon can spell any byte.
        f.glob = if (classed.glob) |glob| try utf8.mended(s.arena, glob) else null;
        try s.files.append(s.arena, f);
    }
};

/// `--files`: each file's imports, the files read that import it, and its
/// class.
fn runFiles(c: Context) !u8 {
    const files = try collectFiles(c, &.{});
    var found: std.ArrayList(fan.File) = .empty;
    try warnUnclassed(c, (try readFiles(c, files, FanSink{ .files = &found, .arena = c.arena })).unclassed);
    try fan.link(c.arena, found.items);
    fan.sort(found.items);
    const status = c.exitStatus(0);
    fan.write(c.out(), c.run.format, found.items, .{ .version = build_options.version, .top = c.run.top, .messages = c.said.items.items }) catch |err| return closedEarly(err, c.stdout_writer, status);
    return c.finish(status);
}

/// `--explain`: why each function named scores what it does.
fn runExplain(c: Context) !u8 {
    var search: explain.Search = try .init(c.arena, c.run.explain);
    const files = try collectFiles(c, search.selectors);
    try warnUnclassed(c, (try readFiles(c, files, ExplainSink{ .search = &search, .arena = c.arena, .classes = c.settings.classes })).unclassed);
    const found = try search.results(c.arena, c.said);
    const status = c.exitStatus(0);
    explain.write(c.out(), c.run.format, found.explanations, .{ .version = build_options.version, .messages = c.said.items.items }) catch |err| return closedEarly(err, c.stdout_writer, status);
    return c.finish(status);
}

/// The report: a row per function, worst first, and with --check, whether
/// any is over what it may be.
fn runReport(c: Context) !u8 {
    // A baseline is read only to check against it.
    const held: ?Held = if (c.run.check) switch (try loadBaseline(c.arena, c.io, c.cwd, c.run.baseline, c.said)) {
        .none => null,
        .held => |h| h,
        .failed => return stopEarly(c.arena, c.stdout_writer, c.run, c.said.items.items),
    } else null;
    const m = try measureRows(c);
    const check = try runCheck(c, m, held);
    // --check fails a file in no class; every other run warns of it.
    if (!c.run.check) try warnUnclassed(c, m.measured.unclassed);
    const listed = try report.list(c.arena, m.rows, try listing(c, m.rows, m.picks, m.read.files, check));
    if (c.run.update_baseline) try updateBaseline(c, m);
    const status = c.exitStatus(if (check.failed) 1 else 0);
    writeReport(c, m, listed, check) catch |err| return closedEarly(err, c.stdout_writer, status);
    if (check.failures.len > 0) sayFailures(check);
    if (check.unclassed.len > 0) sayUnclassed(c.configPath(), check.unclassed);
    return status;
}

fn writeReport(c: Context, m: Measurement, listed: report.Listed, check: report.Check) Io.Writer.Error!void {
    try report.write(c.out(), c.run.format, m.rows, listed, .{
        .version = build_options.version,
        .files = m.measured.files,
        .classes = c.settings.classes,
        .check = check,
        .messages = c.said.items.items,
    });
    try c.out().flush();
}

/// The functions of a report's run, measured and ranked.
const Measurement = struct {
    /// Worst first.
    rows: []const report.Row,
    measured: Measured,
    /// The files read and the paths given.
    read: baseline.Read,
    /// Whether something named, or in a directory named, could not be
    /// read.
    unread: bool,
    /// The functions --function names.
    picks: []const select.Selector,
};

/// Reads the files the paths and --function name, and measures and ranks
/// every function in them.
fn measureRows(c: Context) !Measurement {
    const picks = try c.arena.alloc(select.Selector, c.run.functions.len);
    for (c.run.functions, picks) |text, *p| p.* = try select.Selector.parse(c.arena, text);
    const files = try collectFiles(c, picks);
    var rows: std.ArrayList(report.Row) = .empty;
    const measured = try readFiles(c, files, ReportSink{ .rows = &rows, .arena = c.arena });
    try report.rank(c.arena, rows.items, c.settings.classes);
    return .{
        .rows = rows.items,
        .measured = measured,
        .read = .{ .files = files, .roots = try cleaned(c.arena, c.run.paths) },
        .unread = c.said.errors() > 0,
        .picks = picks,
    };
}

/// Which of the ranked `rows` the report lists: --all, --top, and the
/// functions --function picks, saying which pick none.
fn listing(c: Context, rows: []const report.Row, picks: []const select.Selector, files: []const []const u8, check: report.Check) !report.Listing {
    var l: report.Listing = .{ .all = c.run.all, .top = c.run.top };
    if (check.asked) l.failing = try report.failingRows(c.arena, rows, check.failures);
    if (picks.len == 0) return l;
    const picked = try select.pick(c.arena, rows, picks);
    for (picked.unmatched) |s| switch (picks[s]) {
        // A file that could not be read has been said already.
        .at => |at| if (contains(files, at.path)) {
            try c.said.add(.{ .level = .@"error", .path = at.path, .line = at.line, .text = at.missing() });
        },
        .name => try c.said.fail(c.run.functions[s], "no function by that name in the files read", .{}),
    };
    l.picked = picked.picked;
    return l;
}

/// What --check finds, held to the baseline if there is one: functions
/// over what they may be, and files in no class. With no --check, only
/// how many functions are over a critical threshold.
fn runCheck(c: Context, m: Measurement, held: ?Held) !report.Check {
    var check: report.Check = .{ .asked = c.run.check, .critical = report.countCritical(m.rows) };
    if (!c.run.check) return check;
    const r = try baseline.ratchet(c.arena, m.rows, c.settings.classes, if (held) |h| h.base else null, m.read);
    check.unclassed = m.measured.unclassed;
    check.failed = r.failures.len > 0 or check.unclassed.len > 0;
    check.failures = r.failures;
    check.improved = r.improved;
    check.unneeded = r.unneeded;
    check.gone = r.gone;
    const h = held orelse return check;
    check.baseline = h.path;
    try sayBaselineNotes(c, h.path, r);
    return check;
}

/// What in the baseline at `path` --update-baseline would change: entries
/// to tighten, to drop as within their limits, and to drop as gone.
fn sayBaselineNotes(c: Context, path: []const u8, r: baseline.Ratchet) !void {
    if (r.improved > 0) try c.said.add(.{ .level = .note, .path = path, .text = try c.arena.print("{d} baselined function{s} {s} under the baseline's numbers now; gnarl --update-baseline tightens it", .{
        r.improved, plural(r.improved), if (r.improved == 1) "is" else "are",
    }) });
    if (r.unneeded > 0) try c.said.add(.{ .level = .note, .path = path, .text = try c.arena.print("{d} baselined function{s} {s} within {s} limits now; gnarl --update-baseline drops {s}", .{
        r.unneeded, plural(r.unneeded), if (r.unneeded == 1) "is" else "are", if (r.unneeded == 1) "its" else "their", if (r.unneeded == 1) "it" else "them",
    }) });
    if (r.gone > 0) try c.said.add(.{ .level = .note, .path = path, .text = try c.arena.print("{d} baselined function{s} {s} gone (renamed, moved or deleted); gnarl --update-baseline drops {s}", .{
        r.gone, plural(r.gone), if (r.gone == 1) "is" else "are", if (r.gone == 1) "it" else "them",
    }) });
}

/// `--diff ref`: each function the change touched, before and after. With
/// no path, git's whole work tree: what git lists is all that is read.
fn runDiff(c: Context, ref: []const u8) !u8 {
    const changed = try nameable(c, diff.File, try diff.changedFiles(c.arena, c.io, ref, c.run.paths, .{ .paths = c.run.excludes, .globs = c.settings.exclude }, c.said) orelse &.{});
    var file_arena: std.heap.ArenaAllocator = .init(c.gpa);
    defer file_arena.deinit();
    var blobs: diff.Blobs = .{ .io = c.io };
    defer blobs.stop();
    var collected: diff.Collected = .{};
    var unclassed: std.ArrayList([]const u8) = .empty;
    for (changed) |file| {
        _ = file_arena.reset(.retain_capacity);
        try diffFile(c, file_arena.allocator(), ref, file, &blobs, &collected);
        if (!file.removed and c.settings.unclassed(file.path)) try unclassed.append(c.arena, file.path);
    }
    try warnUnclassed(c, unclassed.items);
    const touched = try diff.pairMoves(c.arena, &collected);
    diff.sort(touched);
    const status = c.exitStatus(0);
    diff.write(c.out(), c.run.format, touched, .{
        .version = build_options.version,
        .ref = try utf8.mended(c.arena, ref),
        .files = changed.len,
        .classes = c.settings.classes,
        .messages = c.said.items.items,
    }) catch |err| return closedEarly(err, c.stdout_writer, status);
    return c.finish(status);
}

/// The functions `file` had at `ref` and has now, compared, appended to
/// `touched`; nothing when a side cannot be read or parsed, which is said.
fn diffFile(c: Context, scratch: std.mem.Allocator, ref: []const u8, file: diff.File, blobs: *diff.Blobs, touched: *diff.Collected) !void {
    var before: ?Ast = null;
    defer if (before) |*t| t.deinit(c.gpa);
    if (file.old) |blob| {
        const source = try blobs.read(scratch, blob) orelse
            return c.said.fail(file.path, "git could not show it as it was at {s}", .{ref});
        before = try c.parse(try c.arena.print("{s}:{s}", .{ ref, file.path }), source) orelse return;
    }
    var after: ?Ast = null;
    defer if (after) |*t| t.deinit(c.gpa);
    if (!file.removed) after = try c.readTree(scratch, file.path) orelse return;
    try diff.compareFile(c.arena, scratch, file.path, if (before) |*t| t else null, if (after) |*t| t else null, c.settings.classOf(file.path), c.settings.classes, touched);
}

/// When a configuration or baseline cannot be used, a document that
/// carries everything still says so on stdout: the one the run would have
/// written, with nothing measured.
fn stopEarly(arena: std.mem.Allocator, stdout_writer: *Io.File.Writer, run: Run, said: []const messages.Message) !u8 {
    const status: u8 = 2;
    if (run.format != .json and run.format != .xml) return status;
    var stopped = run;
    if (run.diff) |ref| stopped.diff = try utf8.mended(arena, ref);
    writeNothing(&stdout_writer.interface, stopped, said) catch |err| return closedEarly(err, stdout_writer, status);
    return status;
}

/// Writes the document of `run`, whose text is mended, with nothing in it
/// but what was `said`.
fn writeNothing(out: *Io.Writer, run: Run, said: []const messages.Message) Io.Writer.Error!void {
    const version = build_options.version;
    switch (run.mode()) {
        .diff => |ref| try diff.write(out, run.format, &.{}, .{ .version = version, .ref = ref, .files = 0, .classes = .defaults, .messages = said }),
        .explain => try explain.write(out, run.format, &.{}, .{ .version = version, .messages = said }),
        .files => try fan.write(out, run.format, &.{}, .{ .version = version, .messages = said }),
        .report => try report.write(out, run.format, &.{}, .{ .rows = &.{} }, .{ .version = version, .files = 0, .classes = .defaults, .check = .{ .asked = run.check }, .messages = said }),
    }
    try out.flush();
}

const Held = struct {
    path: []const u8,
    base: baseline.Baseline,
    /// The file's bytes.
    text: []const u8,
};

/// The baseline in the file `named`, or in complexity.baseline if there
/// is one. `failed` when the file cannot be used: why is said in `said`.
fn loadBaseline(arena: std.mem.Allocator, io: Io, dir: Io.Dir, named: ?[]const u8, said: *messages.Messages) (std.mem.Allocator.Error || Io.Cancelable)!union(enum) { none, held: Held, failed } {
    const path = named orelse baseline.default_path;
    const text = dir.readFileAlloc(io, path, arena, .limited(max_baseline_bytes)) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => {
            if (err == error.FileNotFound and named == null) return .none;
            try sayUnread(said, path, err, max_baseline_bytes);
            return .failed;
        },
    };
    var problem: baseline.Problem = undefined;
    const base = baseline.parse(arena, text, &problem) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Invalid => {
            try said.add(.{ .level = .@"error", .path = path, .line = problem.line, .text = problem.message });
            return .failed;
        },
    };
    return .{ .held = .{ .path = try utf8.mended(arena, path), .base = base, .text = text } };
}

/// Writes the baseline of `m`'s rows, keeping what the one there holds of
/// files outside what the run read; nothing when it could not read all it
/// was given. Says what it changed of the one there. With --dry-run,
/// writes nothing, and says what it would change, entry by entry.
fn updateBaseline(c: Context, m: Measurement) !void {
    const dry = c.run.dry_run;
    const path = c.run.baseline orelse baseline.default_path;
    if (m.unread) return c.said.fail(path, "not written: a file that could not be read would be left out of it", .{});
    const old = try replaced(c, path);
    const kept: []const baseline.Entry = if (old) |was| try baseline.outside(c.arena, was.base, m.read) else &.{};
    const next = try baseline.next(c.arena, m.rows, kept, if (old) |was| was.base else null);
    var text: Io.Writer.Allocating = .init(c.arena);
    baseline.render(&text.writer, next) catch return error.OutOfMemory;
    if (!dry) replaceFile(c, path, text.written()) catch |err| return c.said.fail(path, "not written: {s}", .{messages.reason(err)});
    try sayWritten(c, path, next.written, kept.len);
    const was = old orelse return;
    try sayReplaced(c, path, try baseline.ratchet(c.arena, m.rows, c.settings.classes, was.base, m.read), .{
        .lost = next.lost,
        .same = std.mem.eql(u8, was.text, text.written()),
        .would = if (dry) try baseline.changes(c.arena, was.base, next, m.rows) else null,
    });
}

/// That `written` functions went into the baseline at `path`, and `kept`
/// of the one there stayed; or with --dry-run, would.
fn sayWritten(c: Context, path: []const u8, written: usize, kept: usize) !void {
    const dry = c.run.dry_run;
    const also = if (kept == 0) "" else try c.arena.print(", and {s} the {d} baselined in {s} outside the paths given", .{
        if (dry) "keep" else "kept", kept, if (kept == 1) "a file" else "files",
    });
    const wrote = if (dry) "--dry-run: nothing written; it would write" else "wrote";
    try c.said.add(.{ .level = .note, .path = path, .text = try c.arena.print("{s} {d} function{s} over a critical threshold{s}", .{ wrote, written, plural(written), also }) });
}

/// Writes `data` as the file at `path`, whole or not at all: beside it
/// first, then in its place. One that is no plain file, or in a directory
/// that takes no new one, is written where it is.
fn replaceFile(c: Context, path: []const u8, data: []const u8) !void {
    const there: ?Io.File.Stat = c.cwd.statFile(c.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => null,
        else => |e| return e,
    };
    const in_place: Io.Dir.WriteFileOptions = .{ .sub_path = path, .data = data };
    if (there) |stat| if (stat.kind != .file) return c.cwd.writeFile(c.io, in_place);
    // What a link leads to is replaced, and not the link.
    const target = if (there == null) path else try c.cwd.realPathFileAlloc(c.io, path, c.arena);
    var beside = c.cwd.createFileAtomic(c.io, target, .{
        .permissions = if (there) |stat| stat.permissions else .default_file,
        .replace = true,
    }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return c.cwd.writeFile(c.io, in_place),
        else => |e| return e,
    };
    defer beside.deinit(c.io);
    try beside.file.writeStreamingAll(c.io, data);
    try beside.replace(c.io);
}

/// A baseline file read: what it holds, and its bytes.
const Was = struct { base: baseline.Baseline, text: []const u8 };

/// The baseline at `path` that --update-baseline replaces. Null when
/// there is none, or it cannot be read, which is said: then what it held
/// of files outside the paths given is lost.
fn replaced(c: Context, path: []const u8) !?Was {
    const lost = "no baselined function of a file outside the paths given is kept";
    const text = c.cwd.readFileAlloc(c.io, path, c.arena, .limited(max_baseline_bytes)) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.FileNotFound => return null,
        else => {
            try c.said.add(.{ .level = .warning, .path = path, .text = try c.arena.print("{s}, so " ++ lost, .{messages.reason(err)}) });
            return null;
        },
    };
    var problem: baseline.Problem = undefined;
    const base = baseline.parse(c.arena, text, &problem) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Invalid => {
            try c.said.add(.{ .level = .warning, .path = path, .line = problem.line, .text = "could not be read, so " ++ lost });
            return null;
        },
    };
    return .{ .base = base, .text = text };
}

/// What of a rewrite the numbers do not show.
const Rewrite = struct {
    /// The entries dropped that had a comment above them.
    lost: []const baseline.Entry,
    /// Whether the file written is, byte for byte, the one replaced.
    same: bool,
    /// Under --dry-run, each entry the rewrite would change.
    would: ?[]const baseline.Change = null,
};

/// What --update-baseline changed of the baseline it replaced, `r` being
/// --check held to that one: how many functions it tightened, raised,
/// added and dropped, naming each raised or added, since --check failed
/// those, how many more moved only where a number holds nothing back, and
/// each comment that went with the function it was above. "no change" is
/// the same file.
fn sayReplaced(c: Context, path: []const u8, r: baseline.Ratchet, rewrite: Rewrite) !void {
    const l = try loosened(c.arena, r.failures);
    const dry = rewrite.would != null;
    var clauses: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ try replacedCounts(c.arena, r, l.raised, l.added), try commentsGone(c.arena, rewrite.lost.len, dry) }) |clause| {
        if (clause.len > 0) try clauses.append(c.arena, clause);
    }
    const what: []const u8 = if (clauses.items.len > 0)
        try std.mem.join(c.arena, "; ", clauses.items)
    else if (rewrite.same) "no change" else "the same functions and numbers, written afresh (its header, order, blank lines or line endings changed)";
    const against = if (dry) "against the baseline there, that would be" else "against the baseline it replaced";
    try c.said.add(.{
        .level = .note,
        .path = path,
        .text = try c.arena.print("{s}: {s}", .{ against, what }),
        .more = if (rewrite.would) |would| try wouldChange(c.arena, would, rewrite.lost) else try didChange(c.arena, l.lines, rewrite.lost),
    });
}

/// How many functions a rewrite tightened, `raised`, `added` and dropped,
/// and how many more moved only where a number holds nothing back; "" for
/// none.
fn replacedCounts(arena: std.mem.Allocator, r: baseline.Ratchet, raised: usize, added: usize) ![]const u8 {
    const counts = [_]struct { []const u8, usize }{
        .{ "tightened", r.improved }, .{ "raised", raised }, .{ "added", added }, .{ "dropped", r.unneeded + r.gone },
    };
    var parts: std.ArrayList([]const u8) = .empty;
    for (counts) |count| if (count[1] > 0) try parts.append(arena, try arena.print("{s} {d}", count));
    const changed = try andList(arena, parts.items);
    if (r.idle == 0) return changed;
    const idle = try arena.print("{d} {s} changed only in numbers within {s} limits, which hold nothing back", .{
        r.idle, if (changed.len > 0) "more" else if (r.idle == 1) "function" else "functions", if (r.idle == 1) "its" else "their",
    });
    return if (changed.len > 0) arena.print("{s}; {s}", .{ changed, idle }) else idle;
}

/// That `lost` comments went with the functions they were above, or under
/// --dry-run, are to; "" for none.
fn commentsGone(arena: std.mem.Allocator, lost: usize, dry: bool) ![]const u8 {
    if (lost == 0) return "";
    const one = lost == 1;
    return arena.print("{d} comment{s} {s} with the function{s} {s} above", .{
        lost, plural(lost), if (dry) "to go" else "went", plural(lost), if (dry) (if (one) "it is" else "they are") else if (one) "it was" else "they were",
    });
}

/// The lines under a rewrite's note: each function raised or added, and
/// each comment that went with an entry dropped.
fn didChange(arena: std.mem.Allocator, loosened_lines: []const []const u8, lost: []const baseline.Entry) ![]const []const u8 {
    var more: std.ArrayList([]const u8) = .empty;
    try more.appendSlice(arena, loosened_lines);
    for (lost) |entry| {
        try more.append(arena, try arena.print("{s}: dropped, and the comment above it:", .{try baseline.named(arena, entry.key)}));
        for (entry.comment) |line| try more.append(arena, try arena.print("  {s}", .{line}));
    }
    return more.items;
}

/// The lines under a dry run's note: each entry it would change, and
/// under one to drop, the comment to go with it, which `lost` holds.
fn wouldChange(arena: std.mem.Allocator, would: []const baseline.Change, lost: []const baseline.Entry) ![]const []const u8 {
    var more: std.ArrayList([]const u8) = .empty;
    for (would) |change| {
        try more.append(arena, try change.describe(arena));
        if (!change.comment) continue;
        for (lost) |entry| if (std.mem.eql(u8, entry.key, change.key)) {
            for (entry.comment) |line| try more.append(arena, try arena.print("  {s}", .{line}));
        };
    }
    return more.items;
}

/// What --update-baseline let grow, from the `failures` of --check held to
/// the baseline it replaced: a line per function, raised (the baseline
/// held it) or added (it did not), and how many of each.
fn loosened(arena: std.mem.Allocator, failures: []const baseline.Failure) !struct { lines: []const []const u8, raised: usize, added: usize } {
    var lines: std.ArrayList([]const u8) = .empty;
    var added: usize = 0;
    var i: usize = 0;
    while (i < failures.len) {
        const f = failures[i];
        added += @intFromBool(f.baselined == null);
        var line: std.ArrayList(u8) = .empty;
        try line.print(arena, "{s}:{d}  {s}: {s} ", .{ f.path, f.line, f.name, if (f.baselined == null) "added at" else "raised to" });
        try grown(arena, &line, f);
        i += 1;
        while (i < failures.len and failures[i].sameFunction(f)) : (i += 1) {
            try line.appendSlice(arena, ", ");
            try grown(arena, &line, failures[i]);
        }
        try lines.append(arena, line.items);
    }
    return .{ .lines = lines.items, .raised = lines.items.len - added, .added = added };
}

/// `f`'s metric and number now, and what the baseline it was held to let
/// it be, appended to `line`.
fn grown(arena: std.mem.Allocator, line: *std.ArrayList(u8), f: baseline.Failure) !void {
    try line.print(arena, "{t} {d}", .{ f.metric, f.value });
    if (f.baselined) |b| if (b > f.limit) return line.print(arena, " (was {d})", .{b});
    try line.print(arena, " (over the critical limit {d})", .{f.limit});
}

/// `items` as a phrase: `a`, `a and b`, `a, b and c`; "" for none.
fn andList(arena: std.mem.Allocator, items: []const []const u8) ![]const u8 {
    if (items.len <= 1) return if (items.len == 0) "" else items[0];
    const head = try std.mem.join(arena, ", ", items[0 .. items.len - 1]);
    return arena.print("{s} and {s}", .{ head, items[items.len - 1] });
}

/// Each of `paths` cleaned, as `walk.collect` cleans the paths it lists.
fn cleaned(arena: std.mem.Allocator, paths: []const []const u8) ![]const []const u8 {
    const out = try arena.alloc([]const u8, paths.len);
    for (paths, out) |path, *clean| clean.* = try std.Io.Dir.path.resolveAlloc(arena, &.{path});
    return out;
}

/// Says on stderr, after the report, each file --check fails for being in
/// no class, which the `.normal` list of the configuration at
/// `config_path` asks of each.
fn sayUnclassed(config_path: []const u8, unclassed: []const []const u8) void {
    const one = unclassed.len == 1;
    std.debug.print("gnarl: --check: {d} file{s} in no class ({s} has a .normal list, and no glob of .hot, .normal or .cold matches {s}); add {s} to the class it belongs in:\n", .{
        unclassed.len, plural(unclassed.len), config_path, if (one) "it" else "them", if (one) "it" else "each",
    });
    for (unclassed) |path| std.debug.print("  {s}\n", .{path});
}

/// Says on stderr what fails --check, after the report: each function and
/// how, held to a baseline, or how many with none, and the --explain to
/// run for the first.
fn sayFailures(check: report.Check) void {
    const first = check.failures[0];
    const n = baseline.functionsFailing(check.failures);
    const path = check.baseline orelse {
        std.debug.print("gnarl: --check: {d} function{s} over a critical threshold; gnarl --explain {f} says why the worst scores what it does\n", .{ n, plural(n), Named{ .path = first.path, .line = first.line } });
        return;
    };
    std.debug.print("gnarl: --check: {d} function{s} fail{s} against {s}:", .{ n, plural(n), if (n == 1) "s" else "", path });
    for (check.failures, 0..) |f, i| {
        if (i > 0 and check.failures[i - 1].sameFunction(f)) {
            std.debug.print("; ", .{});
        } else std.debug.print("\n  {s}:{d}  {s}: ", .{ f.path, f.line, f.name });
        if (f.baselined) |b| {
            if (b > f.limit) {
                std.debug.print("{t} {d}, above its baseline {d}", .{ f.metric, f.value, b });
            } else std.debug.print("{t} {d}, over the critical limit {d}, which its baseline ({d}) was not", .{ f.metric, f.value, f.limit, b });
        } else std.debug.print("{t} {d}, over the critical limit {d}; not in the baseline", .{ f.metric, f.value, f.limit });
    }
    std.debug.print("\ngnarl --explain {f} says why the first scores what it does\n", .{Named{ .path = first.path, .line = first.line }});
}

/// A function as an argument, `path:line`, to paste into a shell: quoted
/// when the path holds what a shell reads otherwise.
const Named = struct {
    path: []const u8,
    line: u32,

    pub fn format(n: Named, w: *Io.Writer) Io.Writer.Error!void {
        const plain = for (n.path) |c| {
            if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "/\\._-+,=@%:", c) == null and c < 0x80) break false;
        } else true;
        if (plain) return w.print("{s}:{d}", .{ n.path, n.line });
        try w.writeByte('\'');
        for (n.path) |c| if (c == '\'') try w.writeAll("'\\''") else try w.writeByte(c);
        try w.print(":{d}'", .{n.line});
    }
};

test Named {
    var buffer: [64]u8 = undefined;
    for ([_][2][]const u8{
        .{ "src/a-b_c.zig", "src/a-b_c.zig:7" },
        .{ "src/ü.zig", "src/ü.zig:7" },
        .{ "my dir/a.zig", "'my dir/a.zig:7'" },
        .{ "it's/$a.zig", "'it'\\''s/$a.zig:7'" },
    }) |case| try std.testing.expectEqualStrings(case[1], try std.mem.print(&buffer, "{f}", .{Named{ .path = case[0], .line = 7 }}));
}

fn contains(items: []const []const u8, item: []const u8) bool {
    for (items) |i| if (std.mem.eql(u8, i, item)) return true;
    return false;
}

/// The configuration in the file `named`, or in complexity.zon if there is
/// one, or the defaults. Null when the file cannot be used: why is said in
/// `said`.
fn loadConfig(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: Io, dir: Io.Dir, named: ?[]const u8, said: *messages.Messages) (std.mem.Allocator.Error || Io.Cancelable)!?config.Config {
    const path = named orelse config.default_path;
    const source = dir.readFileAllocOptions(io, path, arena, .limited(max_config_bytes), .of(u8), 0) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => {
            if (err == error.FileNotFound and named == null) return .{};
            try sayUnread(said, path, err, max_config_bytes);
            return null;
        },
    };
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    var problem: config.Problem = undefined;
    return config.parse(gpa, arena, source, &diagnostics, &problem) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.ParseZon => {
            for (diagnostics.errors) |e| {
                try said.add(.{ .level = .@"error", .path = path, .line = @intCast(e.loc.line + 1), .column = @intCast(e.loc.column + 1), .text = e.msg });
                for (e.notes) |note| {
                    try said.add(.{ .level = .note, .path = path, .line = @intCast(note.loc.line + 1), .column = @intCast(note.loc.column + 1), .text = note.msg });
                }
            }
            return null;
        },
        error.Invalid => {
            try said.add(.{ .level = .@"error", .path = path, .line = problem.line, .column = problem.column, .text = problem.message });
            return null;
        },
    };
}

/// The release gnarl is, as `gnarl --version` prints it.
const this_release = std.SemanticVersion.parse(build_options.version) catch @compileError("build.zig.zon's version is not a release: " ++ build_options.version);

/// Why --check will not run: the configuration asks for a gnarl that
/// counts otherwise.
const Refusal = struct {
    /// The release asked for.
    asked: std.SemanticVersion,
    /// How it differs from this one, as the message begins.
    asks: []const u8,
};

/// The refusal, when the run stops because the configuration asks for a
/// gnarl that counts otherwise. `--check`, the gate, will not hold code to
/// rules other than the ones it asks for: that is an error, and it stops.
/// Every other run is warned, and goes on.
fn judgedOtherwise(arena: std.mem.Allocator, run: Run, settings: config.Config, said: *messages.Messages) std.mem.Allocator.Error!?Refusal {
    const asked = settings.gnarl orelse return null;
    if (counting.alike(asked, this_release)) return null;
    const asks = if (asked.order(this_release) == .gt)
        try arena.print("asks for gnarl {f}, newer than this one, {s}, which cannot say how it counts", .{ asked, build_options.version })
    else
        try arena.print("asks for gnarl {f}, which counts differently from this one, {s}", .{ asked, build_options.version });
    if (run.check) return .{ .asked = asked, .asks = asks };
    try said.add(.{
        .level = .warning,
        .path = run.config orelse config.default_path,
        .text = try arena.print("{s}: these numbers may not be the ones gnarl {f} gives", .{ asks, asked }),
    });
    return null;
}

/// Refuses --check, exit 2, saying the two ways on, and of the second,
/// what this gnarl makes of the code: whether setting `.gnarl` to it is
/// the whole change, or which entries of the baseline a rewrite changes.
fn refuseCheck(c: Context, refusal: Refusal) !u8 {
    var more: std.ArrayList([]const u8) = .empty;
    try more.append(c.arena, try c.arena.print("run gnarl {f}, or set .gnarl to \"{s}\" and rewrite the baseline with this one: gnarl --update-baseline <path>...", .{ refusal.asked, build_options.version }));
    try more.appendSlice(c.arena, try forecast(c));
    try c.said.add(.{
        .level = .@"error",
        .path = c.configPath(),
        .text = try c.arena.print("{s}: --check holds code only to the gnarl it asks for", .{refusal.asks}),
        .more = more.items,
    });
    return stopEarly(c.arena, c.stdout_writer, c.run, c.said.items.items);
}

/// How many changed entries a refusal names; --dry-run names every one.
const forecast_entries = 20;

/// What this gnarl's --check and --update-baseline would make of the code,
/// in lines for a refusal: nothing is written, and nothing said but these.
/// None when a file or the baseline cannot be read: then there is nothing
/// sure to say.
fn forecast(c: Context) ![]const []const u8 {
    var quiet: messages.Messages = .{ .arena = c.arena, .echo = false };
    var q = c;
    q.said = &quiet;
    const held: ?Held = switch (try loadBaseline(c.arena, c.io, c.cwd, c.run.baseline, &quiet)) {
        .none => null,
        .held => |h| h,
        .failed => return &.{},
    };
    const m = try measureRows(q);
    if (quiet.errors() > 0) return &.{};
    const r = try baseline.ratchet(c.arena, m.rows, c.settings.classes, if (held) |h| h.base else null, m.read);
    var f: Forecast = .{ .failing = baseline.functionsFailing(r.failures), .unclassed = m.measured.unclassed.len };
    if (held) |h| {
        const next = try baseline.next(c.arena, m.rows, try baseline.outside(c.arena, h.base, m.read), h.base);
        var text: Io.Writer.Allocating = .init(c.arena);
        baseline.render(&text.writer, next) catch return error.OutOfMemory;
        f.rewrite = .{
            .path = h.path,
            .same = std.mem.eql(u8, h.text, text.written()),
            .changed = try baseline.changes(c.arena, h.base, next, m.rows),
        };
    }
    return f.lines(c.arena);
}

/// What this gnarl makes of the code a refusal is about.
const Forecast = struct {
    /// How many functions --check fails, as the baseline is.
    failing: usize,
    /// How many files read are in no class, which --check fails.
    unclassed: usize,
    /// What --update-baseline would do to the baseline; null with none.
    rewrite: ?struct {
        path: []const u8,
        /// Whether it would write the file that is there, byte for byte.
        same: bool,
        changed: []const baseline.Change,
    } = null,

    const this = build_options.version;

    fn lines(f: Forecast, arena: std.mem.Allocator) ![]const []const u8 {
        // Past the functions: a file in no class fails whatever they do.
        const passes = if (f.unclassed == 0) "--check passes" else try arena.print("--check fails only the {d} file{s} in no class", .{ f.unclassed, plural(f.unclassed) });
        const whole = if (f.unclassed == 0) ": setting .gnarl is the whole change" else "";
        const fails = try arena.print("--check fails {d} function{s}", .{ f.failing, plural(f.failing) });
        const rewrite = f.rewrite orelse return arena.dupe([]const u8, &.{if (f.failing == 0)
            try arena.print("with gnarl {s}, no function is over a critical threshold, so with no baseline {s}{s}", .{ this, passes, whole })
        else
            try arena.print("with gnarl {s}, {s} over a critical threshold, and there is no baseline to hold {s}: gnarl --update-baseline <path>... writes one", .{ this, fails, if (f.failing == 1) "it" else "them" })});
        const n = rewrite.changed.len;
        // No entry changed is no function failing: each over a critical
        // limit is held at its numbers.
        if (n == 0) return arena.dupe([]const u8, &.{if (rewrite.same)
            try arena.print("with gnarl {s}, --update-baseline leaves {s} as it is and {s}{s}", .{ this, rewrite.path, passes, whole })
        else
            try arena.print("with gnarl {s}, --update-baseline changes no entry of {s}, only how it is written (its header, order, blank lines or line endings), and {s}{s}", .{ this, rewrite.path, passes, whole })});
        var out: std.ArrayList([]const u8) = .empty;
        try out.append(arena, try arena.print("with gnarl {s}, {s} {s} {s} as it is, and --update-baseline changes {d} entr{s} of it:", .{
            this, if (f.failing == 0) passes else fails, if (f.failing == 0) "with" else "against", rewrite.path, n, if (n == 1) "y" else "ies",
        }));
        const shown = @min(n, forecast_entries);
        for (rewrite.changed[0..shown]) |change| try out.append(arena, try arena.print("  {s}", .{try change.describe(arena)}));
        if (n > shown) try out.append(arena, try arena.print("  and {d} more: gnarl --update-baseline --dry-run <path>... names each", .{n - shown}));
        return out.items;
    }
};

/// A reader that stops early, as `gnarl src | head` does, closes the pipe:
/// that ends the output quietly, with the status it would have had. Any
/// other failure to write is said, and is 2.
fn closedEarly(err: Io.Writer.Error, stdout_writer: *const Io.File.Writer, status: u8) u8 {
    const cause = stdout_writer.err orelse err;
    if (cause == error.BrokenPipe) return status;
    std.debug.print("gnarl: stdout: {s}\n", .{messages.reason(cause)});
    return 2;
}

/// Says in `said` where `tree` does not parse and why.
fn sayParseErrors(said: *messages.Messages, path: []const u8, tree: *const Ast) std.mem.Allocator.Error!void {
    for (tree.errors) |parse_error| {
        var message: Io.Writer.Allocating = .init(said.arena);
        tree.renderError(parse_error, &message.writer) catch return error.OutOfMemory;
        const loc = tree.tokenLocation(0, parse_error.token);
        try said.add(.{
            .level = .@"error",
            .path = path,
            .line = @intCast(loc.line + 1),
            .column = @intCast(loc.column + tree.errorOffset(parse_error) + 1),
            .text = message.written(),
        });
    }
}

/// What of the skill `gnarl skill` asks for.
const Skill = union(enum) {
    /// The guide up to its first topic.
    short,
    /// The whole guide.
    all,
    /// These topics, in the order named.
    topics: []const []const u8,
    /// The directory to install the stub under.
    install: []const u8,
};

/// What the command line asks for.
const Command = union(enum) {
    run: Run,
    help,
    version,
    skill: Skill,
    /// Why the command line cannot be run; empty when the usage alone says.
    usage_error: []const u8,
};

const Run = struct {
    paths: []const []const u8 = &.{},
    /// Cleaned, as `walk.collect` cleans the paths it lists.
    excludes: []const []const u8 = &.{},
    format: report.Format = .text,
    /// The configuration file named, if one is.
    config: ?[]const u8 = null,
    check: bool = false,
    /// The functions to explain, as given; none for a report.
    explain: []const []const u8 = &.{},
    all: bool = false,
    top: ?usize = null,
    /// Read what git ignores too.
    no_ignore: bool = false,
    /// The functions the report is to list, as given; none for all.
    functions: []const []const u8 = &.{},
    /// The baseline file named, if one is.
    baseline: ?[]const u8 = null,
    update_baseline: bool = false,
    /// With --update-baseline: write nothing, and say what would change.
    dry_run: bool = false,
    /// The commit to diff the work tree against, if one is given.
    diff: ?[]const u8 = null,
    /// List files and their imports rather than functions.
    files: bool = false,

    /// What a run writes, each a document of its own; the commit is
    /// --diff's.
    const Mode = union(enum) { diff: []const u8, explain, files, report };

    fn mode(r: Run) Mode {
        if (r.diff) |ref| return .{ .diff = ref };
        if (r.explain.len > 0) return .explain;
        return if (r.files) .files else .report;
    }

    /// Whether an option only the report takes is given.
    fn reportOnly(r: Run) bool {
        return r.check or r.all or r.top != null or r.functions.len > 0;
    }

    fn baselineFlags(r: Run) bool {
        return r.baseline != null or r.update_baseline;
    }

    /// Why the options given cannot go together, if they cannot.
    fn conflict(r: Run) ?[]const u8 {
        if (r.explain.len > 0 and (r.reportOnly() or r.baselineFlags())) {
            return "--check, --all, --top, --function, --baseline and --update-baseline are for the report, not --explain";
        }
        if (r.check and r.update_baseline) return "--update-baseline writes the baseline and --check holds to it: one at a time";
        if (r.dry_run and !r.update_baseline) return "--dry-run is for --update-baseline: it says what that would change, and writes nothing";
        if (r.diff != null and (r.no_ignore or r.reportOnly() or r.baselineFlags() or r.explain.len > 0)) {
            return "--diff takes paths, --exclude, --config and --format; not --no-ignore, --check, --explain, the baseline flags, --all, --top or --function";
        }
        if (r.files and r.notForFiles()) {
            return "--files takes paths, --exclude, --no-ignore, --config, --format and --top; not --check, --explain, --diff, the baseline flags, --all or --function";
        }
        if (r.baseline != null and !r.check and !r.update_baseline) return "--baseline is for --check or --update-baseline";
        return null;
    }

    fn notForFiles(r: Run) bool {
        return r.check or r.all or r.functions.len > 0 or r.baselineFlags() or r.explain.len > 0 or r.diff != null;
    }

    /// What is wrong with the first function named by lines no file has;
    /// null when there is none.
    fn mistaken(r: Run, arena: std.mem.Allocator) std.mem.Allocator.Error!?[]const u8 {
        for ([_][]const []const u8{ r.explain, r.functions }) |named| for (named) |text| {
            if (select.Selector.mistake(text)) |what| return try arena.print("{s}: {s}", .{ text, what });
        };
        return null;
    }

    /// Why the run needs a path it was not given, or null when it needs
    /// none. gnarl reads only what it is named, so every run needs one,
    /// but for --diff, which reads what git says changed, and functions
    /// named as `path:line`, each of which names its file. A function
    /// named by its name alone could be in any file, so the first such
    /// is named, with both ways to say where to look.
    fn noPath(r: Run, arena: std.mem.Allocator) std.mem.Allocator.Error!?[]const u8 {
        if (r.paths.len > 0 or r.diff != null) return null;
        const named = if (r.explain.len > 0) r.explain else r.functions;
        for (named) |text| if (try select.Selector.parse(arena, text) == .name) return try noPathFor(arena, text);
        return if (named.len == 0) no_path else null;
    }
};

/// Why a run that names no path is not run.
const no_path = "no path to read: name the files and directories to measure, or . for the current directory";

/// Why a run that names a function by its name alone, and no path, is not
/// run.
fn noPathFor(arena: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error![]const u8 {
    return arena.print("no path to search for '{s}': name the files and directories to search, or . for the current directory, or name '{s}' as path:line", .{ name, name });
}

/// The options that stand alone.
const Flag = enum { @"--json", @"--check", @"--all", @"--no-ignore", @"--update-baseline", @"--dry-run", @"--files" };

/// The options that take a value, as `--top 5` or `--top=5`.
const Option = enum { @"--exclude", @"--top", @"--function", @"--explain", @"--diff", @"--baseline", @"--config", @"--format" };

/// A run as the command line builds it, its lists still growing.
const Parsing = struct {
    run: Run = .{},
    paths: std.ArrayList([]const u8) = .empty,
    excludes: std.ArrayList([]const u8) = .empty,
    explain: std.ArrayList([]const u8) = .empty,
    functions: std.ArrayList([]const u8) = .empty,
    /// Whether `--` has been met: what is after it is paths.
    paths_only: bool = false,

    /// Takes the argument `args[i.*]`, moving `i` past its value when that
    /// is an argument of its own. Returns what the whole command line
    /// comes to when this one settles it.
    fn argument(p: *Parsing, arena: std.mem.Allocator, args: []const []const u8, i: *usize) std.mem.Allocator.Error!?Command {
        const arg = args[i.*];
        if (arg.len == 0) return .{ .usage_error = "a path is empty: name a file or a directory, or . for the current directory" };
        if (p.paths_only or arg.len == 1 or arg[0] != '-') {
            try p.paths.append(arena, arg);
        } else if (std.mem.eql(u8, arg, "--")) {
            p.paths_only = true;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            return .help;
        } else if (std.mem.eql(u8, arg, "--version")) {
            return .version;
        } else if (std.meta.stringToEnum(Flag, arg)) |f| {
            p.flag(f);
        } else if (optionAt(args, i)) |given| {
            if (try p.option(arena, given[0], given[1])) |message| return .{ .usage_error = message };
        } else return .{ .usage_error = try arena.print("unknown option '{s}'", .{arg}) };
        return null;
    }

    fn flag(p: *Parsing, f: Flag) void {
        switch (f) {
            .@"--json" => p.run.format = .json,
            .@"--check" => p.run.check = true,
            .@"--all" => p.run.all = true,
            .@"--no-ignore" => p.run.no_ignore = true,
            .@"--update-baseline" => p.run.update_baseline = true,
            .@"--dry-run" => p.run.dry_run = true,
            .@"--files" => p.run.files = true,
        }
    }

    /// Takes `option`'s `value`; returns why it will not do, if it will
    /// not.
    fn option(p: *Parsing, arena: std.mem.Allocator, o: Option, value: []const u8) std.mem.Allocator.Error!?[]const u8 {
        if (value.len == 0) if (needs(o)) |message| return message;
        switch (o) {
            .@"--exclude" => try p.excludes.append(arena, try std.Io.Dir.path.resolveAlloc(arena, &.{value})),
            .@"--top" => {
                p.run.top = decimal.parse(usize, value) catch 0;
                if (p.run.top == 0) return try arena.print("--top takes how many functions to list, 1 or more, not '{s}'", .{value});
            },
            .@"--function" => try p.functions.append(arena, value),
            .@"--explain" => try p.explain.append(arena, value),
            .@"--diff" => p.run.diff = value,
            .@"--baseline" => p.run.baseline = value,
            .@"--config" => p.run.config = value,
            .@"--format" => p.run.format = std.meta.stringToEnum(report.Format, value) orelse
                return try arena.print("--format takes text, md, json, xml, csv or tsv, not '{s}'", .{value}),
        }
        return null;
    }

    fn done(p: Parsing) Run {
        var run = p.run;
        run.paths = p.paths.items;
        run.excludes = p.excludes.items;
        run.explain = p.explain.items;
        run.functions = p.functions.items;
        return run;
    }
};

/// What to say when `o` is given no value; null for the options whose
/// own message says what they take.
fn needs(o: Option) ?[]const u8 {
    return switch (o) {
        .@"--exclude" => "--exclude needs a path",
        .@"--function" => "--function needs a function: path:line, or a name",
        .@"--explain" => "--explain needs a function: path:line, or a name",
        .@"--diff" => "--diff needs a commit: HEAD, main, a hash",
        .@"--baseline" => "--baseline needs a file",
        .@"--config" => "--config needs a file",
        .@"--top", .@"--format" => null,
    };
}

/// `-h` and `--help`, `--version`, and an unknown option take effect where
/// they stand; anything after them is not read.
fn parseArgs(arena: std.mem.Allocator, args: []const []const u8) std.mem.Allocator.Error!Command {
    // Nothing at all: the usage, and nothing read.
    if (args.len == 0) return .{ .usage_error = "" };
    // A path named skill is ./skill.
    if (std.mem.eql(u8, args[0], "skill")) return parseSkill(arena, args[1..]);
    var p: Parsing = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) if (try p.argument(arena, args, &i)) |answered| return answered;
    const run = p.done();
    if (run.conflict()) |message| return .{ .usage_error = message };
    if (try run.mistaken(arena)) |message| return .{ .usage_error = message };
    if (try run.noPath(arena)) |message| return .{ .usage_error = message };
    return .{ .run = run };
}

/// `gnarl skill`, given what follows `skill`.
fn parseSkill(arena: std.mem.Allocator, args: []const []const u8) std.mem.Allocator.Error!Command {
    const takes = "gnarl skill takes topics, --all or --install <dir>, or nothing";
    if (args.len == 0) return .{ .skill = .short };
    if (std.mem.eql(u8, args[0], "--all")) return if (args.len == 1) .{ .skill = .all } else .{ .usage_error = takes };
    var i: usize = 0;
    if (optionValue(args, &i, "--install")) |dir| {
        if (dir.len == 0) return .{ .usage_error = "--install needs a directory" };
        return if (i + 1 == args.len) .{ .skill = .{ .install = dir } } else .{ .usage_error = takes };
    }
    return parseTopics(arena, args, takes);
}

/// `gnarl skill <topic>...`: each name given must be a topic. `takes` is
/// what to say of an option among them.
fn parseTopics(arena: std.mem.Allocator, args: []const []const u8, takes: []const u8) std.mem.Allocator.Error!Command {
    for (args) |name| {
        if (std.mem.startsWith(u8, name, "-")) return .{ .usage_error = takes };
        if (skill.topicOf(name) == null)
            return .{ .usage_error = try arena.print("skill has no topic named '{s}'; it has {s}", .{ name, try skill.names(arena) }) };
    }
    return .{ .skill = .{ .topics = args } };
}

/// The option `args[i.*]` is, and its value, moving `i` past a value given
/// on its own.
fn optionAt(args: []const []const u8, i: *usize) ?struct { Option, []const u8 } {
    inline for (comptime std.enums.values(Option)) |o| {
        if (optionValue(args, i, @tagName(o))) |value| return .{ o, value };
    }
    return null;
}

/// The value of option `name` if `args[i.*]` is it, given as `name value`
/// or `name=value`; "" when the value is missing. Moves `i` past a value
/// given on its own.
fn optionValue(args: []const []const u8, i: *usize, name: []const u8) ?[]const u8 {
    const arg = args[i.*];
    if (std.mem.eql(u8, arg, name)) {
        i.* += 1;
        return if (i.* < args.len) args[i.*] else "";
    }
    return std.mem.cutPrefix(u8, std.mem.cutPrefix(u8, arg, name) orelse return null, "=");
}

/// What gnarl writes when run in `dir` with `argv`. Free both with
/// `std.testing.allocator`.
pub fn runGnarl(dir: Io.Dir, argv: []const []const u8) !std.process.RunResult {
    return runGnarlIn(dir, argv, null);
}

/// As `runGnarl`, in the environment `environ`; null for the test's own.
fn runGnarlIn(dir: Io.Dir, argv: []const []const u8, environ: ?*const std.process.Environ.Map) !std.process.RunResult {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const exe = try Io.Dir.cwd().realPathFileAlloc(io, test_options.gnarl_exe, gpa);
    defer gpa.free(exe);
    var full: std.ArrayList([]const u8) = .empty;
    defer full.deinit(gpa);
    try full.append(gpa, exe);
    try full.appendSlice(gpa, argv);
    return std.process.run(gpa, io, .{ .argv = full.items, .cwd = .{ .dir = dir }, .environ_map = environ });
}

/// Runs git in `dir`, which must exit 0.
pub fn runGit(arena: std.mem.Allocator, dir: Io.Dir, args: []const []const u8) !void {
    const argv = try std.mem.concat(arena, []const u8, &.{ &.{"git"}, args });
    const r = try std.process.run(arena, std.testing.io, .{ .argv = argv, .cwd = .{ .dir = dir } });
    errdefer std.debug.print("git {s}: {s}\n", .{ args[0], r.stderr });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
}

/// Commits everything in the work tree `dir`, by an author of its own.
pub fn commitAll(arena: std.mem.Allocator, dir: Io.Dir) !void {
    try runGit(arena, dir, &.{ "add", "." });
    try runGit(arena, dir, &.{ "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "commit", "-q", "--no-verify", "-m", "start" });
}

/// Runs gnarl in `dir` and checks how it exits and what it writes.
fn expectRun(dir: Io.Dir, argv: []const []const u8, exit: u8, stdout: []const u8, stderr: []const u8) !void {
    const result = try runGnarl(dir, argv);
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try std.testing.expectEqualStrings(stdout, result.stdout);
    try std.testing.expectEqualStrings(stderr, result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = exit }, result.term);
}

const thresholds_line = "Thresholds for normal code (warning, critical): cyclomatic 10, 15; cognitive 15, 25; lines 50, 100; nesting 4; params 4.\n";

test "a row per function, worst first, from every file read" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "b.zig", .data = "const S = struct {\n    fn m(c: bool) void {\n        if (c) {}\n    }\n};\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "fn f() void {}\ntest \"f\" {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/c.zig", .data = "const x = 1;\n" });

    try expectRun(tmp.dir, &.{ "--all", "." }, 0,
        \\cyclomatic  cognitive  lines  nesting  params  weighted  location  function
        \\       2          1      2        1       1         1    b.zig:2   S.m
        \\       1          0      1        0       0         0    a.zig:1   f
        \\       1          0      1        0       0         0    a.zig:2   test "f"
        \\
        \\3 functions in 3 files: 0 over a critical threshold (!!), 0 more over a warning one (!).
        \\
    ++ thresholds_line ++
        \\Thresholds for test code (warning, critical): cyclomatic -, 20; cognitive -, 35.
        \\
    , "");
}

test "in a git work tree, what git ignores is not read; --no-ignore reads it" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try walk.needGit(arena, io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/_tmp");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/.gitignore", .data = "_tmp/\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/a.zig", .data = "fn a() void {}\n" });
    // Scratch that does not even parse: read, it would fail the run.
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/_tmp/b.zig", .data = "fn b( {}\n" });
    var proj = try tmp.dir.openDir(io, "proj", .{});
    defer proj.close(io);
    try runGit(arena, proj, &.{ "init", "-q" });

    // gnarl walks its own current directory here, as a person running it
    // in a repository does.
    try expectRun(proj, &.{ "--all", "." }, 0,
        \\cyclomatic  cognitive  lines  nesting  params  weighted  location  function
        \\       1          0      1        0       0         0    a.zig:1   a
        \\
        \\1 function in 1 file: 0 over a critical threshold (!!), 0 more over a warning one (!).
        \\
    ++ thresholds_line, "");
    const all = try runGnarl(proj, &.{ "--all", "--no-ignore", "." });
    defer std.testing.allocator.free(all.stdout);
    defer std.testing.allocator.free(all.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, all.term);
    try std.testing.expect(std.mem.startsWith(u8, all.stderr, "gnarl: _tmp" ++ std.Io.Dir.path.sep_str ++ "b.zig:1:7: "));
}

test "a path under the current directory is one path, however it is spelled" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/src");
    try tmp.dir.createDirPath(io, "other");
    // Over hot's limit and within normal's.
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/src/hot.zig", .data = try branchy(arena, "h", 12) });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/src/skipme.zig", .data = "fn s() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other/o.zig", .data = "fn o() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/complexity.zon", .data = ".{ .hot = .{\"src/hot.zig\"}, .exclude = .{\"src/skipme.zig\"}, .thresholds = .{ .hot = .{ .cyclomatic = .{ .warning = 5, .critical = 9 } } } }\n" });
    var proj = try tmp.dir.openDir(io, "proj", .{});
    defer proj.close(io);
    const whole = try proj.realPathFileAlloc(io, ".", arena);
    const src = try std.Io.Dir.path.join(arena, &.{ whole, "src" });
    const hot = try std.Io.Dir.path.join(arena, &.{ whole, "src", "hot.zig" });

    // Whatever each run prints for `src` it prints for the other spellings.
    for ([_][]const []const u8{ &.{"--files"}, &.{"--all"}, &.{"--check"}, &.{ "--format", "json", "--all" } }) |options| {
        const plain = try runGnarl(proj, try std.mem.concat(arena, []const u8, &.{ options, &.{"src"} }));
        defer std.testing.allocator.free(plain.stdout);
        defer std.testing.allocator.free(plain.stderr);
        try std.testing.expect(std.mem.find(u8, plain.stdout, "hot") != null);
        try std.testing.expect(std.mem.find(u8, plain.stdout, "skipme") == null);
        for ([_][]const []const u8{ &.{src}, &.{"../proj/src"}, &.{ "src", hot } }) |given| {
            try expectRun(proj, try std.mem.concat(arena, []const u8, &.{ options, given }), plain.term.exited, plain.stdout, plain.stderr);
        }
    }

    const without = try runGnarl(proj, &.{ "--all", "--format", "csv", "--exclude", hot, "." });
    defer std.testing.allocator.free(without.stdout);
    defer std.testing.allocator.free(without.stderr);
    try std.testing.expect(std.mem.find(u8, without.stdout, "hot.zig") == null);

    // A baseline written by one spelling holds for another, and a function
    // is named by any.
    const written = try runGnarl(proj, &.{ "--update-baseline", src });
    defer std.testing.allocator.free(written.stdout);
    defer std.testing.allocator.free(written.stderr);
    try expectRun(proj, &.{ "--check", "../proj/src" }, 0, "", "");
    const at = try std.mem.concat(arena, u8, &.{ hot, ":1" });
    const explained = try runGnarl(proj, &.{ "--explain", at });
    defer std.testing.allocator.free(explained.stdout);
    defer std.testing.allocator.free(explained.stderr);
    try std.testing.expectStringStartsWith(explained.stdout, "src" ++ std.Io.Dir.path.sep_str ++ "hot.zig:1  h  (hot code)");
    try std.testing.expectEqualStrings("", explained.stderr);
    const listed = try runGnarl(proj, &.{ "--format", "csv", "--function", at });
    defer std.testing.allocator.free(listed.stdout);
    defer std.testing.allocator.free(listed.stderr);
    try std.testing.expect(std.mem.find(u8, listed.stdout, "hot.zig,1,") != null);
    try std.testing.expectEqualStrings("", listed.stderr);

    // What is elsewhere is read, and a note says what does not reach it.
    const noted = "gnarl: ../other: note: outside the current directory, which complexity.zon's globs";
    try expectNote(proj, &.{ "--all", "../other" }, noted ++ " are written from: ");
    try expectNote(proj, &.{ "--check", "../other" }, noted ++ " and the baseline are written from: ");
    try proj.deleteFile(io, "complexity.zon");
    try expectNote(proj, &.{ "--check", "../other" }, "gnarl: ../other: note: outside the current directory, which the baseline is written from: ");
    try expectNote(proj, &.{ "--all", "../other" }, "");
}

/// Runs gnarl in `dir`, which must exit 0 with one line on stderr that
/// starts with `note`, or none when that is "".
fn expectNote(dir: Io.Dir, argv: []const []const u8, note: []const u8) !void {
    const r = try runGnarl(dir, argv);
    defer std.testing.allocator.free(r.stdout);
    defer std.testing.allocator.free(r.stderr);
    try std.testing.expectStringStartsWith(r.stderr, note);
    try std.testing.expectEqual(@intFromBool(note.len > 0), std.mem.countScalar(u8, r.stderr, '\n'));
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
}

test "in a repository git cannot answer for, what it ignores is read, and a warning says so" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try walk.needGit(arena, io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/ignored");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/.gitignore", .data = "ignored/\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/a.zig", .data = "fn a() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/ignored/i.zig", .data = "fn i() void {}\n" });
    var proj = try tmp.dir.openDir(io, "proj", .{});
    defer proj.close(io);
    try runGit(arena, proj, &.{ "init", "-q" });

    // With no git to run, and with one that takes the repository for
    // another user's, as in a container that mounts it.
    var no_git = try std.testing.environ.createMap(arena);
    try no_git.put("PATH", "");
    var not_owned = try std.testing.environ.createMap(arena);
    try not_owned.put("GIT_TEST_ASSUME_DIFFERENT_OWNER", "1");
    try not_owned.put("GIT_CONFIG_NOSYSTEM", "1");
    try not_owned.put("GIT_CONFIG_GLOBAL", "/dev/null");
    const could_not = "gnarl: .: warning: what git ignores is read here too, as git could not say what that is: ";
    for ([_]*const std.process.Environ.Map{ &no_git, &not_owned }, [_][]const u8{ "git did not run: ", "fatal: " }) |environ, why| {
        const r = try runGnarlIn(proj, &.{ "--all", "--format", "csv", "." }, environ);
        defer std.testing.allocator.free(r.stdout);
        defer std.testing.allocator.free(r.stderr);
        try std.testing.expect(std.mem.find(u8, r.stdout, "i.zig,1,") != null);
        try std.testing.expectStringStartsWith(r.stderr, try std.mem.concat(arena, u8, &.{ could_not, why }));
        try std.testing.expectEqual(1, std.mem.countScalar(u8, r.stderr, '\n'));
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);

        // Not asked, git has nothing to say.
        const whole = try runGnarlIn(proj, &.{ "--all", "--no-ignore", "." }, environ);
        defer std.testing.allocator.free(whole.stdout);
        defer std.testing.allocator.free(whole.stderr);
        try std.testing.expectEqualStrings("", whole.stderr);
    }
}

test "a directory that cannot be entered is named, once, and the rest is read" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try walk.needGit(arena, io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/locked/deep");
    try tmp.dir.createDirPath(io, "proj/sub");
    for ([_][]const u8{ "proj/a.zig", "proj/locked/l.zig", "proj/locked/m.zig", "proj/locked/deep/n.zig", "proj/sub/b.zig" }) |sub_path| {
        try tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = "fn f() void {}\n" });
    }
    var proj = try tmp.dir.openDir(io, "proj", .{});
    defer proj.close(io);
    try runGit(arena, proj, &.{ "init", "-q" });
    try commitAll(arena, proj);
    try proj.setFilePermissions(io, "locked", .fromMode(0), .{});
    defer proj.setFilePermissions(io, "locked", .fromMode(0o755), .{}) catch {};
    // Nothing is locked to root, or to one an access list lets in.
    if (proj.access(io, "locked/l.zig", .{})) return error.SkipZigTest else |_| {}

    for ([_][]const []const u8{ &.{ "--all", "." }, &.{ "--all", "--no-ignore", "." } }) |argv| {
        try expectRun(proj, argv, 2,
            \\cyclomatic  cognitive  lines  nesting  params  weighted  location     function
            \\       1          0      1        0       0         0    a.zig:1      f
            \\       1          0      1        0       0         0    sub/b.zig:1  f
            \\
            \\2 functions in 2 files: 0 over a critical threshold (!!), 0 more over a warning one (!).
            \\
        ++ thresholds_line, "gnarl: locked: permission denied\n");
    }
}

/// A function named `name` of `ifs` ifs in a row, cyclomatic one more, and
/// an errdefer, which costs cognitive 1 and cyclomatic nothing: so its
/// cognitive keeps up with its cyclomatic, and it is no flat dispatch.
pub fn branchy(arena: std.mem.Allocator, name: []const u8, ifs: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "fn {s}(c: bool) !void {{\n    errdefer {{}}\n", .{name});
    for (0..ifs) |_| try out.appendSlice(arena, "    if (c) {}\n");
    try out.appendSlice(arena, "}\n");
    return out.items;
}

test "--update-baseline, then --check holds to it: new or worse fails, debt kept passes" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // What fails is listed, ending its row with the function's name, and
    // what does not, is not: a pass prints nothing.
    const Step = struct { source: []const u8, exit: u8, stderr: []const u8, listed: []const u8 = "", unlisted: []const u8 = "" };
    const held_at = try branchy(arena, "f", 16);
    const steps = [_]Step{
        // No baseline yet: any critical crossing fails.
        .{ .source = held_at, .exit = 1, .stderr = "gnarl: --check: 1 function over a critical threshold; gnarl --explain a.zig:1 says why the worst scores what it does\n" },
    };
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = steps[0].source });
    for (steps) |step| {
        const result = try runGnarl(tmp.dir, &.{ "--check", "a.zig" });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqualStrings(step.stderr, result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = step.exit }, result.term);
    }

    // Written: the one function over, with its numbers.
    {
        const result = try runGnarl(tmp.dir, &.{ "--update-baseline", "a.zig" });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
        try std.testing.expectEqualStrings("gnarl: complexity.baseline: note: wrote 1 function over a critical threshold\n", result.stderr);
        const written = try tmp.dir.readFileAlloc(io, "complexity.baseline", arena, .limited(1 << 20));
        try std.testing.expect(std.mem.endsWith(u8, written, "\na.zig\tf\t17\t17\t18\t1\t1\t1\n"));
    }

    const held = [_]Step{
        // Held at its baseline: passes.
        .{ .source = held_at, .exit = 0, .stderr = "" },
        // Worse than its baseline: fails, saying by how much. Its lines
        // rise too, but within their limit, which is allowed.
        .{ .source = try branchy(arena, "f", 18), .exit = 1, .listed = " f\n", .stderr =
        \\gnarl: --check: 1 function fails against complexity.baseline:
        \\  a.zig:1  f: cyclomatic 19, above its baseline 17
        \\gnarl --explain a.zig:1 says why the first scores what it does
        \\
        },
        // A new function over: fails, and is all that is listed; f is held
        // still.
        .{ .source = try std.mem.concat(arena, u8, &.{ held_at, try branchy(arena, "g", 15) }), .exit = 1, .listed = " g\n", .unlisted = " f\n", .stderr =
        \\gnarl: --check: 1 function fails against complexity.baseline:
        \\  a.zig:20  g: cyclomatic 16, over the critical limit 15; not in the baseline
        \\gnarl --explain a.zig:20 says why the first scores what it does
        \\
        },
        // Better than its baseline, still over: passes, and says to tighten.
        .{ .source = try branchy(arena, "f", 15), .exit = 0, .stderr = "gnarl: complexity.baseline: note: 1 baselined function is under the baseline's numbers now; gnarl --update-baseline tightens it\n" },
        // Within every limit now: passes, and says the entry can go.
        .{ .source = try branchy(arena, "f", 10), .exit = 0, .stderr = "gnarl: complexity.baseline: note: 1 baselined function is within its limits now; gnarl --update-baseline drops it\n" },
        // Renamed: a new function over, and the old one gone.
        .{ .source = try branchy(arena, "h", 16), .exit = 1, .listed = " h\n", .stderr =
        \\gnarl: complexity.baseline: note: 1 baselined function is gone (renamed, moved or deleted); gnarl --update-baseline drops it
        \\gnarl: --check: 1 function fails against complexity.baseline:
        \\  a.zig:1  h: cyclomatic 17, over the critical limit 15; not in the baseline
        \\gnarl --explain a.zig:1 says why the first scores what it does
        \\
        },
    };
    for (held) |step| {
        try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = step.source });
        const result = try runGnarl(tmp.dir, &.{ "--check", "a.zig" });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqualStrings(step.stderr, result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = step.exit }, result.term);
        if (step.exit == 0) try std.testing.expectEqualStrings("", result.stdout);
        if (step.listed.len > 0) try std.testing.expect(std.mem.find(u8, result.stdout, step.listed) != null);
        if (step.unlisted.len > 0) try std.testing.expect(std.mem.find(u8, result.stdout, step.unlisted) == null);
    }
}

test "--check: a baselined function of a file gone from a path given is gone too" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "pub fn a() void {}\n" });
    // One function missing from a file read, one whose file is deleted.
    try tmp.dir.writeFile(io, .{ .sub_path = "complexity.baseline", .data = "gone.zig\tparse\t24\t29\t45\t3\t1\t1\na.zig\tmissing\t24\t29\t45\t3\t1\t1\n" });
    try expectRun(tmp.dir, &.{ "--check", "." }, 0, "", "gnarl: complexity.baseline: note: 2 baselined functions are gone (renamed, moved or deleted); gnarl --update-baseline drops them\n");
    // A file named alone speaks for itself only.
    try expectRun(tmp.dir, &.{ "--check", "a.zig" }, 0, "", "gnarl: complexity.baseline: note: 1 baselined function is gone (renamed, moved or deleted); gnarl --update-baseline drops it\n");
    // The documents count both.
    const result = try runGnarl(tmp.dir, &.{ "--check", "--format", "json", "." });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try std.testing.expect(std.mem.find(u8, result.stdout, "\"gone\":2") != null);
}

test "--update-baseline keeps what the baseline holds of files outside the paths given" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = try branchy(arena, "a", 16) });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/b.zig", .data = try branchy(arena, "b", 16) });
    const both = "a.zig\ta\t17\t17\t18\t1\t1\t1\nsub/b.zig\tb\t17\t17\t18\t1\t1\t1\n";
    const Step = struct { args: []const []const u8, stderr: []const u8, holds: []const u8 };
    const steps = [_]Step{
        .{ .args = &.{"."}, .stderr = "gnarl: complexity.baseline: note: wrote 2 functions over a critical threshold\n", .holds = both },
        // a.zig is outside sub: kept as it was.
        .{ .args = &.{"sub"}, .holds = both, .stderr =
        \\gnarl: complexity.baseline: note: wrote 1 function over a critical threshold, and kept the 1 baselined in a file outside the paths given
        \\gnarl: complexity.baseline: note: against the baseline it replaced: no change
        \\
        },
        // sub/b.zig is under ., left out: dropped.
        .{ .args = &.{ ".", "--exclude", "sub" }, .holds = "a.zig\ta\t17\t17\t18\t1\t1\t1\n", .stderr =
        \\gnarl: complexity.baseline: note: wrote 1 function over a critical threshold
        \\gnarl: complexity.baseline: note: against the baseline it replaced: dropped 1
        \\
        },
    };
    for (steps) |step| {
        const result = try runGnarl(tmp.dir, try std.mem.concat(arena, []const u8, &.{ &.{"--update-baseline"}, step.args }));
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqualStrings(step.stderr, result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
        var written = try tmp.dir.readFileAlloc(io, "complexity.baseline", arena, .limited(1 << 20));
        while (std.mem.startsWith(u8, written, "#")) written = written[std.mem.findScalar(u8, written, '\n').? + 1 ..];
        try std.testing.expectEqualStrings(step.holds, written);
    }

    // A baseline that cannot be read is written whole, and says what that
    // loses.
    try tmp.dir.writeFile(io, .{ .sub_path = "complexity.baseline", .data = "# old\na.zig\ta\t17\n" });
    const result = try runGnarl(tmp.dir, &.{ "--update-baseline", "sub" });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqualStrings(
        \\gnarl: complexity.baseline:2: warning: could not be read, so no baselined function of a file outside the paths given is kept
        \\gnarl: complexity.baseline: note: wrote 1 function over a critical threshold
        \\
    , result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
}

test "--update-baseline says what it changed of the baseline it replaced, naming what it let grow" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Each over its cyclomatic limit, 15, at 17; lines 18.
    const held = "# held\na.zig\tf\t17\t17\t18\t1\t1\t1\na.zig\tg\t17\t17\t18\t1\t1\t1\na.zig\th\t17\t17\t18\t1\t1\t1\n";
    // g a line longer, and no more complex.
    const longer = try std.mem.replaceOwned(u8, arena, try branchy(arena, "g", 16), "errdefer {}\n", "errdefer {}\n    _ = c;\n");
    const Step = struct { source: []const []const u8, stderr: []const u8, holds: []const u8 };
    const steps = [_]Step{
        // What --check said to tighten, f, and g's lines up within their
        // limit: counted apart, since a number there holds nothing back.
        .{ .source = &.{ try branchy(arena, "f", 15), longer, try branchy(arena, "h", 16) }, .stderr =
        \\gnarl: complexity.baseline: note: wrote 3 functions over a critical threshold
        \\gnarl: complexity.baseline: note: against the baseline it replaced: tightened 1; 1 more changed only in numbers within its limits, which hold nothing back
        \\
        , .holds = "a.zig\tf\t16\t16\t17\t1\t1\t1\na.zig\tg\t17\t17\t19\t1\t1\t1\na.zig\th\t17\t17\t18\t1\t1\t1\n" },
        // What --check fails is raised (f, past its baseline on one metric
        // and its limit on another) or added (k), each named; g
        // tightened; h, within every limit now, dropped.
        .{ .source = &.{ try branchy(arena, "f", 25), try branchy(arena, "g", 15), try branchy(arena, "h", 10), try branchy(arena, "k", 15) }, .stderr =
        \\gnarl: complexity.baseline: note: wrote 3 functions over a critical threshold
        \\gnarl: complexity.baseline: note: against the baseline it replaced: tightened 1, raised 1, added 1 and dropped 1
        \\  a.zig:1  f: raised to cyclomatic 26 (was 16), cognitive 26 (over the critical limit 25)
        \\  a.zig:60  k: added at cyclomatic 16 (over the critical limit 15)
        \\
        , .holds = "a.zig\tf\t26\t26\t27\t1\t1\t1\na.zig\tg\t16\t16\t17\t1\t1\t1\na.zig\tk\t16\t16\t17\t1\t1\t1\n" },
    };
    try tmp.dir.writeFile(io, .{ .sub_path = "complexity.baseline", .data = held });
    for (steps) |step| {
        try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = try std.mem.concat(arena, u8, step.source) });
        const result = try runGnarl(tmp.dir, &.{ "--update-baseline", "a.zig" });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqualStrings(step.stderr, result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
        var written = try tmp.dir.readFileAlloc(io, "complexity.baseline", arena, .limited(1 << 20));
        while (std.mem.startsWith(u8, written, "#")) written = written[std.mem.findScalar(u8, written, '\n').? + 1 ..];
        try std.testing.expectEqualStrings(step.holds, written);
    }
}

test "--update-baseline writes when every file was read, whatever else went wrong" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = try branchy(arena_state.allocator(), "a", 16) });
    const r = try runGnarl(tmp.dir, &.{ "--update-baseline", "--function", "nope", "a.zig" });
    defer std.testing.allocator.free(r.stdout);
    defer std.testing.allocator.free(r.stderr);
    // The name is an error still.
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, r.term);
    try std.testing.expectEqualStrings(
        \\gnarl: nope: no function by that name in the files read
        \\gnarl: complexity.baseline: note: wrote 1 function over a critical threshold
        \\
    , r.stderr);
    try tmp.dir.access(io, "complexity.baseline", .{});
}

test "--update-baseline replaces the file whole, keeping its permissions and a link to it" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = try branchy(arena, "a", 16) });
    try tmp.dir.createDirPath(io, "ci");
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/held", .data = "" });
    try tmp.dir.setFilePermissions(io, "ci/held", .fromMode(0o640), .{});
    try tmp.dir.symLink(io, "ci/held", "complexity.baseline", .{});
    // Open since before, as a reader part way through it has it.
    const reader = try tmp.dir.openFile(io, "ci/held", .{});
    defer reader.close(io);
    const r = try runGnarl(tmp.dir, &.{ "--update-baseline", "a.zig" });
    defer std.testing.allocator.free(r.stdout);
    defer std.testing.allocator.free(r.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);

    try std.testing.expectEqual(.sym_link, (try tmp.dir.statFile(io, "complexity.baseline", .{ .follow_symlinks = false })).kind);
    const now = try tmp.dir.statFile(io, "ci/held", .{});
    try std.testing.expectEqual(0o640, now.permissions.toMode() & 0o777);
    try std.testing.expect(std.mem.find(u8, try tmp.dir.readFileAlloc(io, "ci/held", arena, .unlimited), "a.zig\ta\t17\t") != null);
    // The one there was not written over, and nothing is left beside it.
    try std.testing.expectEqual(0, (try reader.stat(io)).size);
    var dir = try tmp.dir.openDir(io, "ci", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var files: usize = 0;
    while (try it.next(io)) |_| files += 1;
    try std.testing.expectEqual(1, files);
}

test "--update-baseline keeps a comment above its entry, and says which went with one dropped" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = "# f: one branch per wire code; kept flat on purpose.\na.zig\tf\t17\t17\t18\t1\t1\t1\n";
    const g = "# g: to be split,\n# once its callers are.\na.zig\tg\t17\t17\t18\t1\t1\t1\n";
    const wrote = "gnarl: complexity.baseline: note: wrote 2 functions over a critical threshold\n";
    const both = try std.mem.concat(arena, u8, &.{ try branchy(arena, "f", 16), try branchy(arena, "g", 16) });
    const Step = struct { source: []const u8, was: []const u8, stderr: []const u8, holds: []const u8 };
    const steps = [_]Step{
        // As it would be written: the same file, and only then "no change".
        .{ .source = both, .was = baseline.header ++ f ++ g, .holds = baseline.header ++ f ++ g, .stderr = wrote ++
            "gnarl: complexity.baseline: note: against the baseline it replaced: no change\n" },
        // Out of order, under a note of the file's own: each comment
        // sorts with its entry, and the file's stays under the header.
        .{ .source = both, .was = baseline.header ++ g ++ f ++ "# reviewed each quarter\n", .holds = baseline.header ++ "# reviewed each quarter\n\n" ++ f ++ g, .stderr = wrote ++
            "gnarl: complexity.baseline: note: against the baseline it replaced: the same functions and numbers, written afresh (its header, order, blank lines or line endings changed)\n" },
        // g within its limits now: dropped, and its comment named.
        .{ .source = try std.mem.concat(arena, u8, &.{ try branchy(arena, "f", 16), try branchy(arena, "g", 10) }), .was = baseline.header ++ f ++ g, .holds = baseline.header ++ f, .stderr =
        \\gnarl: complexity.baseline: note: wrote 1 function over a critical threshold
        \\gnarl: complexity.baseline: note: against the baseline it replaced: dropped 1; 1 comment went with the function it was above
        \\  a.zig  g: dropped, and the comment above it:
        \\    # g: to be split,
        \\    # once its callers are.
        \\
        },
    };
    for (steps) |step| {
        try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = step.source });
        try tmp.dir.writeFile(io, .{ .sub_path = "complexity.baseline", .data = step.was });
        const result = try runGnarl(tmp.dir, &.{ "--update-baseline", "a.zig" });
        defer std.testing.allocator.free(result.stdout);
        defer std.testing.allocator.free(result.stderr);
        try std.testing.expectEqualStrings(step.stderr, result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
        try std.testing.expectEqualStrings(step.holds, try tmp.dir.readFileAlloc(io, "complexity.baseline", arena, .limited(1 << 20)));
        // What was written passes --check, comments and all.
        try expectRun(tmp.dir, &.{ "--check", "a.zig" }, 0, "", "");
    }
}

test "a .gnarl that counts otherwise: the refusal says what a rewrite with this gnarl would change" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const this = build_options.version;
    const refused = "gnarl: complexity.zon: asks for gnarl 0.5.0, which counts differently from this one, " ++ this ++ ": --check holds code only to the gnarl it asks for\n" ++
        "  run gnarl 0.5.0, or set .gnarl to \"" ++ this ++ "\" and rewrite the baseline with this one: gnarl --update-baseline <path>...\n";
    const with = "  with gnarl " ++ this ++ ", ";
    const f = "# f: kept flat on purpose.\na.zig\tf\t17\t17\t18\t1\t1\t1\n";
    const sixteen = try branchy(arena, "f", 16);
    // Null for no baseline, or no a.zig that parses.
    const Step = struct { source: ?[]const u8 = null, zon: []const u8 = ".{ .gnarl = \"0.5.0\" }\n", was: ?[]const u8, says: []const u8 };
    const steps = [_]Step{
        // The baseline this gnarl would write: nothing to do but .gnarl.
        .{ .source = sixteen, .was = baseline.header ++ f, .says = with ++ "--update-baseline leaves complexity.baseline as it is and --check passes: setting .gnarl is the whole change\n" },
        // The same entries, written otherwise: no header.
        .{ .source = sixteen, .was = f, .says = with ++ "--update-baseline changes no entry of complexity.baseline, only how it is written (its header, order, blank lines or line endings), and --check passes: setting .gnarl is the whole change\n" },
        // Entries that would move and go, none of them a failure.
        .{ .source = sixteen, .was = baseline.header ++ "a.zig\tf\t19\t17\t18\t2\t1\t1\n# g: why\na.zig\tg\t19\t17\t18\t2\t1\t1\n", .says = with ++ "--check passes with complexity.baseline as it is, and --update-baseline changes 2 entries of it:\n" ++
            "    a.zig  f: cyclomatic 19 -> 17, nesting 2 -> 1\n" ++
            "    a.zig  g: dropped (gone: renamed, moved or deleted), and the comment above it\n" },
        // One that would be raised, which --check fails as the baseline is.
        .{ .source = try branchy(arena, "f", 18), .was = baseline.header ++ f, .says = with ++ "--check fails 1 function against complexity.baseline as it is, and --update-baseline changes 1 entry of it:\n" ++
            "    a.zig  f: cyclomatic 17 -> 19, cognitive 17 -> 19, lines 18 -> 20\n" },
        // No baseline, and a function over: there is one to write.
        .{ .source = sixteen, .was = null, .says = with ++ "--check fails 1 function over a critical threshold, and there is no baseline to hold it: gnarl --update-baseline <path>... writes one\n" },
        // A file in no class fails --check whatever the baseline.
        .{ .source = sixteen, .zon = ".{ .gnarl = \"0.5.0\", .normal = .{\"src/**\"} }\n", .was = baseline.header ++ f, .says = with ++ "--update-baseline leaves complexity.baseline as it is and --check fails only the 1 file in no class\n" },
        // A file that does not parse, or a baseline that cannot be read:
        // nothing sure to say, so only the refusal.
        .{ .source = null, .was = baseline.header ++ f, .says = "" },
        .{ .source = sixteen, .was = "a.zig\tf\t17\n", .says = "" },
    };
    for (steps) |step| {
        try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = step.source orelse "fn f( {}\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "complexity.zon", .data = step.zon });
        tmp.dir.deleteFile(io, "complexity.baseline") catch {};
        if (step.was) |was| try tmp.dir.writeFile(io, .{ .sub_path = "complexity.baseline", .data = was });
        try expectRun(tmp.dir, &.{ "--check", "." }, 2, "", try std.mem.concat(arena, u8, &.{ refused, step.says }));
        // Nothing is written, whatever is said.
        if (step.was) |was| {
            try std.testing.expectEqualStrings(was, try tmp.dir.readFileAlloc(io, "complexity.baseline", arena, .limited(1 << 20)));
        } else try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "complexity.baseline", .{}));
    }

    // More entries than a refusal names: the rest are counted, and
    // --dry-run names each.
    var many: std.ArrayList(u8) = .empty;
    for (0..forecast_entries + 2) |i| try many.print(arena, "a.zig\tgone{d:0>2}\t19\t17\t18\t2\t1\t1\n", .{i});
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "fn a() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "complexity.zon", .data = ".{ .gnarl = \"0.5.0\" }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "complexity.baseline", .data = many.items });
    const result = try runGnarl(tmp.dir, &.{ "--check", "." });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, result.term);
    try std.testing.expect(std.mem.find(u8, result.stderr, "changes 22 entries of it:\n    a.zig  gone00: dropped") != null);
    try std.testing.expect(std.mem.endsWith(u8, result.stderr, "    a.zig  gone19: dropped (gone: renamed, moved or deleted)\n    and 2 more: gnarl --update-baseline --dry-run <path>... names each\n"));
    // json carries the lines, as the refusal's.
    const doc = try runGnarl(tmp.dir, &.{ "--check", "--json", "." });
    defer std.testing.allocator.free(doc.stdout);
    defer std.testing.allocator.free(doc.stderr);
    try std.testing.expect(std.mem.find(u8, doc.stdout, "\"  and 2 more: gnarl --update-baseline --dry-run <path>... names each\"") != null);
}

test "--update-baseline --dry-run writes nothing, and names each entry it would change" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const summary =
        \\cyclomatic  cognitive  lines  nesting  params  weighted  location  function
        \\      17!!       17!    18        1       1         1    a.zig:1   f
        \\      17!!       17!    18        1       1         1    a.zig:20  h
        \\
        \\2 functions in 1 file: 2 over a critical threshold (!!), 0 more over a warning one (!).
        \\
    ++ thresholds_line;
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = try std.mem.concat(arena, u8, &.{ try branchy(arena, "f", 16), try branchy(arena, "h", 16) }) });

    // No baseline: what it would write, and none is made.
    try expectRun(tmp.dir, &.{ "--update-baseline", "--dry-run", "a.zig" }, 0, summary, "gnarl: complexity.baseline: note: --dry-run: nothing written; it would write 2 functions over a critical threshold\n");
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "complexity.baseline", .{}));

    // Over one: f tightened, g gone with its comment, h added, and one of
    // a file outside the path kept.
    const was = baseline.header ++ "a.zig\tf\t19\t17\t18\t2\t1\t1\n# g: why\na.zig\tg\t19\t17\t18\t2\t1\t1\nb.zig\tb\t19\t17\t18\t2\t1\t1\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "complexity.baseline", .data = was });
    const said =
        \\gnarl: complexity.baseline: note: --dry-run: nothing written; it would write 2 functions over a critical threshold, and keep the 1 baselined in a file outside the paths given
        \\gnarl: complexity.baseline: note: against the baseline there, that would be: tightened 1, added 1 and dropped 1; 1 comment to go with the function it is above
        \\  a.zig  f: cyclomatic 19 -> 17, nesting 2 -> 1
        \\  a.zig  g: dropped (gone: renamed, moved or deleted), and the comment above it
        \\    # g: why
        \\  a.zig  h: added at cyclomatic 17, cognitive 17, lines 18, nesting 1, params 1, params_weighted 1
        \\
    ;
    try expectRun(tmp.dir, &.{ "--update-baseline", "--dry-run", "a.zig" }, 0, summary, said);
    try std.testing.expectEqualStrings(was, try tmp.dir.readFileAlloc(io, "complexity.baseline", arena, .limited(1 << 20)));

    // The real run then says the same counts, and a second dry run that
    // nothing is left to change.
    const wrote = try runGnarl(tmp.dir, &.{ "--update-baseline", "a.zig" });
    defer std.testing.allocator.free(wrote.stdout);
    defer std.testing.allocator.free(wrote.stderr);
    try std.testing.expect(std.mem.find(u8, wrote.stderr, "against the baseline it replaced: tightened 1, added 1 and dropped 1; 1 comment went with the function it was above\n") != null);
    try expectRun(tmp.dir, &.{ "--update-baseline", "--dry-run", "a.zig" }, 0, summary,
        \\gnarl: complexity.baseline: note: --dry-run: nothing written; it would write 2 functions over a critical threshold, and keep the 1 baselined in a file outside the paths given
        \\gnarl: complexity.baseline: note: against the baseline there, that would be: no change
        \\
    );
}

test "a baseline that cannot be used stops the run, and says where" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "fn a() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "complexity.baseline", .data = "# fine\na.zig\ta\t1\t1\n" });
    try expectRun(tmp.dir, &.{ "--check", "a.zig" }, 2, "", "gnarl: complexity.baseline:2: fewer than 8 fields: path, name and the six metrics, tab-separated\n");
    try expectRun(tmp.dir, &.{ "--check", "--baseline", "nope", "a.zig" }, 2, "", "gnarl: nope: no such file or directory\n");
    // Not written over a run that could not read every file.
    try expectRun(tmp.dir, &.{ "--update-baseline", "--baseline=b.txt", "a.zig", "missing.zig" }, 2,
        \\1 function in 1 file: 0 over a critical threshold (!!), 0 more over a warning one (!).
        \\1 within limits is not listed; --all lists every function.
        \\
    ++ thresholds_line, "gnarl: missing.zig: no such file or directory\ngnarl: b.txt: not written: a file that could not be read would be left out of it\n");
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "b.txt", .{}));
}

test "--diff: the functions a change touched, before and after, worse first" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try walk.needGit(arena, io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj");
    var proj = try tmp.dir.openDir(io, "proj", .{});
    defer proj.close(io);
    try proj.writeFile(io, .{ .sub_path = "a.zig", .data = "fn grows(c: bool) void {\n    if (c) {}\n}\nfn tidied() void {}\nfn dropped() void {}\nfn kept() void {}\n" });
    try proj.writeFile(io, .{ .sub_path = "b.zig", .data = "fn gone() void {}\nfn travels() void {}\n" });
    try runGit(arena, proj, &.{ "init", "-q" });
    try commitAll(arena, proj);
    // grows gets worse, tidied gets a comment, dropped goes, fresh comes;
    // kept only moves down; b.zig is deleted; c.zig is new and untracked,
    // and travels moved there from b.zig as it was.
    try proj.writeFile(io, .{ .sub_path = "a.zig", .data = "fn grows(c: bool) void {\n    if (c) {}\n    if (c) {}\n}\nfn tidied() void {\n    // why\n}\n\nfn kept() void {}\nfn fresh() void {}\n" });
    try proj.deleteFile(io, "b.zig");
    try proj.writeFile(io, .{ .sub_path = "c.zig", .data = "fn made() void {}\nfn travels() void {}\n" });

    try expectRun(proj, &.{ "--diff", "HEAD" }, 0,
        \\change   cyclomatic  cognitive  lines   nesting  params  weighted  location  function
        \\worse    2 -> 3      1 -> 2     2 -> 3  1        1       1         a.zig:1   grows
        \\added    1           0          1       0        0       0         a.zig:10  fresh
        \\added    1           0          1       0        0       0         c.zig:1   made
        \\same     1           0          1       0        0       0         a.zig:5   tidied
        \\removed  1           0          1       0        0       0         a.zig:5   dropped
        \\removed  1           0          1       0        0       0         b.zig:1   gone
        \\moved    1           0          1       0        0       0         c.zig:2   travels (moved from b.zig:2)
        \\
        \\7 functions touched in 3 files since HEAD: 1 worse, 0 mixed, 2 added, 1 the same, 0 better, 2 removed, 1 moved.
        \\gnarl --explain a.zig:1 says why grows, the worst of those that got worse, scores what it does now.
        \\None of them is over a critical limit now.
        \\
    ++ thresholds_line, "");
    try expectRun(proj, &.{ "--diff", "nope" }, 2, "No function touched since nope.\n", "gnarl: nope: not a commit git knows here\n");

    // Inside .git, git says it is in no work tree by printing `false`, and
    // exits 0 all the same.
    var dot_git = try proj.openDir(io, ".git", .{});
    defer dot_git.close(io);
    try expectRun(dot_git, &.{ "--diff", "HEAD" }, 2, "No function touched since HEAD.\n", "gnarl: --diff: the current directory is not in a git work tree\n");
}

test "--diff: an empty file, a long one, a submodule, links and a name of two lines" {
    // Neither the names nor the links are Windows's.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try walk.needGit(arena, io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj");
    var proj = try tmp.dir.openDir(io, "proj", .{});
    defer proj.close(io);
    const one = "fn f(c: bool) void {}\n";
    const two = "fn f(c: bool) void {\n    if (c) {}\n}\n";
    // One larger than what is read of git at a time.
    const long = "// " ++ @as([9000]u8, @splat('x')) ++ "\n" ++ one;
    for ([_][2][]const u8{ .{ "a_empty.zig", "" }, .{ "b_long.zig", long }, .{ "d\ntwo.zig", one }, .{ "e_file.zig", "fn e() void {}\n" }, .{ "z_last.zig", "// last\n" ++ one } }) |file| {
        try proj.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    }
    try proj.symLink(io, "e_file.zig", "l_link.zig", .{});
    try runGit(arena, proj, &.{ "init", "-q" });
    try runGit(arena, proj, &.{ "add", "." });
    try runGit(arena, proj, &.{ "update-index", "--add", "--cacheinfo", "160000,1111111111111111111111111111111111111111,m_module.zig" });
    try commitAll(arena, proj);
    try runGit(arena, proj, &.{ "update-index", "--add", "--cacheinfo", "160000,2222222222222222222222222222222222222222,m_module.zig" });
    for ([_][]const u8{ "a_empty.zig", "b_long.zig", "d\ntwo.zig", "z_last.zig" }) |path| try proj.writeFile(io, .{ .sub_path = path, .data = two });
    // A link that leads elsewhere now, one in place of a file, and a new one.
    try proj.deleteFile(io, "l_link.zig");
    try proj.symLink(io, "z_last.zig", "l_link.zig", .{});
    try proj.deleteFile(io, "e_file.zig");
    try proj.symLink(io, "z_last.zig", "e_file.zig", .{});
    try proj.symLink(io, "z_last.zig", "n_link.zig", .{});

    const r = try runGnarl(proj, &.{ "--diff", "HEAD", "--json" });
    defer std.testing.allocator.free(r.stdout);
    defer std.testing.allocator.free(r.stderr);
    try std.testing.expectEqualStrings("", r.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
    const doc = try std.json.parseFromSliceLeaky(struct {
        functions: []const struct { path: []const u8, change: []const u8 },
    }, arena, r.stdout, .{ .ignore_unknown_fields = true });
    var got: std.ArrayList(u8) = .empty;
    for (doc.functions) |f| try got.print(arena, "{s} {s}\n", .{ f.change, f.path });
    try std.testing.expectEqualStrings(
        \\worse b_long.zig
        \\worse d
        \\two.zig
        \\worse z_last.zig
        \\added a_empty.zig
        \\removed e_file.zig
        \\
    , got.items);
}

test "--diff: from a directory below the top, the whole work tree with no path, and what is above with .." {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try walk.needGit(arena, io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/sub/deep");
    var proj = try tmp.dir.openDir(io, "proj", .{});
    defer proj.close(io);
    for ([_][]const u8{ "top.zig", "sub/in.zig", "sub/deep/d.zig" }) |path| try proj.writeFile(io, .{ .sub_path = path, .data = "fn f(c: bool) void {}\n" });
    try runGit(arena, proj, &.{ "init", "-q" });
    // Set, git leaves out what is above by itself.
    try runGit(arena, proj, &.{ "config", "diff.relative", "true" });
    try commitAll(arena, proj);
    for ([_][]const u8{ "top.zig", "sub/in.zig", "sub/deep/d.zig" }) |path| try proj.writeFile(io, .{ .sub_path = path, .data = "fn f(c: bool) void {\n    if (c) {}\n}\n" });
    try proj.writeFile(io, .{ .sub_path = "new.zig", .data = "fn n() void {}\n" });
    var sub = try proj.openDir(io, "sub", .{});
    defer sub.close(io);

    const all =
        \\change  cyclomatic  cognitive  lines   nesting  params  weighted  location      function
        \\worse   1 -> 2      0 -> 1     1 -> 2  0 -> 1   1       1         ../top.zig:1  f
        \\worse   1 -> 2      0 -> 1     1 -> 2  0 -> 1   1       1         deep/d.zig:1  f
        \\worse   1 -> 2      0 -> 1     1 -> 2  0 -> 1   1       1         in.zig:1      f
        \\added   1           0          1       0        0       0         ../new.zig:1  n
        \\
    ;
    for ([_][]const []const u8{ &.{ "--diff", "HEAD" }, &.{ "--diff", "HEAD", ".." } }) |argv| {
        const r = try runGnarl(sub, argv);
        defer std.testing.allocator.free(r.stdout);
        defer std.testing.allocator.free(r.stderr);
        try std.testing.expectStringStartsWith(r.stdout, try std.mem.replaceOwned(u8, arena, all, "/", std.Io.Dir.path.sep_str));
        try std.testing.expectEqualStrings("", r.stderr);
    }
    const here = try runGnarl(sub, &.{ "--diff", "HEAD", "--format", "csv", "--exclude", "deep", "." });
    defer std.testing.allocator.free(here.stdout);
    defer std.testing.allocator.free(here.stderr);
    try std.testing.expectEqual(2, std.mem.countScalar(u8, here.stdout, '\n'));
    try std.testing.expect(std.mem.find(u8, here.stdout, "in.zig") != null);
}

test "--diff: with the work tree in CRLF and the commit in LF, only what was edited is touched" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try walk.needGit(arena, io);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj");
    var proj = try tmp.dir.openDir(io, "proj", .{});
    defer proj.close(io);
    try runGit(arena, proj, &.{ "init", "-q" });
    // What Git for Windows sets: git takes each \r\n in as \n.
    try runGit(arena, proj, &.{ "config", "core.autocrlf", "true" });
    try runGit(arena, proj, &.{ "config", "core.safecrlf", "false" });
    try proj.writeFile(io, .{ .sub_path = "a.zig", .data = "fn one() u8 {\r\n    return 1;\r\n}\r\nfn two() u8 {\r\n    return 2;\r\n}\r\n" });
    try proj.writeFile(io, .{ .sub_path = "b.zig", .data = "fn travels() u8 {\r\n    return 3;\r\n}\r\n" });
    try commitAll(arena, proj);
    try proj.writeFile(io, .{ .sub_path = "a.zig", .data = "fn one() u8 {\r\n    return 9;\r\n}\r\nfn two() u8 {\r\n    return 2;\r\n}\r\n" });
    try proj.deleteFile(io, "b.zig");
    try proj.writeFile(io, .{ .sub_path = "c.zig", .data = "fn travels() u8 {\r\n    return 3;\r\n}\r\n" });

    try expectRun(proj, &.{ "--diff", "HEAD" }, 0,
        \\change  cyclomatic  cognitive  lines  nesting  params  weighted  location  function
        \\same    1           0          2      0        0       0         a.zig:1   one
        \\moved   1           0          2      0        0       0         c.zig:1   travels (moved from b.zig:1)
        \\
        \\2 functions touched in 3 files since HEAD: 0 worse, 0 mixed, 0 added, 1 the same, 0 better, 0 removed, 1 moved.
        \\Nothing got worse.
        \\None of them is over a critical limit now.
        \\
    ++ thresholds_line, "");
}

test "a reader that stops early ends the output quietly; stdout that cannot be written is said, and exits 2" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Enough functions that the report is more than a pipe holds.
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);
    for (0..4000) |i| try source.print(gpa, "fn f{d}() void {{}}\n", .{i});
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = source.items });
    // One critical function, for --check to fail.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    try source.appendSlice(gpa, try branchy(arena_state.allocator(), "worst", 40));
    try tmp.dir.writeFile(io, .{ .sub_path = "b.zig", .data = source.items });

    for ([_]struct { []const []const u8, u8 }{
        .{ &.{ "--all", "a.zig" }, 0 },
        .{ &.{ "--check", "--json", "b.zig" }, 1 },
        .{ &.{ "--files", "a.zig" }, 0 },
        .{ &.{ "--explain", "a.zig:1" }, 0 },
        .{ &.{"--help"}, 0 },
        .{ &.{"--version"}, 0 },
        .{ &.{"skill"}, 0 },
        .{ &.{ "skill", "--all" }, 0 },
        .{ &.{ "skill", "counts", "output" }, 0 },
    }) |case| {
        const argv, const status = case;
        errdefer std.debug.print("gnarl {s}\n", .{argv[0]});
        // Its reader gone.
        try expectUnwritten(tmp.dir, argv, null, "", status);
        // A file that is open to be read alone.
        var read_only = try tmp.dir.openFile(io, "a.zig", .{});
        defer read_only.close(io);
        try expectUnwritten(tmp.dir, argv, read_only, "gnarl: stdout: it is not open for writing\n", 2);
    }
}

/// Runs gnarl in `dir` with `stdout`, or a pipe no one reads for null, and
/// checks what it says of that and how it exits.
fn expectUnwritten(dir: Io.Dir, argv: []const []const u8, stdout: ?Io.File, stderr: []const u8, status: u8) !void {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const exe = try Io.Dir.cwd().realPathFileAlloc(io, test_options.gnarl_exe, gpa);
    defer gpa.free(exe);
    const full = try std.mem.concat(gpa, []const u8, &.{ &.{exe}, argv });
    defer gpa.free(full);
    var child = try std.process.spawn(io, .{
        .argv = full,
        .cwd = .{ .dir = dir },
        .stdout = if (stdout) |file| .{ .file = file } else .pipe,
        .stderr = .pipe,
    });
    if (child.stdout) |pipe| pipe.close(io);
    child.stdout = null;
    var buffer: [1024]u8 = undefined;
    var stderr_reader = child.stderr.?.reader(io, &buffer);
    const said = try stderr_reader.interface.allocRemaining(gpa, .limited(1 << 20));
    defer gpa.free(said);
    try std.testing.expectEqualStrings(stderr, said);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = status }, try child.wait(io));
}

test "--json: the same rows, for a program to read" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "fn f(x: anytype) void {\n    _ = x;\n}\n" });

    const result = try runGnarl(tmp.dir, &.{ "--json", "--all", "a.zig" });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    const doc = try std.json.parseFromSlice(Document, gpa, result.stdout, .{});
    defer doc.deinit();
    try std.testing.expectEqual(1, doc.value.functions.len);
    try std.testing.expectEqual(1, doc.value.measured);
    try std.testing.expectEqual(report.NotListed{}, doc.value.not_listed);
    try std.testing.expectEqual(3, doc.value.functions[0].end_line);
    try std.testing.expectEqualStrings("f", doc.value.functions[0].name);
    try std.testing.expectEqual(2, doc.value.functions[0].params_weighted);
    try std.testing.expectEqual(1, doc.value.files);
}

/// A function with twelve ifs: cyclomatic 13, a warning in normal code and
/// critical in hot code.
const thirteen = source: {
    var s: []const u8 = "fn f(c: bool) void {\n";
    for (0..12) |_| s = s ++ "    if (c) {}\n";
    break :source s ++ "}\n";
};

test "by default only what is over a threshold; --top, and --function to pick" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = thirteen ++ "fn g() void {}\n" });

    // f's thirteen ifs in a row read as one decision each, cognitive 12,
    // within its warning: a flat dispatch, listed and held to no
    // cyclomatic limit.
    const dispatch_line = "1 flat dispatch (cyclomatic over its limit, cognitive within its warning) is held to no cyclomatic limit.\n";
    const f_row =
        \\ cyclomatic  cognitive  lines  nesting  params  weighted  location  function
        \\13 dispatch       12     13        1       1         1    a.zig:1   f
        \\
        \\2 functions in 1 file: 0 over a critical threshold (!!), 0 more over a warning one (!).
        \\
    ++ dispatch_line;
    try expectRun(tmp.dir, &.{"a.zig"}, 0, f_row ++ "1 within limits is not listed; --all lists every function.\n" ++ thresholds_line, "");
    // . is the current directory.
    try expectRun(tmp.dir, &.{"."}, 0, f_row ++ "1 within limits is not listed; --all lists every function.\n" ++ thresholds_line, "");
    try expectRun(tmp.dir, &.{ "--all", "--top", "1", "a.zig" }, 0, f_row ++ "1 more is not listed: --top 1 keeps the worst 1.\n" ++ thresholds_line, "");
    // Picked by a line inside it, with no path besides.
    try expectRun(tmp.dir, &.{ "--function", "a.zig:3" }, 0, f_row ++ "1 not picked by --function is not listed.\n" ++ thresholds_line, "");
    try expectRun(tmp.dir, &.{ "--function", "g", "a.zig" }, 0,
        \\cyclomatic  cognitive  lines  nesting  params  weighted  location  function
        \\       1          0      1        0       0         0    a.zig:15  g
        \\
        \\2 functions in 1 file: 0 over a critical threshold (!!), 0 more over a warning one (!).
        \\
    ++ dispatch_line ++
        \\1 not picked by --function is not listed.
        \\
    ++ thresholds_line, "");
    const result = try runGnarl(tmp.dir, &.{ "--function", "nope", "a.zig" });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, result.term);
    try std.testing.expectEqualStrings("gnarl: nope: no function by that name in the files read\n", result.stderr);
}

test "--check fails on a critical threshold, by the class complexity.zon gives the file" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "hot.zig", .data = thirteen });
    try tmp.dir.writeFile(io, .{ .sub_path = "normal.zig", .data = thirteen });

    // No configuration: both normal, a warning each, and --check passes,
    // saying nothing.
    {
        const result = try runGnarl(tmp.dir, &.{ "--check", "." });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
        try std.testing.expectEqualStrings("", result.stdout);
        try std.testing.expectEqualStrings("", result.stderr);
    }

    try tmp.dir.writeFile(io, .{ .sub_path = "complexity.zon", .data = ".{ .hot = .{\"hot.zig\"} }\n" });
    {
        const result = try runGnarl(tmp.dir, &.{ "--check", "." });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, result.term);
        try std.testing.expectEqualStrings("gnarl: --check: 1 function over a critical threshold; gnarl --explain hot.zig:1 says why the worst scores what it does\n", result.stderr);
        // Only what fails is listed: hot.zig's, not normal.zig's warning.
        try std.testing.expect(std.mem.find(u8, result.stdout, "      13!!  ") != null);
        try std.testing.expect(std.mem.find(u8, result.stdout, "      13!   ") == null);
        try std.testing.expect(std.mem.find(u8, result.stdout, "\n1 over a limit but passing --check is not listed; --all lists every function.\n") != null);
        try std.testing.expect(std.mem.find(u8, result.stdout, "Thresholds for hot code (warning, critical): cyclomatic 8, 12;") != null);
    }
    // Without --check the same report exits 0.
    {
        const result = try runGnarl(tmp.dir, &.{"."});
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    }
    // A test block is held as a test, not as hot code: thirteen ifs are
    // within its limits.
    try tmp.dir.writeFile(io, .{ .sub_path = "hot.zig", .data = "test \"t\" {\n" ++ thirteen["fn f(c: bool) void {\n".len..] });
    {
        const result = try runGnarl(tmp.dir, &.{ "--check", "--json", "hot.zig" });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
        try std.testing.expect(std.mem.find(u8, result.stdout, "\"within_limits\":1") != null);
    }
    // So is a function only a test calls. Made `pub`, another file may
    // call it, and it is hot code again.
    const called = "test \"t\" {\n    f(true);\n}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "hot.zig", .data = thirteen ++ called });
    {
        const result = try runGnarl(tmp.dir, &.{ "--check", "--json", "hot.zig" });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
        try std.testing.expect(std.mem.find(u8, result.stdout, "\"within_limits\":2") != null);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "hot.zig", .data = "pub " ++ thirteen ++ called });
    {
        const result = try runGnarl(tmp.dir, &.{ "--check", "hot.zig" });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, result.term);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "hot.zig", .data = thirteen });
    // Excluded, hot.zig is not read under `.`, and is when named.
    try tmp.dir.writeFile(io, .{ .sub_path = "complexity.zon", .data = ".{ .hot = .{\"hot.zig\"}, .exclude = .{\"hot.zig\"} }\n" });
    {
        const result = try runGnarl(tmp.dir, &.{ "--check", "--all", "." });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
        try std.testing.expect(std.mem.find(u8, result.stdout, "1 function in 1 file") != null);
    }
    {
        const result = try runGnarl(tmp.dir, &.{ "--check", "hot.zig" });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, result.term);
    }
}

test "a .normal list: --check fails a file no glob classes, naming it, and the rest warn" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/cli");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/scan.zig", .data = "fn scan() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/cli/args.zig", .data = "fn args() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/fresh.zig", .data = "fn fresh() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = "fn build() void {}\n" });
    const sep = std.Io.Dir.path.sep_str;
    const fresh = "src" ++ sep ++ "fresh.zig";

    // No .normal list: a file no glob matches is normal, and nothing is
    // said of it, as before.
    try tmp.dir.writeFile(io, .{ .sub_path = "complexity.zon", .data = ".{ .hot = .{\"src/scan.zig\"}, .cold = .{\"build.zig\"} }\n" });
    try expectRun(tmp.dir, &.{ "--check", "." }, 0, "", "");
    const all_before = try runGnarl(tmp.dir, &.{ "--all", "." });
    defer gpa.free(all_before.stdout);
    defer gpa.free(all_before.stderr);
    try std.testing.expectEqualStrings("", all_before.stderr);

    // With one, the file left off fails --check, named.
    try tmp.dir.writeFile(io, .{ .sub_path = "complexity.zon", .data = ".{ .hot = .{\"src/scan.zig\"}, .normal = .{\"src/cli/**\"}, .cold = .{\"build.zig\"} }\n" });
    {
        const result = try runGnarl(tmp.dir, &.{ "--check", "." });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, result.term);
        try std.testing.expectEqualStrings("gnarl: --check: 1 file in no class (complexity.zon has a .normal list, and no glob of .hot, .normal or .cold matches it); add it to the class it belongs in:\n  " ++ fresh ++ "\n", result.stderr);
        try std.testing.expect(std.mem.startsWith(u8, result.stdout, "4 functions in 4 files: 0 over a critical threshold (!!)"));
    }
    // json says which, under check.
    {
        const result = try runGnarl(tmp.dir, &.{ "--check", "--json", "." });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, result.term);
        const doc = try std.json.parseFromSlice(Document, gpa, result.stdout, .{});
        defer doc.deinit();
        try std.testing.expect(doc.value.check.failed);
        try std.testing.expectEqual(0, doc.value.check.failures.len);
        try std.testing.expectEqual(1, doc.value.check.unclassed.len);
        try std.testing.expectEqualStrings(fresh, doc.value.check.unclassed[0]);
        try std.testing.expectEqual(0, doc.value.warnings.len);
    }
    // Every other run says so and goes on, its report as it was.
    const warned = "gnarl: complexity.zon: warning: 1 file read is in no class (no glob of .hot, .normal or .cold matches it): held to normal's limits for now, and --check fails it; add it to the class it belongs in\n  " ++ fresh ++ "\n";
    try expectRun(tmp.dir, &.{ "--all", "." }, 0, all_before.stdout, warned);
    {
        const result = try runGnarl(tmp.dir, &.{ "--all", "--json", "." });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        const doc = try std.json.parseFromSlice(Document, gpa, result.stdout, .{});
        defer doc.deinit();
        try std.testing.expectEqual(0, doc.value.check.unclassed.len);
        try std.testing.expectEqualStrings(fresh, doc.value.warnings[0].more[0]);
    }
    {
        const result = try runGnarl(tmp.dir, &.{ "--explain", "scan", "." });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
        try std.testing.expectEqualStrings(warned, result.stderr);
        try std.testing.expect(std.mem.startsWith(u8, result.stdout, "src" ++ sep ++ "scan.zig:1  scan  (hot code)\n"));
    }
    // --files shows each file's class and the glob that gave it.
    try expectRun(tmp.dir, &.{ "--files", "." }, 0, "fan-out  fan-in  modules  class   glob          file\n" ++
        "      0       0        0  cold    build.zig     build.zig\n" ++
        "      0       0        0  normal  src/cli/**    src" ++ sep ++ "cli" ++ sep ++ "args.zig\n" ++
        "      0       0        0  normal                " ++ fresh ++ "\n" ++
        "      0       0        0  hot     src/scan.zig  src" ++ sep ++ "scan.zig\n" ++
        "\n4 files read: 0 imports of files, 0 of modules, which gnarl does not follow (std, build options and named modules).\n", warned);

    // Classed, it passes, saying nothing; an empty list asks it too.
    try tmp.dir.writeFile(io, .{ .sub_path = "complexity.zon", .data = ".{ .hot = .{\"src/scan.zig\"}, .normal = .{ \"src/cli/**\", \"src/fresh.zig\" }, .cold = .{\"build.zig\"} }\n" });
    try expectRun(tmp.dir, &.{ "--check", "." }, 0, "", "");
    try tmp.dir.writeFile(io, .{ .sub_path = "complexity.zon", .data = ".{ .hot = .{\"src/**\"}, .normal = .{} }\n" });
    try expectRun(tmp.dir, &.{ "--check", "src" }, 0, "", "");
    {
        const result = try runGnarl(tmp.dir, &.{ "--check", "." });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, result.term);
        try std.testing.expect(std.mem.endsWith(u8, result.stderr, "add it to the class it belongs in:\n  build.zig\n"));
    }
}

test "--explain: by path:line or by name; a name that fits none or several is an error" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "fn f(c: bool) void {\n    if (c) {}\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/b.zig", .data = "const S = struct {\n    fn f() void {}\n};\n" });

    const one =
        \\a.zig:1  f  (normal code)
        \\
        \\cyclomatic 2: 1, and 1 for each of these
        \\  2:5  if  +1
        \\cognitive 1: the sum of these
        \\  2:5  if  +1
        \\nesting 1: the deepest chain
        \\  2:5  if   1
        \\lines 2 of the 3 from signature to closing brace; not counted: 0 blank, 0 comment, 1 closing, 0 in nested functions
        \\params 1, weighted 1
        \\  c  bool  1
        \\
    ;
    // No path needed for a path:line, and any line inside will do.
    try expectRun(tmp.dir, &.{ "--explain", "a.zig:1" }, 0, one, "");
    try expectRun(tmp.dir, &.{ "--explain", "a.zig:3" }, 0, one, "");
    // A whole name beats the end of a longer one.
    try expectRun(tmp.dir, &.{ "--explain", "f", "a.zig" }, 0, one, "");
    {
        const result = try runGnarl(tmp.dir, &.{ "--explain", "S.f", "." });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
        try std.testing.expect(std.mem.startsWith(u8, result.stdout, "sub" ++ std.Io.Dir.path.sep_str ++ "b.zig:2  S.f  (normal code)\n"));
    }
    // The whole name wins over S.f, and says S.f was there.
    try expectRun(tmp.dir, &.{ "--explain", "f", "." }, 0, one, "gnarl: f: note: explained the function of exactly that name; 1 more ends with it:\n  sub" ++ std.Io.Dir.path.sep_str ++ "b.zig:2  S.f\n");
    try expectRun(tmp.dir, &.{ "--explain", "nope", "." }, 2, "", "gnarl: nope: no function by that name in the files read\n");
    try expectRun(tmp.dir, &.{ "--explain", "a.zig:9" }, 2, "", "gnarl: a.zig:9: no function at or around that line\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "c.zig", .data = "fn f() void {}\n" });
    try expectRun(tmp.dir, &.{ "--explain", "f", "." }, 2, "",
        \\gnarl: f: 2 functions answer to that name; name one by path:line:
        \\  a.zig:1  f
        \\  c.zig:1  f
        \\
    );
}

test "--function and --explain find the same function for every path:line and path:A-B" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data =
        \\fn f(c: bool) void {
        \\    if (c) {}
        \\
        \\}
        \\
        \\fn g() void {
        \\    f(true);
        \\
        \\}
        \\fn outer() void { const S = struct { fn inner() void {} }; _ = S; }
        \\fn a() void {
        \\} fn b() void {
        \\
        \\    a();
        \\}
        \\fn wide() void { const S = struct { fn deep() void {
        \\    a();
        \\} }; _ = S; }
        \\
    });
    for ([_]struct { []const u8, []const u8 }{
        .{ "1", "f" },
        .{ "3", "f" },
        .{ "2-3", "f" },
        .{ "6-9", "g" },
        // The one inside, of two on one line, or on the same lines.
        .{ "10", "outer.S.inner" },
        .{ "10-10", "outer.S.inner" },
        .{ "17", "wide.S.deep" },
        // The one that starts there, not the shorter one that ends there.
        .{ "12", "b" },
        .{ "11-12", "a" },
        .{ "12-14", "b" },
        // None holds them all.
        .{ "5", "" },
        .{ "2-7", "" },
        .{ "99", "" },
    }) |case| {
        const lines, const name = case;
        errdefer std.debug.print("a.zig:{s}\n", .{lines});
        for ([_][]const u8{ "--function", "--explain" }) |option| {
            const doc = try runDocument(arena, tmp.dir, &.{&.{ option, try std.mem.concat(arena, u8, &.{ "a.zig:", lines }) }}, if (name.len > 0) 0 else 2);
            const found = (doc.get("functions") orelse doc.get("explanations").?).array.items;
            try std.testing.expectEqual(@intFromBool(name.len > 0), found.len);
            if (name.len > 0) try std.testing.expectEqualStrings(name, found[0].object.get("name").?.string);
        }
    }
}

test "--check: two functions on one line that fail are two" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const one = try std.mem.replaceOwned(u8, arena, try branchy(arena, "x", 30), "\n", " ");
    const two = try std.mem.replaceOwned(u8, arena, try branchy(arena, "y", 30), "\n", " ");
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = try std.mem.concat(arena, u8, &.{ one, two, "\n" }) });
    const r = try runGnarl(tmp.dir, &.{ "--check", "a.zig" });
    defer std.testing.allocator.free(r.stdout);
    defer std.testing.allocator.free(r.stderr);
    try std.testing.expectStringStartsWith(r.stderr, "gnarl: --check: 2 functions over a critical threshold; ");
}

test "a configuration that cannot be used is an error, and nothing is measured" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "fn a() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "typo.zon", .data = ".{ .hott = .{\"a.zig\"} }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "limits.zon", .data = ".{ .thresholds = .{ .hot = .{ .lines = .{ .warning = 9, .critical = 9 } } } }\n" });

    try expectRun(tmp.dir, &.{ "--config", "nope.zon", "." }, 2, "", "gnarl: nope.zon: no such file or directory\n");
    const long = try std.testing.allocator.alloc(u8, max_config_bytes + 1);
    defer std.testing.allocator.free(long);
    @memset(long, ' ');
    try tmp.dir.writeFile(io, .{ .sub_path = "long.zon", .data = long });
    try expectRun(tmp.dir, &.{ "--config", "long.zon", "." }, 2, "", "gnarl: long.zon: not read: it is over 1 MiB, the most gnarl reads of such a file\n");
    try expectRun(tmp.dir, &.{ "--config=limits.zon", "." }, 2, "", "gnarl: limits.zon: thresholds.hot.lines: the warning limit, 9, is not below the critical one, 9\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "slash.zon", .data = ".{\n    .hot = .{\"src/\"},\n}\n" });
    try expectRun(tmp.dir, &.{ "--config", "slash.zon", "." }, 2, "", "gnarl: slash.zon:2:14: .hot: no path is written as \"src/\" is, so it matches none: write \"src/**\"\n");
    try expectRun(tmp.dir, &.{ "--config", "typo.zon", "." }, 2, "",
        \\gnarl: typo.zon:1:5: unexpected field 'hott'
        \\gnarl: typo.zon:1:5: note: supported: 'gnarl', 'hot', 'normal', 'cold', 'exclude', 'thresholds'
        \\
    );

    // The documents that carry everything carry this too.
    const result = try runGnarl(tmp.dir, &.{ "--json", "--config", "typo.zon", "." });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, result.term);
    const doc = try std.json.parseFromSlice(Document, std.testing.allocator, result.stdout, .{});
    defer doc.deinit();
    try std.testing.expectEqual(0, doc.value.functions.len);
    try std.testing.expectEqualStrings("unexpected field 'hott'", doc.value.errors[0].text);
    try std.testing.expectEqual(5, doc.value.errors[0].column.?);
    try std.testing.expectEqualStrings("supported: 'gnarl', 'hot', 'normal', 'cold', 'exclude', 'thresholds'", doc.value.notes[0].text);
}

test "a run that cannot start writes the document it would have written, with nothing in it" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try walk.needGit(arena, io);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj");
    var proj = try tmp.dir.openDir(io, "proj", .{});
    defer proj.close(io);
    try proj.writeFile(io, .{ .sub_path = "a.zig", .data = "fn a() void {}\n" });
    try proj.writeFile(io, .{ .sub_path = "bad.txt", .data = "not a baseline\n" });
    try runGit(arena, proj, &.{ "init", "-q" });
    try commitAll(arena, proj);

    const config_error: []const []const u8 = &.{ "--config", "nope.zon" };
    for ([_]struct { []const []const u8, []const []const u8 }{
        .{ &.{"."}, config_error },
        .{ &.{ "--explain", "a.zig:1" }, config_error },
        .{ &.{ "--files", "." }, config_error },
        .{ &.{ "--diff", "HEAD" }, config_error },
        .{ &.{ "--check", "." }, &.{ "--baseline", "bad.txt" } },
    }) |case| {
        errdefer std.debug.print("gnarl {s}\n", .{case[0][0]});
        // The keys and, null aside, the kinds of what each holds.
        const ran, const stopped = .{
            try runDocument(arena, proj, &.{case[0]}, 0),
            try runDocument(arena, proj, &.{ case[1], case[0] }, 2),
        };
        try std.testing.expectEqual(ran.count(), stopped.count());
        for (ran.keys(), ran.values()) |key, value| {
            const other = stopped.get(key) orelse return error.TestExpectedEqual;
            if (value != .null and other != .null) try std.testing.expectEqual(std.meta.activeTag(value), std.meta.activeTag(other));
        }
        try std.testing.expectEqual(1, stopped.get("errors").?.array.items.len);
        if (ran.get("ref")) |ref| try std.testing.expectEqualStrings(ref.string, stopped.get("ref").?.string);
        if (ran.get("check")) |check| try std.testing.expectEqual(check.object.get("asked").?.bool, stopped.get("check").?.object.get("asked").?.bool);

        // As xml, the same elements.
        try std.testing.expectEqualStrings(try runXml(arena, proj, &.{case[0]}), try runXml(arena, proj, &.{ case[1], case[0] }));
    }
}

/// The json document gnarl writes in `dir`, given each of `args`; it must
/// exit with `status`.
fn runDocument(arena: std.mem.Allocator, dir: Io.Dir, args: []const []const []const u8, status: u8) !std.json.ObjectMap {
    const r = try runGnarl(dir, try std.mem.concat(arena, []const u8, &.{ &.{"--json"}, try std.mem.concat(arena, []const u8, args) }));
    defer std.testing.allocator.free(r.stdout);
    defer std.testing.allocator.free(r.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = status }, r.term);
    return (try std.json.parseFromSliceLeaky(std.json.Value, arena, try arena.dupe(u8, r.stdout), .{})).object;
}

/// The names of the attributes of the xml document gnarl writes in `dir`,
/// given each of `args`, and of the elements just inside it.
fn runXml(arena: std.mem.Allocator, dir: Io.Dir, args: []const []const []const u8) ![]const u8 {
    const r = try runGnarl(dir, try std.mem.concat(arena, []const u8, &.{ &.{ "--format", "xml" }, try std.mem.concat(arena, []const u8, args) }));
    defer std.testing.allocator.free(r.stdout);
    defer std.testing.allocator.free(r.stderr);
    var names: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, r.stdout, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "<gnarl")) {
            var words = std.mem.tokenizeScalar(u8, line, ' ');
            while (words.next()) |word| if (std.mem.findScalar(u8, word, '=')) |eq| try names.print(arena, "{s} ", .{word[0..eq]});
        }
        const inside = std.mem.cutPrefix(u8, line, "  <") orelse continue;
        if (inside[0] != '/') try names.print(arena, "<{s}> ", .{inside[0..std.mem.findAny(u8, inside, " />").?]});
    }
    return names.items;
}

test "complexity.zon's .gnarl: a gnarl that counts otherwise will not --check, and warns on the rest" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "fn a() void {}\n" });
    const all =
        \\cyclomatic  cognitive  lines  nesting  params  weighted  location  function
        \\       1          0      1        0       0         0    a.zig:1   a
        \\
        \\1 function in 1 file: 0 over a critical threshold (!!), 0 more over a warning one (!).
        \\
    ++ thresholds_line;

    // This release: nothing to say.
    try tmp.dir.writeFile(io, .{ .sub_path = "complexity.zon", .data = ".{ .gnarl = \"" ++ build_options.version ++ "\" }\n" });
    try expectRun(tmp.dir, &.{ "--check", "." }, 0, "", "");
    try expectRun(tmp.dir, &.{ "--all", "." }, 0, all, "");

    // 0.5.0 held a flat dispatch to no cyclomatic limit and nothing as
    // tests that only test code uses: --check will not judge by this one,
    // and the rest go on, warned.
    try tmp.dir.writeFile(io, .{ .sub_path = "complexity.zon", .data = ".{ .gnarl = \"0.5.0\" }\n" });
    const older = "gnarl: complexity.zon: asks for gnarl 0.5.0, which counts differently from this one, " ++ build_options.version;
    const whole = "  with gnarl " ++ build_options.version ++ ", no function is over a critical threshold, so with no baseline --check passes: setting .gnarl is the whole change\n";
    try expectRun(tmp.dir, &.{ "--check", "." }, 2, "", older ++ ": --check holds code only to the gnarl it asks for\n" ++
        "  run gnarl 0.5.0, or set .gnarl to \"" ++ build_options.version ++ "\" and rewrite the baseline with this one: gnarl --update-baseline <path>...\n" ++ whole);
    const warned = "gnarl: complexity.zon: warning: asks for gnarl 0.5.0, which counts differently from this one, " ++ build_options.version ++ ": these numbers may not be the ones gnarl 0.5.0 gives\n";
    try expectRun(tmp.dir, &.{ "--all", "." }, 0, all, warned);
    try expectRun(tmp.dir, &.{ "--update-baseline", "." }, 0,
        \\1 function in 1 file: 0 over a critical threshold (!!), 0 more over a warning one (!).
        \\1 within limits is not listed; --all lists every function.
        \\
    ++ thresholds_line, warned ++ "gnarl: complexity.baseline: note: wrote 0 functions over a critical threshold\n");

    // A release newer than this one may count otherwise: this one cannot
    // know.
    try tmp.dir.writeFile(io, .{ .sub_path = "complexity.zon", .data = ".{ .gnarl = \"99.0.0\" }\n" });
    try expectRun(tmp.dir, &.{ "--check", "." }, 2, "", "gnarl: complexity.zon: asks for gnarl 99.0.0, newer than this one, " ++ build_options.version ++ ", which cannot say how it counts: --check holds code only to the gnarl it asks for\n" ++
        "  run gnarl 99.0.0, or set .gnarl to \"" ++ build_options.version ++ "\" and rewrite the baseline with this one: gnarl --update-baseline <path>...\n" ++
        "  with gnarl " ++ build_options.version ++ ", --update-baseline leaves complexity.baseline as it is and --check passes: setting .gnarl is the whole change\n");

    // json carries the warning, and the refusal.
    try tmp.dir.writeFile(io, .{ .sub_path = "complexity.zon", .data = ".{ .gnarl = \"0.5.0\" }\n" });
    {
        const result = try runGnarl(tmp.dir, &.{ "--all", "--json", "." });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
        const doc = try std.json.parseFromSlice(Document, gpa, result.stdout, .{});
        defer doc.deinit();
        try std.testing.expectEqual(1, doc.value.warnings.len);
        try std.testing.expectEqualStrings("complexity.zon", doc.value.warnings[0].path);
        try std.testing.expectEqual(0, doc.value.errors.len);
        try std.testing.expectEqual(1, doc.value.functions.len);
    }
    {
        const result = try runGnarl(tmp.dir, &.{ "--check", "--json", "." });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, result.term);
        const doc = try std.json.parseFromSlice(Document, gpa, result.stdout, .{});
        defer doc.deinit();
        try std.testing.expectEqual(1, doc.value.errors.len);
        try std.testing.expectEqual(0, doc.value.functions.len);
    }
}

/// The report's json document, read back whole: an unknown field is an
/// error, so a field added without the tests knowing fails them.
const Document = struct {
    schema: u32,
    gnarl: []const u8,
    files: usize,
    measured: usize,
    not_listed: report.NotListed,
    check: report.Check,
    thresholds: Classes,
    errors: []const Said,
    warnings: []const Said,
    notes: []const Said,
    functions: []const report.Row,
};
const Said = struct { path: []const u8, line: ?u32, column: ?u32, text: []const u8, more: []const []const u8 };

test "--json says what stderr says: a file that does not parse, a missing path" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.zig", .data = "fn f( {}\n" });
    const result = try runGnarl(tmp.dir, &.{ "--json", "--check", "bad.zig", "nope" });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, result.term);
    const doc = try std.json.parseFromSlice(Document, gpa, result.stdout, .{});
    defer doc.deinit();
    try std.testing.expectEqual(2, doc.value.errors.len);
    try std.testing.expectEqualStrings("nope", doc.value.errors[0].path);
    try std.testing.expectEqualStrings("no such file or directory", doc.value.errors[0].text);
    try std.testing.expectEqualStrings("bad.zig", doc.value.errors[1].path);
    try std.testing.expectEqual(7, doc.value.errors[1].column.?);
    try std.testing.expect(doc.value.check.asked and !doc.value.check.failed);
    try std.testing.expectEqual(0, doc.value.check.failures.len);
    try std.testing.expectEqual(report.schema, doc.value.schema);
}

test "--format csv and tsv: a header, then a row per function listed" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "fn f() void {}\ntest \"x, \\\"y\\\"\" {}\n" });
    for ([_][]const u8{ "csv", "tsv" }) |format| {
        const result = try runGnarl(tmp.dir, &.{ "--format", format, "--all", "a.zig" });
        defer std.testing.allocator.free(result.stdout);
        defer std.testing.allocator.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
        const table = try formats.readDelimited(arena, if (format[0] == 'c') .csv else .tsv, result.stdout);
        try std.testing.expectEqual(3, table.len);
        try std.testing.expectEqualStrings("path", table[0][0]);
        try std.testing.expectEqualStrings("test \"x, \\\"y\\\"\"", table[2][4]);
    }
}

test "bytes that are not UTF-8: every format's document is whole, and shows each as ?" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Each a string literal Zig takes. The one cut short would hide the
    // quote after it from a reader that trusts its first byte.
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.zig", .data = "test \"bad \xff\xfe utf8\" {}\n" ++
        "test \"cut \xe6\" {}\n" ++
        "fn f(x: u8) void { g(\"\xff\"); if (x > 1) g(\"\xe6\"); }\n" ++
        "const m = @import(\"\\xff\");\n" });
    const names = [_][]const u8{ "test \"bad ?? utf8\"", "test \"cut ?\"", "f" };
    for ([_][]const []const u8{ &.{ "--all", "bad.zig" }, &.{ "--explain", "bad.zig:1", "--explain", "bad.zig:2", "--explain", "bad.zig:3" }, &.{ "--files", "bad.zig" } }) |mode| {
        for (std.enums.values(report.Format)) |format| {
            const result = try runGnarl(tmp.dir, try std.mem.concat(arena, []const u8, &.{ &.{ "--format", @tagName(format) }, mode }));
            defer std.testing.allocator.free(result.stdout);
            defer std.testing.allocator.free(result.stderr);
            try std.testing.expectEqualStrings("", result.stderr);
            try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
            try std.testing.expect(std.unicode.utf8ValidateSlice(result.stdout));
            const key = if (std.mem.eql(u8, mode[0], "--explain")) "explanations" else if (std.mem.eql(u8, mode[0], "--files")) "files" else "functions";
            switch (format) {
                .text, .md => {},
                .json => {
                    const doc = try std.json.parseFromSliceLeaky(std.json.Value, arena, result.stdout, .{});
                    const items = doc.object.get(key).?.array.items;
                    if (key[0] == 'f' and key[1] == 'i') {
                        try std.testing.expectEqualStrings("?", items[0].object.get("modules").?.array.items[0].string);
                    } else {
                        try std.testing.expectEqual(names.len, items.len);
                        for (items) |item| try std.testing.expect(contains(&names, item.object.get("name").?.string));
                    }
                },
                .xml => _ = try formats.readXml(arena, result.stdout),
                .csv, .tsv => _ = try formats.readDelimited(arena, if (format == .csv) .csv else .tsv, result.stdout),
            }
        }
    }

    // One ? for each byte, so what is after one on its line is where an
    // editor finds it; and a name picks as it is printed.
    const f = try runGnarl(tmp.dir, &.{ "--explain", "bad.zig:3" });
    defer std.testing.allocator.free(f.stdout);
    defer std.testing.allocator.free(f.stderr);
    try std.testing.expect(std.mem.find(u8, f.stdout, "3:28  if  +1") != null);
    const picked = try runGnarl(tmp.dir, &.{ "--function", names[1], "--format", "tsv", "bad.zig" });
    defer std.testing.allocator.free(picked.stdout);
    defer std.testing.allocator.free(picked.stderr);
    try std.testing.expectEqual(2, (try formats.readDelimited(arena, .tsv, picked.stdout)).len);

    // An argument, which Windows can only give as valid text: a commit, a
    // path in an error, and a name as the source spells it.
    if (builtin.target.os.tag != .windows) {
        for ([_][]const u8{ "json", "xml" }) |format| {
            const result = try runGnarl(tmp.dir, &.{ "--diff", "\xe6", "--format", format, "." });
            defer std.testing.allocator.free(result.stdout);
            defer std.testing.allocator.free(result.stderr);
            try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, result.term);
            if (format[0] == 'x') {
                try std.testing.expectEqualStrings("?", (try formats.readXml(arena, result.stdout)).get("ref").?);
            } else try std.testing.expectEqualStrings("?", (try std.json.parseFromSliceLeaky(std.json.Value, arena, result.stdout, .{})).object.get("ref").?.string);
        }
        const result = try runGnarl(tmp.dir, &.{ "--json", "--function", "test \"cut \xe6\"", "bad.zig", "no\xe6.zig" });
        defer std.testing.allocator.free(result.stdout);
        defer std.testing.allocator.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, result.term);
        const doc = try std.json.parseFromSliceLeaky(std.json.Value, arena, result.stdout, .{});
        try std.testing.expectEqual(1, doc.object.get("functions").?.array.items.len);
        const errors = doc.object.get("errors").?.array.items;
        try std.testing.expectEqual(1, errors.len);
        try std.testing.expectEqualStrings("no?.zig", errors[0].object.get("path").?.string);
    }

    // A path, which only Linux lets be any bytes.
    if (builtin.target.os.tag == .linux) {
        try tmp.dir.writeFile(io, .{ .sub_path = "caf\xe9.zig", .data = "fn g() void {}\n" });
        const result = try runGnarl(tmp.dir, &.{ "--json", "--all", "." });
        defer std.testing.allocator.free(result.stdout);
        defer std.testing.allocator.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, result.term);
        const doc = try std.json.parseFromSliceLeaky(std.json.Value, arena, result.stdout, .{});
        try std.testing.expectEqual(names.len, doc.object.get("functions").?.array.items.len);
        try std.testing.expectEqualStrings("caf?.zig", doc.object.get("errors").?.array.items[0].object.get("path").?.string);
    }
}

test "a file that does not parse is reported and the rest still listed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.zig", .data = "fn f( {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "good.zig", .data = "fn g() void {}\n" });

    try expectRun(tmp.dir, &.{"."}, 2,
        \\1 function in 1 file: 0 over a critical threshold (!!), 0 more over a warning one (!).
        \\1 within limits is not listed; --all lists every function.
        \\
    ++ thresholds_line, "gnarl: bad.zig:1:7: expected type expression, found '{'\n");
}

test "a path that is missing or holds no .zig file is an error" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "empty");
    try tmp.dir.createDirPath(io, "gen");
    try tmp.dir.writeFile(io, .{ .sub_path = "gen/a.zig", .data = "fn a() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.zig", .data = "fn b() void {}\n" });

    try expectRun(tmp.dir, &.{ "nope", "empty", "gen", "--exclude", "gen/a.zig", "b.zig", "--all" }, 2,
        \\cyclomatic  cognitive  lines  nesting  params  weighted  location  function
        \\       1          0      1        0       0         0    b.zig:1   b
        \\
        \\1 function in 1 file: 0 over a critical threshold (!!), 0 more over a warning one (!).
        \\
    ++ thresholds_line,
        \\gnarl: nope: no such file or directory
        \\gnarl: empty: no .zig file to read (hidden files and directories, zig-out, zig-pkg, zig-cache, excluded paths and what git ignores are skipped)
        \\gnarl: gen: no .zig file to read (hidden files and directories, zig-out, zig-pkg, zig-cache, excluded paths and what git ignores are skipped)
        \\
    );
}

test "--version, --help and usage errors" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try expectRun(tmp.dir, &.{"--version"}, 0, "gnarl " ++ build_options.version ++ "\n", "");
    try expectRun(tmp.dir, &.{"--help"}, 0, usage, "");
    // Nothing at all: the usage, on stderr, and nothing read, wherever it
    // is run.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data = "fn a() void {}\n" });
    try expectRun(tmp.dir, &.{}, 2, "", synopsis_and_more);
    // Options with no path: why, and the usage, not the whole --help.
    try expectRun(tmp.dir, &.{"--check"}, 2, "", "gnarl: " ++ no_path ++ "\n\n" ++ synopsis_and_more);
    try expectRun(tmp.dir, &.{ "--explain", "a" }, 2, "", "gnarl: no path to search for 'a': name the files and directories to search, or . for the current directory, or name 'a' as path:line\n\n" ++ synopsis_and_more);
    // . is the current directory, named.
    try expectRun(tmp.dir, &.{ "--all", "." }, 0,
        \\cyclomatic  cognitive  lines  nesting  params  weighted  location  function
        \\       1          0      1        0       0         0    a.zig:1   a
        \\
        \\1 function in 1 file: 0 over a critical threshold (!!), 0 more over a warning one (!).
        \\
    ++ thresholds_line, "");
    try expectRun(tmp.dir, &.{ "src", "--frobnicate" }, 2, "", "gnarl: unknown option '--frobnicate'\n\n" ++ synopsis_and_more);
    try expectRun(tmp.dir, &.{ "--top", "0", "src" }, 2, "", "gnarl: --top takes how many functions to list, 1 or more, not '0'\n\n" ++ synopsis_and_more);
    // --help is all of it, and begins with the same lines.
    try std.testing.expect(std.mem.startsWith(u8, usage, synopsis));
    try std.testing.expect(std.mem.count(u8, synopsis_and_more, "\n") < 15);
}

test "parseArgs: paths and excludes, in any order" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const run = (try parseArgs(arena, &.{ "src", "--exclude", "./_tmp/", "--exclude=src/vendor", "build.zig" })).run;
    try std.testing.expectEqual(2, run.paths.len);
    try std.testing.expectEqualStrings("src", run.paths[0]);
    try std.testing.expectEqualStrings("build.zig", run.paths[1]);
    try std.testing.expectEqual(2, run.excludes.len);
    try std.testing.expectEqualStrings("_tmp", run.excludes[0]);
    try std.testing.expectEqualStrings(try std.Io.Dir.path.resolveAlloc(arena, &.{"src/vendor"}), run.excludes[1]);
    try std.testing.expectEqual(.text, run.format);
    try std.testing.expectEqual(null, run.config);
    try std.testing.expect(!run.check);
    try std.testing.expect(!run.all);
    try std.testing.expectEqual(null, run.top);
    try std.testing.expect(!run.no_ignore);
    try std.testing.expect((try parseArgs(arena, &.{ "--no-ignore", "." })).run.no_ignore);
}

test "parseArgs: --all, --top and --function" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const run = (try parseArgs(arena, &.{ "--all", "--top=5", "--function", "a.zig:3", "--function=parse", "src" })).run;
    try std.testing.expect(run.all);
    try std.testing.expectEqual(5, run.top.?);
    try std.testing.expectEqual(2, run.functions.len);
    try std.testing.expectEqual(1, run.paths.len);
    try std.testing.expectEqualStrings("--top takes how many functions to list, 1 or more, not '0'", (try parseArgs(arena, &.{ "--top", "0", "src" })).usage_error);
    try std.testing.expectEqualStrings("--top takes how many functions to list, 1 or more, not 'x'", (try parseArgs(arena, &.{ "src", "--top=x" })).usage_error);
    try std.testing.expectEqualStrings("--function needs a function: path:line, or a name", (try parseArgs(arena, &.{ "src", "--function" })).usage_error);
    try std.testing.expectEqualStrings("--check, --all, --top, --function, --baseline and --update-baseline are for the report, not --explain", (try parseArgs(arena, &.{ "--all", "--explain", "f" })).usage_error);
}

test "parseArgs: --config and --check" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const run = (try parseArgs(arena, &.{ "--check", "--config", "ci.zon", "src" })).run;
    try std.testing.expect(run.check);
    try std.testing.expectEqualStrings("ci.zon", run.config.?);
    try std.testing.expectEqualStrings("ci.zon", (try parseArgs(arena, &.{ "src", "--config=ci.zon" })).run.config.?);
    try std.testing.expectEqualStrings("--config needs a file", (try parseArgs(arena, &.{ "src", "--config" })).usage_error);
}

test "gnarl skill prints the short guide, a topic, or the whole; --install writes the stub" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const counts = skill.topicOf("counts").?;
    const thresholds_part = skill.topicOf("thresholds").?;
    // In the guide a topic ends with the blank line before the next; the
    // last ends with its last line.
    try std.testing.expect(std.mem.endsWith(u8, counts, "\n\n"));
    try std.testing.expect(!std.mem.endsWith(u8, thresholds_part, "\n\n"));
    const two = try std.mem.concat(gpa, u8, &.{ thresholds_part, "\n", counts[0 .. counts.len - 1] });
    defer gpa.free(two);
    try expectRun(tmp.dir, &.{"skill"}, 0, skill.short[0 .. skill.short.len - 1], "");
    try expectRun(tmp.dir, &.{ "skill", "--all" }, 0, skill.text, "");
    try expectRun(tmp.dir, &.{ "skill", "counts" }, 0, counts[0 .. counts.len - 1], "");
    try expectRun(tmp.dir, &.{ "skill", "thresholds", "counts" }, 0, two, "");
    try expectRun(tmp.dir, &.{ "skill", "loop" }, 2, "", "gnarl: skill has no topic named 'loop'; it has counts, output, thresholds\n\n" ++ synopsis_and_more);

    const result = try runGnarl(tmp.dir, &.{ "skill", "--install", "agents" });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    try std.testing.expectEqualStrings("agents" ++ std.Io.Dir.path.sep_str ++ "gnarl" ++ std.Io.Dir.path.sep_str ++ "SKILL.md\n", result.stdout);
    const written = try tmp.dir.readFileAlloc(io, "agents/gnarl/SKILL.md", gpa, .limited(1 << 20));
    defer gpa.free(written);
    try std.testing.expectEqualStrings(skill.stub, written);
}

test "the skill names every flag gnarl takes, and no other" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const in_usage = try flags(arena, usage);
    // A line that runs hunk, in the recipe that hands it a function's
    // lines, takes hunk's flags.
    const in_skill = try flags(arena, try linesWithout(arena, skill.text, "hunk "));
    var ok = true;
    for (in_usage.keys()) |flag| if (!in_skill.contains(flag)) {
        std.debug.print("{s} is in --help but not in the skill\n", .{flag});
        ok = false;
    };
    for (in_skill.keys()) |flag| if (!in_usage.contains(flag)) {
        std.debug.print("{s} is in the skill but gnarl does not take it\n", .{flag});
        ok = false;
    };
    try std.testing.expect(ok);
    try std.testing.expect(in_usage.count() >= 12);
}

/// `text` without the lines that hold `needle`.
fn linesWithout(arena: std.mem.Allocator, text: []const u8, needle: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| if (std.mem.find(u8, line, needle) == null) {
        try out.appendSlice(arena, line);
        try out.append(arena, '\n');
    };
    return out.items;
}

/// Every `--flag` in `text`.
fn flags(arena: std.mem.Allocator, text: []const u8) !std.array_hash_map.String(void) {
    var out: std.array_hash_map.String(void) = .empty;
    var i: usize = 0;
    while (std.mem.findPos(u8, text, i, "--")) |at| {
        i = at + 2;
        if (at > 0 and (std.ascii.isAlphanumeric(text[at - 1]) or text[at - 1] == '-')) continue;
        var end = i;
        while (end < text.len and (std.ascii.isLower(text[end]) or (text[end] == '-' and end + 1 < text.len and std.ascii.isLower(text[end + 1])))) end += 1;
        if (end == i) continue;
        try out.put(arena, text[at..end], {});
        i = end;
    }
    return out;
}

test "parseArgs: --baseline and --update-baseline" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const run = (try parseArgs(arena, &.{ "--check", "--baseline", "ci.baseline", "." })).run;
    try std.testing.expectEqualStrings("ci.baseline", run.baseline.?);
    try std.testing.expect((try parseArgs(arena, &.{ "--update-baseline", "." })).run.update_baseline);
    try std.testing.expectEqualStrings("--update-baseline writes the baseline and --check holds to it: one at a time", (try parseArgs(arena, &.{ "--check", "--update-baseline" })).usage_error);
    try std.testing.expect((try parseArgs(arena, &.{ "--update-baseline", "--dry-run", "." })).run.dry_run);
    try std.testing.expectEqualStrings("--dry-run is for --update-baseline: it says what that would change, and writes nothing", (try parseArgs(arena, &.{ "--check", "--dry-run", "." })).usage_error);
    try std.testing.expectEqualStrings("--baseline is for --check or --update-baseline", (try parseArgs(arena, &.{ "--baseline", "b" })).usage_error);
    try std.testing.expectEqualStrings("--baseline needs a file", (try parseArgs(arena, &.{ "--check", "--baseline" })).usage_error);
}

test "parseArgs: --diff" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("main", (try parseArgs(arena, &.{ "--diff", "main", "src" })).run.diff.?);
    try std.testing.expectEqualStrings("--diff needs a commit: HEAD, main, a hash", (try parseArgs(arena, &.{"--diff"})).usage_error);
    for ([_][]const u8{ "--check", "--no-ignore" }) |other| {
        try std.testing.expectEqualStrings("--diff takes paths, --exclude, --config and --format; not --no-ignore, --check, --explain, the baseline flags, --all, --top or --function", (try parseArgs(arena, &.{ "--diff", "HEAD", other })).usage_error);
    }
}

test "parseArgs: --files takes none of the report's flags, nor --explain or --diff" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const []const u8{ &.{"--check"}, &.{"--all"}, &.{ "--function", "f" }, &.{"--update-baseline"}, &.{ "--check", "--baseline", "b" }, &.{ "--baseline", "b" } }) |others| {
        const args = try std.mem.concat(arena, []const u8, &.{ &.{ "--files", "." }, others });
        errdefer std.debug.print("{s}\n", .{others[0]});
        try std.testing.expectEqualStrings("--files takes paths, --exclude, --no-ignore, --config, --format and --top; not --check, --explain, --diff, the baseline flags, --all or --function", (try parseArgs(arena, args)).usage_error);
    }
    // Each of these is said by the other flag.
    for ([_][]const []const u8{ &.{ "--files", "--explain", "a.zig:1" }, &.{ "--files", "--diff", "HEAD" } }) |args| {
        errdefer std.debug.print("{s}\n", .{args[1]});
        try std.testing.expect(std.mem.startsWith(u8, (try parseArgs(arena, args)).usage_error, "--files takes paths"));
    }
    try std.testing.expect((try parseArgs(arena, &.{ "--files", "--top", "3", "--no-ignore", "--json", "." })).run.files);
}

test "parseArgs: gnarl skill" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const takes = "gnarl skill takes topics, --all or --install <dir>, or nothing";
    try std.testing.expect((try parseArgs(arena, &.{"skill"})).skill == .short);
    try std.testing.expect((try parseArgs(arena, &.{ "skill", "--all" })).skill == .all);
    const two = (try parseArgs(arena, &.{ "skill", "output", "counts" })).skill.topics;
    try std.testing.expectEqual(2, two.len);
    try std.testing.expectEqualStrings("output", two[0]);
    try std.testing.expectEqualStrings("counts", two[1]);
    try std.testing.expectEqualStrings("d", (try parseArgs(arena, &.{ "skill", "--install", "d" })).skill.install);
    try std.testing.expectEqualStrings("d", (try parseArgs(arena, &.{ "skill", "--install=d" })).skill.install);
    try std.testing.expectEqualStrings("skill has no topic named 'src'; it has counts, output, thresholds", (try parseArgs(arena, &.{ "skill", "counts", "src" })).usage_error);
    try std.testing.expectEqualStrings(takes, (try parseArgs(arena, &.{ "skill", "--all", "counts" })).usage_error);
    try std.testing.expectEqualStrings(takes, (try parseArgs(arena, &.{ "skill", "counts", "--all" })).usage_error);
    try std.testing.expectEqualStrings(takes, (try parseArgs(arena, &.{ "skill", "--install", "d", "src" })).usage_error);
    try std.testing.expectEqualStrings(takes, (try parseArgs(arena, &.{ "skill", "-h" })).usage_error);
    try std.testing.expectEqualStrings("--install needs a directory", (try parseArgs(arena, &.{ "skill", "--install" })).usage_error);
    // A path called skill is given as ./skill.
    try std.testing.expectEqualStrings("./skill", (try parseArgs(arena, &.{"./skill"})).run.paths[0]);
}

test "parseArgs: --explain, more than once" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const run = (try parseArgs(arena, &.{ "--explain", "a.zig:3", "--explain=Parser.next", "src" })).run;
    try std.testing.expectEqual(2, run.explain.len);
    try std.testing.expectEqualStrings("Parser.next", run.explain[1]);
    try std.testing.expectEqual(1, run.paths.len);
    try std.testing.expectEqualStrings("--explain needs a function: path:line, or a name", (try parseArgs(arena, &.{"--explain"})).usage_error);
    try std.testing.expectEqualStrings("--check, --all, --top, --function, --baseline and --update-baseline are for the report, not --explain", (try parseArgs(arena, &.{ "--check", "--explain", "f" })).usage_error);
}

test "parseArgs: --format and --json" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqual(.md, (try parseArgs(arena, &.{ "--format", "md", "src" })).run.format);
    try std.testing.expectEqual(.json, (try parseArgs(arena, &.{ "src", "--format=json" })).run.format);
    try std.testing.expectEqual(.json, (try parseArgs(arena, &.{ "src", "--json" })).run.format);
    try std.testing.expectEqual(.xml, (try parseArgs(arena, &.{ "--format", "xml", "src" })).run.format);
    try std.testing.expectEqual(.tsv, (try parseArgs(arena, &.{ "--format=tsv", "src" })).run.format);
    try std.testing.expectEqualStrings("--format takes text, md, json, xml, csv or tsv, not 'yaml'", (try parseArgs(arena, &.{ "--format", "yaml", "src" })).usage_error);
    try std.testing.expectEqualStrings("--format takes text, md, json, xml, csv or tsv, not ''", (try parseArgs(arena, &.{ "src", "--format" })).usage_error);
    try std.testing.expectEqualStrings("unknown option '--formats'", (try parseArgs(arena, &.{ "--formats", "src" })).usage_error);
}

test "parseArgs: a function named by lines no file has is a mistake, not a name" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const []const u8{ &.{ "--explain", "a.zig:0" }, &.{ "--function", "a.zig:0", "." } }) |args| {
        try std.testing.expectEqualStrings("a.zig:0: lines are counted from 1", (try parseArgs(arena, args)).usage_error);
    }
}

test "parseArgs: what is after -- is a path, and an empty one is an error" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const run = (try parseArgs(arena, &.{ "--all", "--", "-x.zig", "--check", "--", "skill" })).run;
    try std.testing.expect(run.all and !run.check);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "-x.zig", "--check", "--", "skill" }), run.paths);
    // An option's value is its value, whatever it looks like.
    try std.testing.expectEqualStrings("--", (try parseArgs(arena, &.{ "--function", "--", "." })).run.functions[0]);
    for ([_][]const []const u8{ &.{""}, &.{ "src", "" }, &.{ "--", "" } }) |args| {
        try std.testing.expectEqualStrings("a path is empty: name a file or a directory, or . for the current directory", (try parseArgs(arena, args)).usage_error);
    }
    for ([_][]const u8{ "0", "+2", "1_0", "-1", "two" }) |n| {
        try std.testing.expectEqualStrings(
            try arena.print("--top takes how many functions to list, 1 or more, not '{s}'", .{n}),
            (try parseArgs(arena, &.{ "--top", n, "." })).usage_error,
        );
    }
}

test "parseArgs: help, version and usage errors" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expect(try parseArgs(arena, &.{ "src", "--help" }) == .help);
    try std.testing.expect(try parseArgs(arena, &.{ "-h", "-x" }) == .help);
    try std.testing.expect(try parseArgs(arena, &.{ "--version", "src" }) == .version);
    try std.testing.expectEqualStrings("--exclude needs a path", (try parseArgs(arena, &.{ "src", "--exclude" })).usage_error);
    try std.testing.expectEqualStrings("--exclude needs a path", (try parseArgs(arena, &.{ "src", "--exclude=" })).usage_error);
    try std.testing.expectEqualStrings("unknown option '-x'", (try parseArgs(arena, &.{ "-x", "--help" })).usage_error);
    try std.testing.expectEqual(1, (try parseArgs(arena, &.{ "--exclude", "src", "." })).run.excludes.len);
}

test "parseArgs: a path is needed, but for --diff and functions named path:line" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Nothing at all is the usage alone; options with no path say why.
    try std.testing.expectEqualStrings("", (try parseArgs(arena, &.{})).usage_error);
    for ([_][]const []const u8{
        &.{"--check"},
        &.{"--update-baseline"},
        &.{ "--files", "--top", "3" },
        &.{ "--exclude", "src" },
    }) |args| try std.testing.expectEqualStrings(no_path, (try parseArgs(arena, args)).usage_error);
    // A function named alone could be anywhere: the first such is named,
    // with both ways to say where to look.
    for ([_]struct { []const []const u8, []const u8 }{
        .{ &.{ "--explain", "record" }, "record" },
        .{ &.{ "--explain", "a.zig:3", "--explain", "record" }, "record" },
        .{ &.{ "--explain", "Parser.next", "--explain", "record" }, "Parser.next" },
        .{ &.{ "--function", "parse" }, "parse" },
    }) |case| try std.testing.expectEqualStrings(
        try noPathFor(arena, case[1]),
        (try parseArgs(arena, case[0])).usage_error,
    );
    try std.testing.expectEqualStrings(
        "no path to search for 'record': name the files and directories to search, or . for the current directory, or name 'record' as path:line",
        try noPathFor(arena, "record"),
    );

    // Each function named by its line names its file.
    try std.testing.expectEqual(0, (try parseArgs(arena, &.{ "--explain", "a.zig:3" })).run.paths.len);
    try std.testing.expectEqual(0, (try parseArgs(arena, &.{ "--explain", "a.zig:3-9" })).run.paths.len);
    try std.testing.expectEqual(0, (try parseArgs(arena, &.{ "--function", "a.zig:3" })).run.paths.len);
    // --diff reads what git lists.
    try std.testing.expectEqualStrings("HEAD", (try parseArgs(arena, &.{ "--diff", "HEAD" })).run.diff.?);
    try std.testing.expectEqual(1, (try parseArgs(arena, &.{"."})).run.paths.len);
}

test {
    _ = @import("baseline.zig");
    _ = @import("children.zig");
    _ = @import("cognitive.zig");
    _ = @import("comptime_known.zig");
    _ = @import("comptime_tally.zig");
    _ = @import("config.zig");
    _ = @import("counting.zig");
    _ = @import("decimal.zig");
    _ = @import("diff.zig");
    _ = @import("docs.zig");
    _ = @import("examples.zig");
    _ = @import("explain.zig");
    _ = @import("fan.zig");
    _ = @import("flow.zig");
    _ = @import("suggest.zig");
    _ = @import("formats.zig");
    _ = @import("cyclomatic.zig");
    _ = @import("functions.zig");
    _ = @import("glob.zig");
    _ = @import("golden.zig");
    _ = @import("lines.zig");
    _ = @import("measure.zig");
    _ = @import("messages.zig");
    _ = @import("nesting.zig");
    _ = @import("params.zig");
    _ = @import("property.zig");
    _ = @import("regions.zig");
    _ = @import("report.zig");
    _ = @import("select.zig");
    _ = @import("skill.zig");
    _ = @import("test_code.zig");
    _ = @import("thresholds.zig");
    _ = @import("walk.zig");
}
