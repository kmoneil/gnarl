//! --explain: why a function scores what it does, metric by metric. Each
//! count's own walk gives the reasons, so the reasons always add up to the
//! number the report prints.

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const cognitive = @import("cognitive.zig");
const comptime_known = @import("comptime_known.zig");
const comptime_tally = @import("comptime_tally.zig");
const cyclomatic = @import("cyclomatic.zig");
const formats = @import("formats.zig");
const Code = formats.Code;
const Folded = formats.Folded;
const flow = @import("flow.zig");
const functions = @import("functions.zig");
const messages = @import("messages.zig");
const Message = messages.Message;
const Messages = messages.Messages;
const lines = @import("lines.zig");
const nesting = @import("nesting.zig");
const params = @import("params.zig");
const regions = @import("regions.zig");
const report = @import("report.zig");
const select = @import("select.zig");
const suggest = @import("suggest.zig");
const test_code = @import("test_code.zig");
const thresholds = @import("thresholds.zig");
const Class = thresholds.Class;
const Metric = thresholds.Metric;
const Thresholds = thresholds.Thresholds;
const Trip = thresholds.Trip;

/// What names a function on the command line.
pub const Selector = select.Selector;

pub const Branch = struct { line: u32, column: u32, construct: []const u8, adds: u32, why: []const u8 };
/// `depth` is how much of `adds` is for the levels the construct sits in.
pub const Cost = struct {
    line: u32,
    column: u32,
    construct: []const u8,
    adds: u32,
    depth: u32,
    why: []const u8,

    /// How much of it is for its depth, and why it costs what it does,
    /// when its kind does not say.
    const Reason = struct {
        cost: Cost,

        pub fn format(r: Reason, w: *Writer) Writer.Error!void {
            const c = r.cost;
            if (c.depth > 0) try w.print("{d} for its depth", .{c.depth});
            if (c.depth > 0 and c.why.len > 0) try w.writeAll("; ");
            try w.writeAll(c.why);
        }
    };
};
pub const Level = struct { line: u32, column: u32, construct: []const u8, level: u32 };
/// A decision made at compile time, which opens no level.
pub const Decided = struct { line: u32, column: u32, construct: []const u8, why: []const u8 };

pub const Explanation = struct {
    path: []const u8,
    line: u32,
    /// The line of its closing brace: from `line` to here is the function
    /// whole, its doc comment aside, as an edit that replaces it wants.
    end_line: u32,
    column: u32,
    name: []const u8,
    kind: functions.Kind,
    class: Class,
    /// The limits it is over, each metric once at its worst.
    trips: []const Trip,
    /// A flat dispatch, held to no cyclomatic limit.
    dispatch: bool = false,
    /// What makes it test code, when it is that and not a test block
    /// itself.
    test_code: ?TestCode = null,
    cyclomatic: struct { value: u32, branches: []const Branch },
    cognitive: struct { value: u32, costs: []const Cost },
    nesting: struct { value: u32, chain: []const Level, decided: []const Decided },
    lines: struct { value: u32, span: u32, blank: u32, comment: u32, closer: u32, nested: u32, returned: u32 },
    params: struct { value: u32, weighted: u32, each: []const params.Param },
    /// What runs at compile time, as far as the source shows, and what it
    /// cannot show.
    comptime_tally: struct {
        items: []const TallyItem,
        returns_type: bool,
        unknown: []const []const u8,
    },
    /// The signature, then each statement of the body, and what each adds.
    regions: []const Region,
    /// For `path:A-B`, what those lines cost; null otherwise.
    range: ?Range = null,
    /// For a function over a limit, the ranges worth lifting into
    /// functions of their own, best first, each as `range` would say it.
    suggestions: []const Range = &.{},
};

pub const TallyItem = struct { line: u32, column: u32, construct: []const u8 };

/// What makes a function test code, as test_code.zig finds it.
pub const TestCode = struct {
    /// The test block, or the declaration only test code uses, that the
    /// function is declared in; null when only test code uses the
    /// function itself.
    in: ?struct {
        /// `test "name"`, or the declaration's own name.
        name: []const u8,
        line: u32,
    },
    /// The lines test code uses the function, or `in`, at, each once;
    /// none when `in` is a test block.
    used_at: []const u32,

    /// What makes a function test code, as a clause.
    pub fn format(t: TestCode, w: *Writer) Writer.Error!void {
        if (t.in) |in| {
            try w.print("declared in {s} at line {d}", .{ in.name, in.line });
            if (t.used_at.len == 0) return;
            try w.writeAll(", which only test code uses, at ");
        } else {
            try w.writeAll("only test code uses it, at ");
        }
        try w.writeAll(if (t.used_at.len == 1) "line " else "lines ");
        const shown = @min(t.used_at.len, uses_shown);
        for (t.used_at[0..shown], 0..) |line, i| {
            if (i > 0) try w.writeAll(", ");
            try w.print("{d}", .{line});
        }
        if (t.used_at.len > shown) try w.print(" and {d} more", .{t.used_at.len - shown});
    }

    /// The lines of a use shown before `and 3 more`.
    const uses_shown = 5;
};

/// The comptime tally of `function`, its places as lines and columns, its
/// text in `arena`.
fn tallyOf(arena: Allocator, scratch: Allocator, tree: *const Ast, index: LineIndex, function: functions.Function, decided: comptime_known.Decided) Allocator.Error!@FieldType(Explanation, "comptime_tally") {
    const t = try comptime_tally.of(scratch, tree, function, decided);
    const items = try arena.alloc(TallyItem, t.items.len);
    for (t.items, items) |item, *out| {
        const loc = index.ofToken(tree, item.token);
        out.* = .{ .line = loc.line, .column = loc.column, .construct = try arena.dupe(u8, item.construct) };
    }
    const unknown = try arena.alloc([]const u8, t.unknown.len);
    for (t.unknown, unknown) |u, *out| out.* = try arena.dupe(u8, u);
    return .{ .items = items, .returns_type = t.returns_type, .unknown = unknown };
}

pub const Region = struct {
    first_line: u32,
    last_line: u32,
    /// How many of the body's statements it is: 0 for the signature.
    statements: u32,
    cyclomatic: u32,
    cognitive: u32,
    lines: u32,
    /// The deepest level a construct in it opens; 0 for none.
    nesting: u32,
    /// Its first line, as written.
    text: []const u8,
    /// 0 for the signature and the body's statements; 1 for the parts of
    /// a statement that alone added anything, opened; and so on.
    level: u32,
};

pub const Range = struct {
    first_line: u32,
    last_line: u32,
    cyclomatic: u32,
    cognitive: u32,
    /// How much of `cognitive` is for the depth its structures sit at.
    depth: u32,
    lines: u32,
    /// The deepest level a construct in the lines opens.
    nesting: u32,
    /// Each `return`, `break` or `continue` in the lines that lands outside
    /// them, and each `defer` or `errdefer` whose block goes on past them:
    /// moved out with them, it would need reworking.
    leaving: []const Leaving,
    /// What the lines read that the function declares outside them: what
    /// a function of their own would take.
    needs: []const flow.Name,
    /// What the lines assign or declare that is read after them: what it
    /// would give back.
    gives: []const flow.Given,
    /// Moved into a function of its own, about: that function's numbers
    /// and what this one keeps.
    extracted: regions.Extracted,
};

pub const Leaving = struct { line: u32, column: u32, construct: []const u8 };

const LineIndex = select.LineIndex;

/// The signature and each statement of `function`'s body, and what each
/// adds. Allocated with `arena`; `scratch` is working memory.
fn regionsOf(arena: Allocator, scratch: Allocator, tree: *const Ast, index: LineIndex, function: Ast.Node.Index, known: comptime_known.Decided) Allocator.Error![]const Region {
    const facts: regions.Facts = try .of(scratch, tree, function, known);
    const raw = try regions.ofBody(scratch, tree, function, facts);
    const out = try arena.alloc(Region, raw.len);
    for (raw, out) |r, *o| o.* = .{
        .first_line = index.ofToken(tree, r.first).line,
        .last_line = index.ofToken(tree, r.last).line,
        .statements = r.statements,
        .cyclomatic = r.sum.cyclomatic,
        .cognitive = r.sum.cognitive,
        .lines = r.sum.lines,
        .nesting = r.sum.nesting,
        .level = r.level,
        .text = try arena.dupe(u8, lineText(tree.source, tree.tokenStart(r.first))),
    };
    return out;
}

/// The line the byte at `offset` is on, without its indentation or its
/// line break.
fn lineText(source: []const u8, offset: usize) []const u8 {
    const start = if (std.mem.findScalarLast(u8, source[0..offset], '\n')) |nl| nl + 1 else 0;
    const end = std.mem.findScalarPos(u8, source, offset, '\n') orelse source.len;
    return std.mem.trim(u8, source[start..end], " \t\r");
}

/// Every reason for `function`'s numbers. `known` is its decisions made at
/// compile time, `reason` what makes it test code, null when it is not.
/// The strings are copied into `r.arena`, so the explanation outlives the
/// tree.
fn build(r: Reading, function: functions.Function, known: comptime_known.Decided, reason: ?test_code.Reason) Allocator.Error!Explanation {
    const arena = r.arena;
    const scratch = r.scratch;
    const tree = r.tree;
    const index = r.index;
    const class: Class = .forFunction(r.class, reason != null);
    const limits = r.classes.get(class);
    var raw_branches: std.ArrayList(cyclomatic.Branch) = .empty;
    const cc = try cyclomatic.explain(scratch, tree, function.node, known, &raw_branches);
    const branches = try arena.alloc(Branch, raw_branches.items.len);
    for (raw_branches.items, branches) |b, *out| {
        const loc = index.ofToken(tree, b.token);
        out.* = .{ .line = loc.line, .column = loc.column, .construct = try arena.dupe(u8, b.construct), .adds = b.adds, .why = b.why };
    }

    var raw_costs: std.ArrayList(cognitive.Cost) = .empty;
    const cog = try cognitive.explain(scratch, tree, function.node, known, &raw_costs);
    const costs = try arena.alloc(Cost, raw_costs.items.len);
    for (raw_costs.items, costs) |c, *out| {
        const loc = index.ofToken(tree, c.token);
        out.* = .{ .line = loc.line, .column = loc.column, .construct = try arena.dupe(u8, c.construct), .adds = c.adds, .depth = c.depth, .why = c.why };
    }

    var raw_chain: std.ArrayList(nesting.Level) = .empty;
    var raw_decided: std.ArrayList(nesting.Decision) = .empty;
    const depth = try nesting.explain(scratch, tree, function.node, known, &raw_chain, &raw_decided);
    const chain = try arena.alloc(Level, raw_chain.items.len);
    for (raw_chain.items, chain) |l, *out| {
        const loc = index.ofToken(tree, l.token);
        out.* = .{ .line = loc.line, .column = loc.column, .construct = try arena.dupe(u8, l.construct), .level = l.level };
    }
    const decided = try arena.alloc(Decided, raw_decided.items.len);
    for (raw_decided.items, decided) |d, *out| {
        const loc = index.ofToken(tree, d.token);
        out.* = .{ .line = loc.line, .column = loc.column, .construct = try arena.dupe(u8, d.construct), .why = nesting.decided_why };
    }

    const breakdown = try lines.explain(scratch, tree, function.node);

    var raw_params: std.ArrayList(params.Param) = .empty;
    const p = try params.explain(scratch, tree, function, &raw_params);
    const each = try arena.alloc(params.Param, raw_params.items.len);
    for (raw_params.items, each) |param, *out| {
        out.* = .{ .name = try arena.dupe(u8, param.name), .type = try arena.dupe(u8, param.type), .weight = param.weight, .why = param.why };
    }

    var e: Explanation = .{
        .path = r.path,
        .line = function.line,
        .end_line = index.ofToken(tree, tree.lastToken(function.node)).line,
        .column = function.column,
        .name = try arena.dupe(u8, function.name),
        .kind = function.kind,
        .class = class,
        .trips = &.{},
        .test_code = try testCodeOf(arena, tree, index, function, reason),
        .cyclomatic = .{ .value = cc, .branches = branches },
        .cognitive = .{ .value = cog, .costs = costs },
        .nesting = .{ .value = depth, .chain = chain, .decided = decided },
        .lines = .{
            .value = breakdown.counted,
            .span = breakdown.span,
            .blank = breakdown.blank,
            .comment = breakdown.comment,
            .closer = breakdown.closer,
            .nested = breakdown.nested,
            .returned = breakdown.returned,
        },
        .params = .{ .value = p.count, .weighted = p.weighted, .each = each },
        .comptime_tally = try tallyOf(arena, scratch, tree, index, function, known),
        .regions = try regionsOf(arena, scratch, tree, index, function.node, known),
    };
    var values: std.EnumArray(Metric, u32) = .initUndefined();
    for (std.enums.values(Metric)) |metric| values.set(metric, valueOf(e, metric));
    const judged = limits.judge(values);
    e.trips = try arena.dupe(Trip, judged.trips());
    e.dispatch = judged.dispatch;
    return e;
}

/// What makes `function` test code, for an explanation: null when it is
/// not, or is a test block itself, which its class says.
fn testCodeOf(arena: Allocator, tree: *const Ast, index: LineIndex, function: functions.Function, reason: ?test_code.Reason) Allocator.Error!?TestCode {
    const r = reason orelse return null;
    if (function.kind == .@"test" and r.node == function.node) return null;
    var used_at: std.ArrayList(u32) = .empty;
    for ([_][]const Ast.TokenIndex{ r.uses.before, r.uses.after }) |uses| for (uses) |use| {
        const line = index.ofToken(tree, use).line;
        if (used_at.last() != line) try used_at.append(arena, line);
    };
    if (r.node == function.node) return .{ .in = null, .used_at = used_at.items };
    var name: std.ArrayList(u8) = .empty;
    try name.appendSlice(arena, tree.tokenSlice(r.name));
    if (tree.nodeTag(r.node) == .test_decl) {
        if (tree.nodeData(r.node).opt_token_and_node[0].unwrap()) |test_name| {
            try name.append(arena, ' ');
            try name.appendSlice(arena, tree.tokenSlice(test_name));
        }
    }
    return .{ .in = .{ .name = name.items, .line = index.ofToken(tree, r.name).line }, .used_at = used_at.items };
}

fn valueOf(e: Explanation, metric: Metric) u32 {
    return switch (metric) {
        .cyclomatic => e.cyclomatic.value,
        .cognitive => e.cognitive.value,
        .lines => e.lines.value,
        .nesting => e.nesting.value,
        .params => e.params.value,
        .params_weighted => e.params.weighted,
    };
}

/// Looks for each selector's function in the files read, one at a time.
pub const Search = struct {
    selectors: []const Selector,
    texts: []const []const u8,
    found: []Found,

    const Found = struct {
        /// The function at or around the selector's lines, or those whose
        /// whole name it is.
        exact: std.ArrayList(Explanation) = .empty,
        /// Functions whose name ends with it.
        partial: std.ArrayList(Explanation) = .empty,
        /// Whether a selector's file has been read.
        read: bool = false,
    };

    pub fn init(arena: Allocator, texts: []const []const u8) Allocator.Error!Search {
        const selectors = try arena.alloc(Selector, texts.len);
        for (texts, selectors) |text, *s| s.* = try Selector.parse(arena, text);
        const found = try arena.alloc(Found, texts.len);
        @memset(found, .{});
        return .{ .selectors = selectors, .texts = texts, .found = found };
    }

    /// Explains each function in `tree`, read from `path`, that a selector
    /// names. `class` is the file's; each function is held to its own, as
    /// `Class.forFunction` gives it.
    pub fn file(s: *Search, arena: Allocator, scratch: Allocator, path: []const u8, tree: *const Ast, class: Class, classes: thresholds.Classes) Allocator.Error!void {
        var known: comptime_known.File = .{ .arena = scratch, .tree = tree };
        const r: Reading = try .init(arena, path, &known, class, classes);
        for (s.selectors, s.found) |selector, *found| switch (selector) {
            .at => |at| if (std.mem.eql(u8, at.path, path)) {
                found.read = true;
                if (try r.explainAt(at)) |e| try found.exact.append(arena, e);
            },
            .name => |name| try r.explainNamed(name, found),
        };
    }

    /// The one explanation each selector found, in selector order. Says in
    /// `said` why a selector found none, or more than one, and which longer
    /// names a whole name passed over.
    pub fn results(s: Search, arena: Allocator, said: *Messages) Allocator.Error!struct { explanations: []const Explanation, all_found: bool } {
        var out: std.ArrayList(Explanation) = .empty;
        var all_found = true;
        for (s.selectors, s.found, s.texts) |selector, found, text| {
            const matches = if (found.exact.items.len > 0) found.exact.items else found.partial.items;
            switch (matches.len) {
                0 => try sayNone(said, selector, found, text),
                1 => {
                    try out.append(arena, matches[0]);
                    // Only a name has any that end with it.
                    if (found.exact.items.len == 1 and found.partial.items.len > 0) try sayHidden(arena, said, found.partial.items, text);
                },
                else => |n| try said.add(.{
                    .level = .@"error",
                    .path = text,
                    .text = try arena.print("{d} functions answer to that name; name one by path:line:", .{n}),
                    .more = try places(arena, matches),
                }),
            }
            all_found = all_found and matches.len == 1;
        }
        return .{ .explanations = out.items, .all_found = all_found };
    }

    /// Why a selector found nothing.
    fn sayNone(said: *Messages, selector: Selector, found: Found, text: []const u8) Allocator.Error!void {
        switch (selector) {
            // A file that could not be read has been said already.
            .at => |at| if (found.read) try said.add(.{ .level = .@"error", .path = at.path, .line = at.line, .text = at.missing() }),
            .name => try said.fail(text, "no function by that name in the files read", .{}),
        }
    }

    /// A whole name wins, but which longer ones it hid is said.
    fn sayHidden(arena: Allocator, said: *Messages, hidden: []const Explanation, text: []const u8) Allocator.Error!void {
        try said.add(.{
            .level = .note,
            .path = text,
            .text = try arena.print("explained the function of exactly that name; {d} more end{s} with it:", .{ hidden.len, if (hidden.len == 1) "s" else "" }),
            .more = try places(arena, hidden),
        });
    }
};

/// `path:line  name` for each of `explanations`.
fn places(arena: Allocator, explanations: []const Explanation) Allocator.Error![]const []const u8 {
    const out = try arena.alloc([]const u8, explanations.len);
    for (explanations, out) |e, *line| line.* = try arena.print("{s}:{d}  {s}", .{ e.path, e.line, e.name });
    return out;
}

/// What an explanation document says besides the explanations.
pub const Context = struct {
    /// gnarl's own version.
    version: []const u8,
    /// Everything said on stderr, for the documents that carry it.
    messages: []const Message = &.{},
};

/// A file being read for the selectors that name its functions.
const Reading = struct {
    arena: Allocator,
    scratch: Allocator,
    tree: *const Ast,
    index: LineIndex,
    path: []const u8,
    /// The file's; each function is held to its own.
    class: Class,
    classes: thresholds.Classes,
    listed: []const functions.Function,
    known: *comptime_known.File,
    /// For each of `listed`, what makes it test code.
    reasons: []const ?test_code.Reason,

    /// The file at `path`, whose tree and working memory are `known`'s.
    fn init(arena: Allocator, path: []const u8, known: *comptime_known.File, class: Class, classes: thresholds.Classes) Allocator.Error!Reading {
        const listed = try functions.list(known.arena, known.tree);
        return .{
            .arena = arena,
            .scratch = known.arena,
            .tree = known.tree,
            .index = try LineIndex.init(known.arena, known.tree.source),
            .path = path,
            .class = class,
            .classes = classes,
            .listed = listed,
            .known = known,
            .reasons = try test_code.judge(known.arena, known.tree, listed),
        };
    }

    fn explain(r: Reading, function: functions.Function) Allocator.Error!Explanation {
        const reason = for (r.listed, r.reasons) |f, reason| {
            if (f.node == function.node) break reason;
        } else null;
        const known = try r.known.decided(function);
        var e = try build(r, function, known, reason);
        e.suggestions = try r.suggestions(function, known, e);
        return e;
    }

    /// The function `named` names, with the range of lines if it has one.
    fn explainAt(r: Reading, named: Selector.At) Allocator.Error!?Explanation {
        const function = r.at(named) orelse return null;
        var e = try r.explain(function);
        if (named.last) |last| e.range = try r.range(function, e, named.line, last);
        return e;
    }

    /// Adds to `found` each function whose name is `name`, or ends with it.
    fn explainNamed(r: Reading, name: []const u8, found: *Search.Found) Allocator.Error!void {
        for (r.listed) |function| {
            const matches = switch (select.matchName(function.name, name)) {
                .none => continue,
                .exact => &found.exact,
                .tail => &found.partial,
            };
            try matches.append(r.arena, try r.explain(function));
        }
    }

    /// For a function over a limit, the best three ranges to lift out, each
    /// as a range of its lines would be explained.
    fn suggestions(r: Reading, function: functions.Function, known: comptime_known.Decided, e: Explanation) Allocator.Error![]const Range {
        if (e.trips.len == 0) return &.{};
        const found = try suggest.best(r.scratch, r.tree, function, known, .{ .cyclomatic = e.cyclomatic.value, .cognitive = e.cognitive.value, .lines = e.lines.value }, 3);
        const out = try r.arena.alloc(Range, found.len);
        for (found, out) |c, *o| o.* = try r.range(function, e, r.index.ofToken(r.tree, c.first).line, r.index.ofToken(r.tree, c.last).line);
        return out;
    }

    /// The function `named` names; null when none holds all of its lines.
    fn at(r: Reading, named: Selector.At) ?functions.Function {
        var nearest: select.Nearest = .{ .at = named };
        for (r.listed, 0..) |function, i| nearest.offer(i, .{
            .line = function.line,
            .column = function.column,
            .end_line = r.index.ofToken(r.tree, r.tree.lastToken(function.node)).line,
        });
        return r.listed[(nearest.best orelse return null).index];
    }

    /// What lines `first_line` to `last_line` of `function`, explained as
    /// `e`, add, and about what moving them out would leave.
    fn range(r: Reading, function: functions.Function, e: Explanation, first_line: u32, last_line: u32) Allocator.Error!Range {
        const facts: regions.Facts = try .of(r.scratch, r.tree, function.node, try r.known.decided(function));
        const span = r.tokensOn(function, first_line, last_line);
        const sum: regions.Sum = if (span) |s| .of(facts, s[0], s[1]) else .{};
        var out: Range = .{
            .first_line = first_line,
            .last_line = last_line,
            .cyclomatic = sum.cyclomatic,
            .cognitive = sum.cognitive,
            .depth = sum.depth,
            .lines = sum.lines,
            .nesting = sum.nesting,
            .leaving = if (span) |s| try r.leavingIn(function, s) else &.{},
            .needs = &.{},
            .gives = &.{},
            .extracted = .of(sum, .{ .cyclomatic = e.cyclomatic.value, .cognitive = e.cognitive.value, .lines = e.lines.value }),
        };
        const s = span orelse return out;
        try r.flowIn(function, s, &out);
        return out;
    }

    /// What the tokens of `span` need and give back, copied to outlive the
    /// tree, and the parameters that makes.
    fn flowIn(r: Reading, function: functions.Function, span: [2]Ast.TokenIndex, out: *Range) Allocator.Error!void {
        const f = try flow.of(r.scratch, r.tree, function, span[0], span[1]);
        const needs = try r.arena.alloc(flow.Name, f.needs.len);
        for (f.needs, needs) |n, *o| o.* = .{ .name = try r.arena.dupe(u8, n.name), .type = try r.arena.dupe(u8, n.type) };
        const gives = try r.arena.alloc(flow.Given, f.gives.len);
        for (f.gives, gives) |g, *o| o.* = .{ .name = try r.arena.dupe(u8, g.name), .type = try r.arena.dupe(u8, g.type), .why = g.why };
        out.needs = needs;
        out.gives = gives;
        out.extracted.helper.params = f.params;
    }

    /// The jumps among the tokens of `span` that land outside them.
    fn leavingIn(r: Reading, function: functions.Function, span: [2]Ast.TokenIndex) Allocator.Error![]const Leaving {
        var out: std.ArrayList(Leaving) = .empty;
        for (try regions.jumps(r.scratch, r.tree, function.node)) |j| if (j.leaves(span[0], span[1])) {
            const loc = r.index.ofToken(r.tree, j.token);
            try out.append(r.arena, .{ .line = loc.line, .column = loc.column, .construct = try r.arena.dupe(u8, j.construct) });
        };
        std.mem.sort(Leaving, out.items, {}, leavingBefore);
        return out.items;
    }

    fn leavingBefore(_: void, a: Leaving, b: Leaving) bool {
        return a.line < b.line or (a.line == b.line and a.column < b.column);
    }

    /// The first and last of `function`'s tokens on those lines; null when
    /// none is.
    fn tokensOn(r: Reading, function: functions.Function, first_line: u32, last_line: u32) ?[2]Ast.TokenIndex {
        var span: ?[2]Ast.TokenIndex = null;
        var t = r.tree.firstToken(function.node);
        while (t <= r.tree.lastToken(function.node)) : (t += 1) {
            const line = r.index.ofToken(r.tree, t).line;
            if (line > last_line) break;
            if (line < first_line) continue;
            // Read before writing: `span = .{ span..., t }` would see the
            // half-written result.
            const start = if (span) |s| s[0] else t;
            span = .{ start, t };
        }
        return span;
    }
};

/// What a range's lines would take and give back, moved out.
fn writeFlow(w: *Writer, r: Range) Writer.Error!void {
    try w.writeAll("it would take ");
    if (r.needs.len == 0) try w.writeAll("nothing");
    for (r.needs, 0..) |n, i| try w.print("{s}{s}{s}{f}", .{ if (i == 0) "" else ", ", n.name, if (n.type.len > 0) ": " else "", Folded{ .text = n.type } });
    try w.writeAll("; and give back ");
    if (r.gives.len == 0) try w.writeAll("nothing");
    for (r.gives, 0..) |g, i| try w.print("{s}{s} ({s}, read after them)", .{ if (i == 0) "" else ", ", g.name, g.why });
}

/// Writes `explanations` in `format`.
pub fn write(w: *Writer, format: report.Format, explanations: []const Explanation, context: Context) Writer.Error!void {
    switch (format) {
        .text => for (explanations, 0..) |e, i| {
            if (i > 0) try w.writeByte('\n');
            try writeText(w, e);
        },
        .md => for (explanations, 0..) |e, i| {
            if (i > 0) try w.writeByte('\n');
            try writeMarkdown(w, e);
        },
        .json => try writeJson(w, explanations, context),
        .xml => try writeXml(w, explanations, context),
        .csv => try writeDelimited(w, .csv, explanations),
        .tsv => try writeDelimited(w, .tsv, explanations),
    }
}

/// One document, compact, an explanation to a line, as the report's.
fn writeJson(w: *Writer, explanations: []const Explanation, c: Context) Writer.Error!void {
    try w.print("{{\"schema\":{d},\"gnarl\":", .{report.schema});
    try std.json.Stringify.value(c.version, .{}, w);
    try messages.writeJson(w, c.messages);
    try w.writeAll(",\"explanations\":[");
    for (explanations, 0..) |e, i| {
        try w.writeAll(if (i == 0) "\n" else ",\n");
        try std.json.Stringify.value(e, .{}, w);
    }
    try w.writeAll(if (explanations.len > 0) "\n]}\n" else "]}\n");
}

/// The json document's fields as elements and attributes.
fn writeXml(w: *Writer, explanations: []const Explanation, c: Context) Writer.Error!void {
    try w.writeAll("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<gnarl");
    try formats.attrInt(w, "schema", report.schema);
    try formats.attr(w, "version", c.version);
    try w.writeAll(">\n");
    try messages.writeXml(w, c.messages);
    try w.writeAll("  <explanations>\n");
    for (explanations) |e| {
        try w.writeAll("    <explanation");
        try formats.attr(w, "path", e.path);
        try formats.attrInt(w, "line", e.line);
        try formats.attrInt(w, "end_line", e.end_line);
        try formats.attrInt(w, "column", e.column);
        try formats.attr(w, "name", e.name);
        try formats.attr(w, "kind", @tagName(e.kind));
        try formats.attr(w, "class", @tagName(e.class));
        try formats.attrBool(w, "dispatch", e.dispatch);
        try w.writeAll(">\n");
        try report.writeTripsXml(w, e.trips);
        if (e.test_code) |t| try writeTestCodeXml(w, t);
        try w.print("      <cyclomatic value=\"{d}\">\n", .{e.cyclomatic.value});
        for (e.cyclomatic.branches) |b| {
            try w.writeAll("        <branch");
            try formats.attrInt(w, "line", b.line);
            try formats.attrInt(w, "column", b.column);
            try formats.attr(w, "construct", b.construct);
            try formats.attrInt(w, "adds", b.adds);
            try formats.attr(w, "why", b.why);
            try w.writeAll("/>\n");
        }
        try w.writeAll("      </cyclomatic>\n");
        try writeCognitiveXml(w, e);
        try w.print("      <nesting value=\"{d}\">\n", .{e.nesting.value});
        for (e.nesting.chain) |l| {
            try w.writeAll("        <level");
            try formats.attrInt(w, "line", l.line);
            try formats.attrInt(w, "column", l.column);
            try formats.attr(w, "construct", l.construct);
            try formats.attrInt(w, "level", l.level);
            try w.writeAll("/>\n");
        }
        for (e.nesting.decided) |d| {
            try w.writeAll("        <decided");
            try formats.attrInt(w, "line", d.line);
            try formats.attrInt(w, "column", d.column);
            try formats.attr(w, "construct", d.construct);
            try formats.attr(w, "why", d.why);
            try w.writeAll("/>\n");
        }
        try w.writeAll("      </nesting>\n      <lines");
        inline for (.{ "value", "span", "blank", "comment", "closer", "nested", "returned" }) |field| try formats.attrInt(w, field, @field(e.lines, field));
        try w.print("/>\n      <params value=\"{d}\" weighted=\"{d}\">\n", .{ e.params.value, e.params.weighted });
        for (e.params.each) |p| {
            try w.writeAll("        <param");
            try formats.attr(w, "name", p.name);
            try formats.attr(w, "type", p.type);
            try formats.attrInt(w, "weight", p.weight);
            try formats.attr(w, "why", p.why);
            try w.writeAll("/>\n");
        }
        try w.writeAll("      </params>\n");
        try writeTallyXml(w, e);
        try writeRegionsXml(w, e);
        try w.writeAll("    </explanation>\n");
    }
    try w.writeAll("  </explanations>\n</gnarl>\n");
}

/// The `<test_code>` element.
fn writeTestCodeXml(w: *Writer, t: TestCode) Writer.Error!void {
    try w.writeAll("      <test_code>\n");
    if (t.in) |in| {
        try w.writeAll("        <in");
        try formats.attr(w, "name", in.name);
        try formats.attrInt(w, "line", in.line);
        try w.writeAll("/>\n");
    }
    for (t.used_at) |line| try w.print("        <used_at line=\"{d}\"/>\n", .{line});
    try w.writeAll("      </test_code>\n");
}

fn writeCognitiveXml(w: *Writer, e: Explanation) Writer.Error!void {
    try w.print("      <cognitive value=\"{d}\">\n", .{e.cognitive.value});
    for (e.cognitive.costs) |cost| {
        try w.writeAll("        <cost");
        try formats.attrInt(w, "line", cost.line);
        try formats.attrInt(w, "column", cost.column);
        try formats.attr(w, "construct", cost.construct);
        try formats.attrInt(w, "adds", cost.adds);
        try formats.attrInt(w, "depth", cost.depth);
        try formats.attr(w, "why", cost.why);
        try w.writeAll("/>\n");
    }
    try w.writeAll("      </cognitive>\n");
}

pub const delimited_columns = [_][]const u8{ "path", "line", "name", "metric", "item", "at", "value", "why" };

/// A header row, then a row per item: for each metric its total, then
/// what makes it, so a metric's rows other than `total` add up to it
/// (`base` 1 for cyclomatic; the line kinds for lines, `span` aside). A
/// cognitive cost's `why` says how much of it is for its depth.
fn writeDelimited(w: *Writer, kind: formats.Delimited, explanations: []const Explanation) Writer.Error!void {
    try formats.header(w, kind, &delimited_columns);
    for (explanations) |e| {
        const row: Item = .{ .w = w, .kind = kind, .e = e };
        if (e.test_code) |t| try row.put("test_code", "", "", 0, t);
        try row.put("cyclomatic", "total", "", e.cyclomatic.value, "");
        if (e.dispatch) try row.put("cyclomatic", "dispatch", "", 0, "a flat dispatch: its cognitive is within its warning, so no limit holds its cyclomatic");
        try row.put("cyclomatic", "base", "", 1, "");
        for (e.cyclomatic.branches) |b| try row.putAt("cyclomatic", b.construct, b.line, b.column, b.adds, b.why);
        try row.put("cognitive", "total", "", e.cognitive.value, "");
        for (e.cognitive.costs) |c| try row.putAt("cognitive", c.construct, c.line, c.column, c.adds, Cost.Reason{ .cost = c });
        try putNesting(row, e);
        try row.put("lines", "total", "", e.lines.value, "");
        inline for (.{ "span", "blank", "comment", "closer", "nested", "returned" }) |field| try row.put("lines", field, "", @field(e.lines, field), "");
        try row.put("params", "total", "", e.params.value, "");
        try row.put("params", "weighted", "", e.params.weighted, "");
        for (e.params.each) |p| try row.put("params", Typed{ .param = p }, "", p.weight, p.why);
        try putTally(row, e);
        try putRegions(row, e);
    }
}

/// Nesting's rows: its total, each level of the deepest chain at its
/// level, and each decision made at compile time, 0, `why` saying so.
fn putNesting(row: Item, e: Explanation) Writer.Error!void {
    try row.put("nesting", "total", "", e.nesting.value, "");
    for (e.nesting.chain) |l| try row.putAt("nesting", l.construct, l.line, l.column, l.level, "");
    for (e.nesting.decided) |d| try row.putAt("nesting", d.construct, d.line, d.column, 0, d.why);
}

/// The tally's rows: each construct counted, 1, at its place; `returns a
/// type` when it does; and each unknown, 0, said in `why`.
fn putTally(row: Item, e: Explanation) Writer.Error!void {
    const t = e.comptime_tally;
    for (t.items) |item| try row.putAt("comptime", item.construct, item.line, item.column, 1, "");
    if (t.returns_type) try row.put("comptime", "returns a type", "", 1, "its methods are measured on their own");
    for (t.unknown) |u| try row.put("comptime", "unknown", "", 0, u);
}

/// The `<comptime_tally>` element.
fn writeTallyXml(w: *Writer, e: Explanation) Writer.Error!void {
    const t = e.comptime_tally;
    try w.writeAll("      <comptime_tally");
    try formats.attrBool(w, "returns_type", t.returns_type);
    try w.writeAll(">\n");
    for (t.items) |item| {
        try w.writeAll("        <item");
        try formats.attrInt(w, "line", item.line);
        try formats.attrInt(w, "column", item.column);
        try formats.attr(w, "construct", item.construct);
        try w.writeAll("/>\n");
    }
    for (t.unknown) |u| {
        try w.writeAll("        <unknown");
        try formats.attr(w, "text", u);
        try w.writeAll("/>\n");
    }
    try w.writeAll("      </comptime_tally>\n");
}

/// The tally, when there is anything to say: each construct where it is,
/// then what the source cannot show.
fn writeTallyText(w: *Writer, e: Explanation) Writer.Error!void {
    const t = e.comptime_tally;
    if (t.items.len == 0 and t.unknown.len == 0 and !t.returns_type) return;
    try w.print("comptime: {d} construct{s} counted{s}\n", .{ t.items.len, if (t.items.len == 1) "" else "s", if (t.returns_type) "; returns a type, whose methods are measured on their own" else "" });
    var width: usize = 0;
    for (t.items) |item| width = @max(width, std.fmt.count("{d}:{d}", .{ item.line, item.column }));
    for (t.items) |item| {
        try writeAt(w, item.line, item.column, width);
        try w.print("{s}\n", .{item.construct});
    }
    for (t.unknown) |u| try w.print("  unknown from the source: {s}\n", .{u});
}

fn writeTallyMarkdown(w: *Writer, e: Explanation) Writer.Error!void {
    const t = e.comptime_tally;
    if (t.items.len == 0 and t.unknown.len == 0 and !t.returns_type) return;
    try w.print("\n**comptime**: {d} construct{s} counted{s}.\n", .{ t.items.len, if (t.items.len == 1) "" else "s", if (t.returns_type) "; returns a type, whose methods are measured on their own" else "" });
    if (t.items.len > 0) {
        try w.writeAll("\n| at | construct |\n| --- | --- |\n");
        for (t.items) |item| try w.print("| {d}:{d} | {f} |\n", .{ item.line, item.column, Code{ .text = item.construct } });
    }
    for (t.unknown) |u| try w.print("\nUnknown from the source: {s}.\n", .{u});
}

/// A region's rows, a metric each, `at` its lines and `why` its first
/// line; and a range's.
fn putRegions(row: Item, e: Explanation) Writer.Error!void {
    var buffer: [24]u8 = undefined;
    for (e.regions) |r| {
        const at = std.mem.print(&buffer, "{d}-{d}", .{ r.first_line, r.last_line }) catch unreachable;
        inline for (.{ "cyclomatic", "cognitive", "lines", "nesting" }) |field| try row.put("region", field, at, @field(r, field), r.text);
    }
    if (e.range) |range| try putRange(row, "range", range);
    for (e.suggestions) |s| try putRange(row, "suggestion", s);
}

/// A range's rows, under `metric`: `range` for lines asked about,
/// `suggestion` for one worth lifting out.
fn putRange(row: Item, metric: []const u8, range: Range) Writer.Error!void {
    var buffer: [24]u8 = undefined;
    const at = std.mem.print(&buffer, "{d}-{d}", .{ range.first_line, range.last_line }) catch unreachable;
    inline for (.{ "cyclomatic", "cognitive", "depth", "lines", "nesting" }) |field| try row.put(metric, field, at, @field(range, field), "");
    for (range.leaving) |l| try row.putAt(metric, l.construct, l.line, l.column, 1, if (regions.waits(l.construct)) "runs after the lines" else "leaves the lines");
    for (range.needs) |n| try row.put(metric, "needs", at, 1, n.name);
    for (range.gives) |g| try row.put(metric, "gives", at, 1, g.name);
    inline for (.{ "cyclomatic", "cognitive", "nesting", "params" }) |field| try row.put(metric, "helper." ++ field, at, @field(range.extracted.helper, field), "");
    inline for (.{ "cyclomatic", "cognitive", "lines" }) |field| try row.put(metric, "rest." ++ field, at, @field(range.extracted.rest, field), "");
}

/// The `<regions>` element, and `<range>` when lines were asked about.
fn writeRegionsXml(w: *Writer, e: Explanation) Writer.Error!void {
    try w.writeAll("      <regions>\n");
    for (e.regions) |r| {
        try w.writeAll("        <region");
        inline for (.{ "first_line", "last_line", "statements", "cyclomatic", "cognitive", "lines", "nesting", "level" }) |field| try formats.attrInt(w, field, @field(r, field));
        try formats.attr(w, "text", r.text);
        try w.writeAll("/>\n");
    }
    try w.writeAll("      </regions>\n");
    if (e.range) |range| try writeRangeXml(w, "range", range, "      ");
    if (e.suggestions.len == 0) return;
    try w.writeAll("      <suggestions>\n");
    for (e.suggestions) |s| try writeRangeXml(w, "suggestion", s, "        ");
    try w.writeAll("      </suggestions>\n");
}

/// A range as the element `name`, its attributes the json's numbers, its
/// children the lists and the estimate.
fn writeRangeXml(w: *Writer, name: []const u8, range: Range, indent: []const u8) Writer.Error!void {
    try w.print("{s}<{s}", .{ indent, name });
    inline for (.{ "first_line", "last_line", "cyclomatic", "cognitive", "depth", "lines", "nesting" }) |field| try formats.attrInt(w, field, @field(range, field));
    try w.writeAll(">\n");
    for (range.leaving) |l| {
        try w.print("{s}  <leaving", .{indent});
        try formats.attrInt(w, "line", l.line);
        try formats.attrInt(w, "column", l.column);
        try formats.attr(w, "construct", l.construct);
        try w.writeAll("/>\n");
    }
    for (range.needs) |n| {
        try w.print("{s}  <needs", .{indent});
        try formats.attr(w, "name", n.name);
        try formats.attr(w, "type", n.type);
        try w.writeAll("/>\n");
    }
    for (range.gives) |g| {
        try w.print("{s}  <gives", .{indent});
        try formats.attr(w, "name", g.name);
        try formats.attr(w, "type", g.type);
        try formats.attr(w, "why", g.why);
        try w.writeAll("/>\n");
    }
    try w.print("{s}  <extracted>\n{s}    <helper", .{ indent, indent });
    inline for (.{ "cyclomatic", "cognitive", "nesting", "params" }) |field| try formats.attrInt(w, field, @field(range.extracted.helper, field));
    try w.print("/>\n{s}    <rest", .{indent});
    inline for (.{ "cyclomatic", "cognitive", "lines" }) |field| try formats.attrInt(w, field, @field(range.extracted.rest, field));
    try w.print("/>\n{s}  </extracted>\n{s}</{s}>\n", .{ indent, indent, name });
}

/// The ranges worth lifting out, a line each.
fn writeSuggestionsText(w: *Writer, e: Explanation) Writer.Error!void {
    if (e.suggestions.len == 0) return;
    try w.writeAll("worth lifting out, best first; --explain path:A-B says more of each:\n");
    for (e.suggestions) |s| {
        try w.print("  {d}-{d}  ", .{ s.first_line, s.last_line });
        try writeSuggestion(w, e, s);
        try w.writeByte('\n');
    }
}

fn writeSuggestionsMarkdown(w: *Writer, e: Explanation) Writer.Error!void {
    if (e.suggestions.len == 0) return;
    try w.writeAll("\n**worth lifting out**, best first; `--explain path:A-B` says more of each:\n\n");
    for (e.suggestions) |s| {
        try w.print("- lines {d}-{d}: ", .{ s.first_line, s.last_line });
        try writeSuggestion(w, e, s);
        try w.writeAll(".\n");
    }
}

/// A suggestion's estimate, what it would give back, and the jumps that
/// leave it.
fn writeSuggestion(w: *Writer, e: Explanation, s: Range) Writer.Error!void {
    const x = s.extracted;
    try w.print("a function of cyclomatic {d}, cognitive {d}, params {d}; {s} keeps cyclomatic {d}, cognitive {d}", .{ x.helper.cyclomatic, x.helper.cognitive, x.helper.params, e.name, x.rest.cyclomatic, x.rest.cognitive });
    for (s.gives, 0..) |g, i| try w.print("{s}{s}", .{ if (i == 0) "; gives back " else ", ", g.name });
    const waiting = countWaiting(s.leaving);
    const jumping = s.leaving.len - waiting;
    if (jumping > 0) try w.print("; {d} jump{s} leave{s} it", .{ jumping, if (jumping == 1) "" else "s", if (jumping == 1) "s" else "" });
    if (waiting > 0) try w.print("; {d} defer{s} would run too early", .{ waiting, if (waiting == 1) "" else "s" });
}

/// How many of `leaving` are a `defer` or an `errdefer`.
fn countWaiting(leaving: []const Leaving) usize {
    var n: usize = 0;
    for (leaving) |l| n += @intFromBool(regions.waits(l.construct));
    return n;
}

/// The regions as a report lists them: each that adds something, and
/// each run of statements between those that adds nothing, as one.
const RegionRows = struct {
    all: []const Region,
    i: usize = 0,

    fn next(it: *RegionRows) ?Region {
        if (it.i >= it.all.len) return null;
        var row = it.all[it.i];
        it.i += 1;
        if (!idle(row)) return row;
        while (it.i < it.all.len and idle(it.all[it.i]) and it.all[it.i].level == row.level) : (it.i += 1) {
            const more = it.all[it.i];
            row.last_line = more.last_line;
            row.statements += more.statements;
            row.lines += more.lines;
            row.nesting = @max(row.nesting, more.nesting);
        }
        return row;
    }

    fn idle(r: Region) bool {
        return r.statements > 0 and r.cyclomatic == 0 and r.cognitive == 0;
    }

    /// Whether there is anything to compare: two regions that add.
    fn worthListing(all: []const Region) bool {
        var n: usize = 0;
        for (all) |r| n += @intFromBool(r.cyclomatic > 0 or r.cognitive > 0);
        return n >= 2;
    }
};

/// A region's lines, as `12` or `12-30`. `buffer` holds two u32s and what
/// is between them, 21 bytes, as every buffer of 24 here does.
fn lineSpan(buffer: []u8, r: Region) []const u8 {
    if (r.first_line == r.last_line) return std.mem.print(buffer, "{d}", .{r.first_line}) catch unreachable;
    return std.mem.print(buffer, "{d}-{d}", .{ r.first_line, r.last_line }) catch unreachable;
}

/// A region's first line, cut to a width a table row can carry.
fn shortText(text: []const u8) struct { []const u8, []const u8 } {
    if (text.len <= 60) return .{ text, "" };
    var cut: usize = 57;
    while (cut > 0 and text[cut] & 0xC0 == 0x80) cut -= 1;
    return .{ text[0..cut], "..." };
}

/// What the regions header says: whether a statement was opened.
fn regionsHeading(all: []const Region) []const u8 {
    for (all) |r| if (r.level > 0) return "the signature and the body's statements, one that held most of the cost opened into its parts (indented); what each adds";
    return "the signature and the body's statements, what each adds";
}

/// When there is nothing to compare, for a function over a limit: where
/// all of its cost is.
fn writeLoneRegion(w: *Writer, e: Explanation, format: enum { text, md }) Writer.Error!void {
    if (e.trips.len == 0) return;
    const r = for (e.regions) |r| {
        if (r.cyclomatic > 0 or r.cognitive > 0) break r;
    } else return;
    var buffer: [24]u8 = undefined;
    const at = lineSpan(&buffer, r);
    switch (format) {
        .text => try w.print("regions: all of it is in lines {s}, which open no further; --explain {s}:A-B says what a range inside them costs\n", .{ at, e.path }),
        .md => try w.print("\n**regions**: all of it is in lines {s}, which open no further; `--explain {s}:A-B` says what a range inside them costs.\n", .{ at, e.path }),
    }
}

fn writeRegionsText(w: *Writer, e: Explanation) Writer.Error!void {
    const all = e.regions;
    if (!RegionRows.worthListing(all)) return writeLoneRegion(w, e, .text);
    var buffer: [24]u8 = undefined;
    const width = @max("lines".len, lineSpan(&buffer, .{ .first_line = all[all.len - 1].last_line, .last_line = all[all.len - 1].last_line + 1, .statements = 0, .cyclomatic = 0, .cognitive = 0, .lines = 0, .nesting = 0, .text = "", .level = 0 }).len);
    try w.print("regions: {s}\n  lines", .{regionsHeading(all)});
    try w.splatByteAll(' ', width - "lines".len + 2);
    try w.writeAll("cyclomatic  cognitive  logical  deepest\n");
    var rows: RegionRows = .{ .all = all };
    while (rows.next()) |r| {
        const at = lineSpan(&buffer, r);
        try w.print("  {s}", .{at});
        try w.splatByteAll(' ', width - at.len + 2);
        try writePadded(w, "+{d}", r.cyclomatic, "cyclomatic".len + 2);
        try writePadded(w, "+{d}", r.cognitive, "cognitive".len + 2);
        try writePadded(w, "{d}", r.lines, "logical".len + 2);
        try writePadded(w, "{d}", r.nesting, "deepest".len + 2);
        const text, const more = shortText(r.text);
        try w.splatByteAll(' ', 2 * r.level);
        try w.print("{s}{s}", .{ text, more });
        if (r.statements > 1) try w.print("  ({d} statements)", .{r.statements});
        try w.writeByte('\n');
    }
}

fn writePadded(w: *Writer, comptime format: []const u8, n: u32, width: usize) Writer.Error!void {
    try w.print(format, .{n});
    try w.splatByteAll(' ', width -| std.fmt.count(format, .{n}));
}

fn writeRegionsMarkdown(w: *Writer, e: Explanation) Writer.Error!void {
    const all = e.regions;
    if (!RegionRows.worthListing(all)) return writeLoneRegion(w, e, .md);
    try w.print("\n**regions**: {s}.\n\n| lines | level | cyclomatic | cognitive | logical | deepest | starts |\n| --- | ---: | ---: | ---: | ---: | ---: | --- |\n", .{regionsHeading(all)});
    var buffer: [24]u8 = undefined;
    var rows: RegionRows = .{ .all = all };
    while (rows.next()) |r| {
        const text, const more = shortText(r.text);
        try w.print("| {s} | {d} | {d} | {d} | {d} | {d} | {f}", .{ lineSpan(&buffer, r), r.level, r.cyclomatic, r.cognitive, r.lines, r.nesting, Code{ .text = text, .more = more } });
        if (r.statements > 1) try w.print(" ({d} statements)", .{r.statements});
        try w.writeAll(" |\n");
    }
}

fn writeRangeMarkdown(w: *Writer, e: Explanation, r: Range) Writer.Error!void {
    try w.print("**lines {d}-{d}**: cyclomatic +{d}, cognitive +{d} ({d} of it for depth), {d} logical lines, the deepest level {d}.\n\n", .{ r.first_line, r.last_line, r.cyclomatic, r.cognitive, r.depth, r.lines, r.nesting });
    const x = r.extracted;
    try w.print("Moved into a function of its own, about: that function cyclomatic {d}, cognitive {d}, nesting {d}, params {d}; {f} keeps cyclomatic {d}, cognitive {d}, lines {d}.\n\nIt ", .{ x.helper.cyclomatic, x.helper.cognitive, x.helper.nesting, x.helper.params, Code{ .text = e.name, .in = .prose }, x.rest.cyclomatic, x.rest.cognitive, x.rest.lines });
    try writeFlow(w, r);
    try w.writeAll(".\n\n");
    try writeLeaving(w, r.leaving);
    try w.writeAll(".\n");
}

/// What lines asked about cost, and about what moving them out would
/// leave; in place of the whole explanation.
fn writeRangeText(w: *Writer, e: Explanation, r: Range) Writer.Error!void {
    try w.print("lines {d}-{d}: cyclomatic +{d}, cognitive +{d} ({d} of it for depth), {d} logical lines, the deepest level {d}\n", .{ r.first_line, r.last_line, r.cyclomatic, r.cognitive, r.depth, r.lines, r.nesting });
    const x = r.extracted;
    try w.print("moved into a function of its own, about: that function cyclomatic {d}, cognitive {d}, nesting {d}, params {d}; {s} keeps cyclomatic {d}, cognitive {d}, lines {d}\n", .{ x.helper.cyclomatic, x.helper.cognitive, x.helper.nesting, x.helper.params, e.name, x.rest.cyclomatic, x.rest.cognitive, x.rest.lines });
    try writeFlow(w, r);
    try w.writeByte('\n');
    try writeLeaving(w, r.leaving);
    try w.writeByte('\n');
}

/// The jumps that leave a range, each where it is, or that none does; and
/// each `defer` in it that waits for more than the range.
fn writeLeaving(w: *Writer, leaving: []const Leaving) Writer.Error!void {
    const waiting = countWaiting(leaving);
    const jumping = leaving.len - waiting;
    if (jumping == 0) {
        try w.writeAll("no return, break or continue leaves those lines");
    } else {
        try w.print("{d} jump{s} leave{s} those lines and would need reworking if they moved: ", .{ jumping, if (jumping == 1) "" else "s", if (jumping == 1) "s" else "" });
        try writeEach(w, leaving, false);
    }
    if (waiting == 0) return;
    try w.print("; {d} defer{s} run{s} when a block that goes on past them ends, and would run too early if they moved: ", .{ waiting, if (waiting == 1) "" else "s", if (waiting == 1) "s" else "" });
    try writeEach(w, leaving, true);
}

/// Where each of `leaving` is, of those that wait or of those that jump.
fn writeEach(w: *Writer, leaving: []const Leaving, waiting: bool) Writer.Error!void {
    var first = true;
    for (leaving) |l| {
        if (regions.waits(l.construct) != waiting) continue;
        try w.print("{s}{s} at {d}:{d}", .{ if (first) "" else ", ", l.construct, l.line, l.column });
        first = false;
    }
}

/// A parameter as its row's item: `name: type`.
const Typed = struct {
    param: params.Param,

    pub fn format(t: Typed, w: *Writer) Writer.Error!void {
        try w.print("{s}: {s}", .{ t.param.name, t.param.type });
    }
};

/// One row of the csv or tsv explanation, for `writeDelimited`.
const Item = struct {
    w: *Writer,
    kind: formats.Delimited,
    e: Explanation,

    /// `item` and `why` are each a string, or what prints as one with
    /// `{f}`.
    fn put(r: Item, metric: []const u8, item: anytype, at: []const u8, value: u32, why: anytype) Writer.Error!void {
        try formats.field(r.w, r.kind, true, r.e.path);
        try formats.fieldInt(r.w, r.kind, false, r.e.line);
        try formats.field(r.w, r.kind, false, r.e.name);
        try formats.field(r.w, r.kind, false, metric);
        try r.any(item);
        try formats.field(r.w, r.kind, false, at);
        try formats.fieldInt(r.w, r.kind, false, value);
        try r.any(why);
        try r.w.writeByte('\n');
    }

    fn any(r: Item, value: anytype) Writer.Error!void {
        try formats.fieldPrint(r.w, r.kind, false, if (@typeInfo(@TypeOf(value)) == .@"struct") "{f}" else "{s}", .{value});
    }

    fn putAt(r: Item, metric: []const u8, item: []const u8, line: u32, column: u32, value: u32, why: anytype) Writer.Error!void {
        var buffer: [24]u8 = undefined;
        try r.put(metric, item, std.mem.print(&buffer, "{d}:{d}", .{ line, column }) catch unreachable, value, why);
    }
};

/// The class of code it is held to, and what makes it test code when that
/// is not that it is a test block: `test code: only test code uses it, at
/// lines 40, 52`.
fn writeClass(w: *Writer, e: Explanation) Writer.Error!void {
    try w.writeAll(e.class.text());
    if (e.test_code) |t| try w.print(": {f}", .{t});
}

/// `, over the warning limit (10)` for a metric over one, else nothing.
fn writeOver(w: *Writer, e: Explanation, metric: Metric) Writer.Error!void {
    if (metric == .cyclomatic and e.dispatch) return w.writeAll(", a flat dispatch held to no limit, its cognitive within its warning");
    for (e.trips) |trip| if (trip.metric == metric) {
        try w.print(", over the {t} limit ({d})", .{ trip.level, trip.limit });
    };
}

/// How wide the place and construct columns of the text are: as wide as
/// the widest row any section lists.
const Widths = struct {
    at: usize = 0,
    construct: usize = 0,

    fn of(e: Explanation) Widths {
        var ws: Widths = .{};
        for (e.cyclomatic.branches) |b| if (b.adds > 0) ws.fit(b.line, b.column, b.construct);
        for (e.cognitive.costs) |c| if (c.adds > 0) ws.fit(c.line, c.column, c.construct);
        for (e.nesting.chain) |l| ws.fit(l.line, l.column, l.construct);
        return ws;
    }

    fn fit(ws: *Widths, line: u32, column: u32, construct: []const u8) void {
        ws.at = @max(ws.at, std.fmt.count("{d}:{d}", .{ line, column }));
        ws.construct = @max(ws.construct, construct.len);
    }

    /// A row's place and construct, padded to the columns.
    fn writeRow(ws: Widths, w: *Writer, line: u32, column: u32, construct: []const u8) Writer.Error!void {
        try writeAt(w, line, column, ws.at);
        try w.print("{s}", .{construct});
        try w.splatByteAll(' ', ws.construct - construct.len + 2);
    }
};

fn writeText(w: *Writer, e: Explanation) Writer.Error!void {
    try w.print("{s}:{d}  {s}  (", .{ e.path, e.line, e.name });
    try writeClass(w, e);
    try w.writeAll(")\n\n");
    if (e.range) |r| return writeRangeText(w, e, r);
    const ws: Widths = .of(e);

    try w.print("cyclomatic {d}", .{e.cyclomatic.value});
    try writeOver(w, e, .cyclomatic);
    try w.writeAll(if (adding(e.cyclomatic.branches) > 0) ": 1, and 1 for each of these\n" else ": 1, nothing branches\n");
    for (e.cyclomatic.branches) |b| if (b.adds > 0) {
        try ws.writeRow(w, b.line, b.column, b.construct);
        try w.print("+{d}\n", .{b.adds});
    };
    try writeNotCounted(w, e.cyclomatic.branches, .text, "adds nothing");

    try writeCognitiveText(w, e, ws);

    try w.print("nesting {d}", .{e.nesting.value});
    try writeOver(w, e, .nesting);
    try w.writeAll(if (e.nesting.chain.len > 0) ": the deepest chain\n" else ": no construct opens a level\n");
    for (e.nesting.chain) |l| {
        try ws.writeRow(w, l.line, l.column, l.construct);
        try w.print(" {d}\n", .{l.level});
    }
    try writeNotCounted(w, e.nesting.decided, .text, "opens no level");

    try w.print("lines {d}", .{e.lines.value});
    try writeOver(w, e, .lines);
    try writeLinesLeftOut(w, e);
    try w.writeAll("\n");

    try w.print("params {d}", .{e.params.value});
    try writeOver(w, e, .params);
    try w.print(", weighted {d}", .{e.params.weighted});
    try writeOver(w, e, .params_weighted);
    try w.writeAll(if (e.params.each.len > 0) "\n" else ": none\n");
    var name_width: usize = 0;
    var type_width: usize = 0;
    for (e.params.each) |p| {
        name_width = @max(name_width, p.name.len);
        type_width = @max(type_width, std.fmt.count("{f}", .{Folded{ .text = p.type }}));
    }
    for (e.params.each) |p| {
        try w.print("  {s}", .{p.name});
        try w.splatByteAll(' ', name_width - p.name.len + 2);
        const written: Folded = .{ .text = p.type };
        try w.print("{f}", .{written});
        try w.splatByteAll(' ', type_width - std.fmt.count("{f}", .{written}) + 2);
        try w.print("{d}", .{p.weight});
        if (p.why.len > 0) try w.print("  {s}", .{p.why});
        try w.writeByte('\n');
    }
    try writeTallyText(w, e);
    try writeRegionsText(w, e);
    try writeSuggestionsText(w, e);
}

fn writeCognitiveText(w: *Writer, e: Explanation, ws: Widths) Writer.Error!void {
    try w.print("cognitive {d}", .{e.cognitive.value});
    try writeOver(w, e, .cognitive);
    try w.writeAll(if (adding(e.cognitive.costs) > 0) ": the sum of these\n" else ": nothing costs\n");
    for (e.cognitive.costs) |c| if (c.adds > 0) {
        try ws.writeRow(w, c.line, c.column, c.construct);
        try w.print("+{d}", .{c.adds});
        if (c.depth > 0 or c.why.len > 0) try w.writeAll("  ");
        try w.print("{f}\n", .{Cost.Reason{ .cost = c }});
    };
    try writeNotCounted(w, e.cognitive.costs, .text, "adds nothing");
}

/// How many of the constructs listed (branches or costs) add something.
fn adding(items: anytype) usize {
    var n: usize = 0;
    for (items) |item| n += @intFromBool(item.adds > 0);
    return n;
}

/// What the lines count leaves out, as the text and markdown say it after
/// the count. The type a function returns is named only when it has one.
fn writeLinesLeftOut(w: *Writer, e: Explanation) Writer.Error!void {
    const l = e.lines;
    try w.print(" of the {d} from signature to closing brace; not counted: {d} blank, {d} comment, {d} closing, {d} in nested functions", .{
        l.span, l.blank, l.comment, l.closer, l.nested,
    });
    if (l.returned > 0) try w.print(", {d} in the type it returns", .{l.returned});
}

/// For each kind of construct that counts for nothing, one line: where
/// each one is, what it does not do (`says`: "adds nothing"), and why.
/// `items` are a metric's branches or costs, those that add something
/// left out, or nesting's decisions made at compile time.
fn writeNotCounted(w: *Writer, items: anytype, format: enum { text, md }, says: []const u8) Writer.Error!void {
    for (items, 0..) |b, i| {
        if (adds(b) or firstOfKind(items, b) != i) continue;
        switch (format) {
            .text => try w.print("  {s} at ", .{b.construct}),
            .md => try w.print("\n{f} at ", .{Code{ .text = b.construct, .in = .prose }}),
        }
        try writePlacesOfKind(w, items[i..]);
        try w.print(" {s}: {s}{s}\n", .{ says, b.why, if (format == .md) "." else "" });
    }
}

/// Where each of `items` of the kind of the first is: `12:5, 14:9`.
fn writePlacesOfKind(w: *Writer, items: anytype) Writer.Error!void {
    for (items, 0..) |item, i| if (sameKind(item, items[0])) {
        try w.print("{s}{d}:{d}", .{ if (i == 0) "" else ", ", item.line, item.column });
    };
}

/// Where the first of `items` of the kind of `item`, which is one of them,
/// is.
fn firstOfKind(items: anytype, item: std.meta.Elem(@TypeOf(items))) usize {
    return for (items, 0..) |other, i| {
        if (sameKind(other, item)) break i;
    } else unreachable;
}

/// Whether `item` adds to its metric; a decision nesting lists has no
/// `adds`, and adds nothing.
fn adds(item: anytype) bool {
    return @hasField(@TypeOf(item), "adds") and item.adds > 0;
}

fn sameKind(a: anytype, b: @TypeOf(a)) bool {
    return !adds(a) and !adds(b) and std.mem.eql(u8, a.construct, b.construct) and std.mem.eql(u8, a.why, b.why);
}

fn writeAt(w: *Writer, line: u32, column: u32, width: usize) Writer.Error!void {
    try w.print("  {d}:{d}", .{ line, column });
    try w.splatByteAll(' ', width - std.fmt.count("{d}:{d}", .{ line, column }) + 2);
}

fn writeMarkdown(w: *Writer, e: Explanation) Writer.Error!void {
    try w.print("### {f} at {f} (", .{ Code{ .text = e.name, .in = .prose }, Code{ .text = e.path, .line = e.line, .in = .prose } });
    try writeClass(w, e);
    try w.writeAll(")\n\n");
    if (e.range) |r| return writeRangeMarkdown(w, e, r);

    try w.print("**cyclomatic {d}**", .{e.cyclomatic.value});
    try writeOver(w, e, .cyclomatic);
    if (adding(e.cyclomatic.branches) == 0) {
        try w.writeAll(": 1, nothing branches.\n");
    } else {
        try w.writeAll(": 1, and 1 for each of these.\n\n| at | construct |\n| --- | --- |\n");
        for (e.cyclomatic.branches) |b| if (b.adds > 0) try w.print("| {d}:{d} | {f} |\n", .{ b.line, b.column, Code{ .text = b.construct } });
    }
    try writeNotCounted(w, e.cyclomatic.branches, .md, "adds nothing");
    try writeCognitiveMarkdown(w, e);
    try writeNestingMarkdown(w, e);

    try w.print("\n**lines {d}**", .{e.lines.value});
    try writeOver(w, e, .lines);
    try writeLinesLeftOut(w, e);
    try w.writeAll(".\n");

    try writeParamsMarkdown(w, e);
    try writeTallyMarkdown(w, e);
    try writeRegionsMarkdown(w, e);
    try writeSuggestionsMarkdown(w, e);
}

fn writeNestingMarkdown(w: *Writer, e: Explanation) Writer.Error!void {
    try w.print("\n**nesting {d}**", .{e.nesting.value});
    try writeOver(w, e, .nesting);
    if (e.nesting.chain.len == 0) {
        try w.writeAll(": no construct opens a level.\n");
    } else {
        try w.writeAll(": the deepest chain.\n\n| at | construct | level |\n| --- | --- | ---: |\n");
        for (e.nesting.chain) |l| try w.print("| {d}:{d} | {f} | {d} |\n", .{ l.line, l.column, Code{ .text = l.construct }, l.level });
    }
    try writeNotCounted(w, e.nesting.decided, .md, "opens no level");
}

fn writeParamsMarkdown(w: *Writer, e: Explanation) Writer.Error!void {
    try w.print("\n**params {d}**", .{e.params.value});
    try writeOver(w, e, .params);
    try w.print(", weighted {d}", .{e.params.weighted});
    try writeOver(w, e, .params_weighted);
    if (e.params.each.len == 0) return w.writeAll(": none.\n");
    try w.writeAll(".\n\n| name | type | weight | why |\n| --- | --- | ---: | --- |\n");
    for (e.params.each) |p| try w.print("| {f} | {f} | {d} | {s} |\n", .{ Code{ .text = p.name }, Code{ .text = p.type }, p.weight, p.why });
}

fn writeCognitiveMarkdown(w: *Writer, e: Explanation) Writer.Error!void {
    try w.print("\n**cognitive {d}**", .{e.cognitive.value});
    try writeOver(w, e, .cognitive);
    if (adding(e.cognitive.costs) == 0) {
        try w.writeAll(": nothing costs.\n");
    } else {
        try w.writeAll(": the sum of these.\n\n| at | construct | adds | why |\n| --- | --- | ---: | --- |\n");
        for (e.cognitive.costs) |c| if (c.adds > 0) {
            try w.print("| {d}:{d} | {f} | {d} | {f} |\n", .{ c.line, c.column, Code{ .text = c.construct }, c.adds, Cost.Reason{ .cost = c } });
        };
    }
    try writeNotCounted(w, e.cognitive.costs, .md, "adds nothing");
}

const sample =
    \\const S = struct {
    \\    fn pick(s: *S, gpa: Allocator, x: u8) !u8 {
    \\        if (x > 3 and x < 9) {
    \\            for (s.items) |item| {
    \\                // the first big one
    \\                if (item > x) return item;
    \\            }
    \\        }
    \\        return try s.fallback(gpa);
    \\    }
    \\};
    \\fn other() void {}
;

/// Explains what `texts` select in `sample`, read as `a.zig`.
fn explainSample(arena: Allocator, texts: []const []const u8) !Explained {
    return explainSource(arena, sample, texts);
}

const Explained = struct { explanations: []const Explanation, all_found: bool };

fn explainSource(arena: Allocator, source: [:0]const u8, texts: []const []const u8) !Explained {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    var search: Search = try .init(arena, texts);
    try search.file(arena, arena, "a.zig", &tree, .normal, .defaults);
    var said: Messages = .{ .arena = arena, .echo = false };
    const r = try search.results(arena, &said);
    return .{ .explanations = r.explanations, .all_found = r.all_found };
}

test "Search: by the line the report prints, by any line inside, by a name or its end" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const r = try explainSample(arena, &.{ "a.zig:2", "a.zig:6", "S.pick", "pick", "a.zig:12" });
    try std.testing.expect(r.all_found);
    for (r.explanations[0..4]) |e| try std.testing.expectEqualStrings("S.pick", e.name);
    try std.testing.expectEqualStrings("other", r.explanations[4].name);
    // Its lines, signature to closing brace, the same span lines counts.
    const pick = r.explanations[0];
    try std.testing.expectEqual(2, pick.line);
    try std.testing.expectEqual(10, pick.end_line);
    try std.testing.expectEqual(pick.lines.span, pick.end_line - pick.line + 1);
    try std.testing.expectEqual(12, r.explanations[4].end_line);
}

test "the reasons add up to the numbers" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const e = (try explainSample(arena_state.allocator(), &.{"S.pick"})).explanations[0];
    // 1 + if + and + for + if; the try is listed and adds nothing.
    try std.testing.expectEqual(5, e.cyclomatic.value);
    var sum: u32 = 1;
    for (e.cyclomatic.branches) |b| sum += b.adds;
    try std.testing.expectEqual(e.cyclomatic.value, sum);
    // if 1, and 1, for 2, if 3, the return in the loop 1.
    try std.testing.expectEqual(8, e.cognitive.value);
    var cost: u32 = 0;
    for (e.cognitive.costs) |c| cost += c.adds;
    try std.testing.expectEqual(e.cognitive.value, cost);
    try std.testing.expectEqual(3, e.nesting.value);
    try std.testing.expectEqual(3, e.nesting.chain.len);
    try std.testing.expectEqual(e.lines.span, e.lines.value + e.lines.blank + e.lines.comment + e.lines.closer + e.lines.nested + e.lines.returned);
    try std.testing.expectEqual(1, e.params.value);
}

test "write: text" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: Writer.Allocating = .init(arena);
    try write(&out.writer, .text, (try explainSample(arena, &.{"pick"})).explanations, .{ .version = "0.0.0" });
    try std.testing.expectEqualStrings(
        \\a.zig:2  S.pick  (normal code)
        \\
        \\cyclomatic 5: 1, and 1 for each of these
        \\  3:9   if      +1
        \\  3:19  and     +1
        \\  4:13  for     +1
        \\  6:17  if      +1
        \\  try at 9:16 adds nothing: a try passes an error on; it is not a branch
        \\cognitive 8: the sum of these
        \\  3:9   if      +1
        \\  3:19  and     +1
        \\  4:13  for     +2  1 for its depth
        \\  6:17  if      +3  2 for its depth
        \\  6:31  return  +1  inside a loop: it ends the loop too
        \\nesting 3: the deepest chain
        \\  3:9   if       1
        \\  4:13  for      2
        \\  6:17  if       3
        \\lines 5 of the 9 from signature to closing brace; not counted: 0 blank, 1 comment, 3 closing, 0 in nested functions
        \\params 1, weighted 1
        \\  s    *S         0  a leading self
        \\  gpa  Allocator  0  an Allocator: context, not input
        \\  x    u8         1
        \\comptime: 0 constructs counted
        \\  unknown from the source: the members of its inferred error set
        \\regions: the signature and the body's statements, one that held most of the cost opened into its parts (indented); what each adds
        \\  lines  cyclomatic  cognitive  logical  deepest
        \\  2      +0          +0         1        0        fn pick(s: *S, gpa: Allocator, x: u8) !u8 {
        \\  3      +2          +2         1        1        if (x > 3 and x < 9) {
        \\  4      +1          +2         1        2          for (s.items) |item| {
        \\  6      +1          +4         1        3            if (item > x) return item;
        \\  9      +0          +0         1        0        return try s.fallback(gpa);
        \\
    , out.written());
}

test "a range: what its lines add, and about what moving them out would leave" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The for in S.pick, lines 4 to 7.
    const r = try explainSample(arena, &.{"a.zig:4-7"});
    try std.testing.expect(r.all_found);
    try std.testing.expectEqualStrings("S.pick", r.explanations[0].name);
    var out: Writer.Allocating = .init(arena);
    try write(&out.writer, .text, r.explanations, .{ .version = "0.0.0" });
    // for one level in 2, if two 3, the return in the loop 1; lifted out,
    // both a level shallower: for 1, if 2, the return 1.
    try std.testing.expectEqualStrings(
        \\a.zig:2  S.pick  (normal code)
        \\
        \\lines 4-7: cyclomatic +2, cognitive +6 (3 of it for depth), 2 logical lines, the deepest level 3
        \\moved into a function of its own, about: that function cyclomatic 3, cognitive 4, nesting 2, params 1; S.pick keeps cyclomatic 3, cognitive 2, lines 4
        \\it would take s: *S, x: u8; and give back nothing
        \\1 jump leaves those lines and would need reworking if they moved: return at 6:31
        \\
    , out.written());
}

test "regions: each that adds a row, the runs between that add nothing one" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa,
        \\fn f(xs: []const u8, c: bool) u8 {
        \\    const n = xs.len;
        \\    var m: usize = 0;
        \\    for (xs) |x| {
        \\        if (x == 0) m += 1;
        \\    }
        \\    if (c and n > m) return 1;
        \\    return 0;
        \\}
    , .{});
    defer tree.deinit(gpa);
    var search: Search = try .init(arena, &.{"f"});
    try search.file(arena, arena, "a.zig", &tree, .normal, .defaults);
    var said: Messages = .{ .arena = arena, .echo = false };
    const found = try search.results(arena, &said);
    var out: Writer.Allocating = .init(arena);
    try write(&out.writer, .text, found.explanations, .{ .version = "0.0.0" });
    const text = out.written();
    try std.testing.expectEqualStrings(
        \\regions: the signature and the body's statements, what each adds
        \\  lines  cyclomatic  cognitive  logical  deepest
        \\  1      +0          +0         1        0        fn f(xs: []const u8, c: bool) u8 {
        \\  2-3    +0          +0         2        0        const n = xs.len;  (2 statements)
        \\  4-6    +2          +3         2        2        for (xs) |x| {
        \\  7      +2          +2         1        1        if (c and n > m) return 1;
        \\  8      +0          +0         1        0        return 0;
        \\
    , text[std.mem.find(u8, text, "regions:").?..]);
}

test "suggestions: for a function over a limit, the cuts worth making, best first" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa,
        \\fn route(xs: []const u8, c: bool) u8 {
        \\    var n: u8 = 0;
        \\    for (xs) |x| {
        \\        if (x > 0) {
        \\            if (c) {
        \\                if (x > 9) n += 2 else n += 1;
        \\            }
        \\        }
        \\    }
        \\    return n;
        \\}
    , .{});
    defer tree.deinit(gpa);
    var search: Search = try .init(arena, &.{"route"});
    var classes: thresholds.Classes = .defaults;
    classes.normal.cognitive = .{ .warning = 5 };
    try search.file(arena, arena, "a.zig", &tree, .normal, classes);
    var said: Messages = .{ .arena = arena, .echo = false };
    const found = try search.results(arena, &said);
    const e = found.explanations[0];
    // for 1, if 2, if 3, if 4, its else free (both branches expressions):
    // 10. The cut that leaves both sides smallest is the if (c) (5-7): a
    // function of if 1, if 2, and route keeps for 1, if 2. The cuts
    // around it or inside it overlap it, so are not named.
    try std.testing.expectEqual(10, e.cognitive.value);
    try std.testing.expectEqual(1, e.suggestions.len);
    const best = e.suggestions[0];
    try std.testing.expectEqual(5, best.first_line);
    try std.testing.expectEqual(7, best.last_line);
    try std.testing.expectEqual(3, best.extracted.helper.cognitive);
    try std.testing.expectEqual(3, best.extracted.rest.cognitive);
    try std.testing.expectEqualStrings("n", best.gives[0].name);
    var out: Writer.Allocating = .init(arena);
    try write(&out.writer, .text, found.explanations, .{ .version = "0.0.0" });
    try std.testing.expect(std.mem.find(u8, out.written(), "worth lifting out, best first; --explain path:A-B says more of each:\n  5-7  a function of cyclomatic 3, cognitive 3, params 3; route keeps cyclomatic 3, cognitive 3; gives back n\n") != null);
}

test "write: Markdown and JSON" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const explanations = (try explainSample(arena, &.{"other"})).explanations;
    var md: Writer.Allocating = .init(arena);
    try write(&md.writer, .md, explanations, .{ .version = "0.0.0" });
    try std.testing.expectEqualStrings(
        \\### `other` at `a.zig:12` (normal code)
        \\
        \\**cyclomatic 1**: 1, nothing branches.
        \\
        \\**cognitive 0**: nothing costs.
        \\
        \\**nesting 0**: no construct opens a level.
        \\
        \\**lines 1** of the 1 from signature to closing brace; not counted: 0 blank, 0 comment, 0 closing, 0 in nested functions.
        \\
        \\**params 0**, weighted 0: none.
        \\
    , md.written());

    var json: Writer.Allocating = .init(arena);
    const said = [_]Message{.{ .level = .@"error", .path = "nope", .text = "no function by that name in the files read" }};
    try write(&json.writer, .json, (try explainSample(arena, &.{"pick"})).explanations, .{ .version = "0.0.0", .messages = &said });
    const JsonMessage = struct { path: []const u8, line: ?u32, column: ?u32, text: []const u8, more: []const []const u8 };
    const Doc = struct { schema: u32, gnarl: []const u8, errors: []const JsonMessage, warnings: []const JsonMessage, notes: []const JsonMessage, explanations: []const Explanation };
    const doc = try std.json.parseFromSliceLeaky(Doc, arena, json.written(), .{});
    try std.testing.expectEqual(report.schema, doc.schema);
    try std.testing.expectEqualStrings("nope", doc.errors[0].path);
    try std.testing.expectEqual(0, doc.notes.len);
    try std.testing.expectEqualStrings("S.pick", doc.explanations[0].name);
    try std.testing.expectEqual(5, doc.explanations[0].cyclomatic.branches.len);
    try std.testing.expectEqualStrings("a leading self", doc.explanations[0].params.each[0].why);
}

test "write: a flat dispatch says its cyclomatic is held to no limit, in every format" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Twelve prongs, each a value: cyclomatic 13, cognitive 1.
    const source =
        \\fn kind(c: u8) u8 {
        \\    return switch (c) {
        \\        'a' => 1, 'b' => 2, 'c' => 3, 'd' => 4, 'e' => 5, 'f' => 6,
        \\        'g' => 7, 'h' => 8, 'i' => 9, 'j' => 10, 'k' => 11, 'l' => 12,
        \\        else => 0,
        \\    };
        \\}
    ;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    var search: Search = try .init(arena, &.{"kind"});
    try search.file(arena, arena, "a.zig", &tree, .normal, .defaults);
    var said: Messages = .{ .arena = arena, .echo = false };
    const explanations = (try search.results(arena, &said)).explanations;
    try std.testing.expect(explanations[0].dispatch);
    try std.testing.expectEqual(0, explanations[0].trips.len);
    inline for (.{
        .{ report.Format.text, "\ncyclomatic 13, a flat dispatch held to no limit, its cognitive within its warning: 1, and 1 for each of these\n" },
        .{ report.Format.md, "**cyclomatic 13**, a flat dispatch held to no limit, its cognitive within its warning: " },
        .{ report.Format.json, "\"dispatch\":true" },
        .{ report.Format.xml, " dispatch=\"true\"" },
        .{ report.Format.csv, ",cyclomatic,dispatch,,0," },
    }) |case| {
        var out: Writer.Allocating = .init(arena);
        try write(&out.writer, case[0], explanations, .{ .version = "0.0.0" });
        if (std.mem.find(u8, out.written(), case[1]) == null) {
            std.debug.print("{t}: no {s} in:\n{s}\n", .{ case[0], case[1], out.written() });
            return error.TestUnexpectedResult;
        }
    }
}

test "write: a decision made at compile time opens no level, in every format" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Two switches and an if, all on what is known at compile time, and a
    // run-time if inside them at level 1.
    const source =
        \\fn kind(comptime T: type, x: u8) u8 {
        \\    switch (@typeInfo(T)) {
        \\        .pointer => |p| switch (p.size) {
        \\            .slice => if (p.child == u8) {
        \\                if (x > 0) return 1;
        \\            },
        \\            else => {},
        \\        },
        \\        else => {},
        \\    }
        \\    return 0;
        \\}
    ;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    var search: Search = try .init(arena, &.{"kind"});
    try search.file(arena, arena, "a.zig", &tree, .normal, .defaults);
    var said: Messages = .{ .arena = arena, .echo = false };
    const explanations = (try search.results(arena, &said)).explanations;
    try std.testing.expectEqual(1, explanations[0].nesting.value);
    try std.testing.expectEqual(3, explanations[0].nesting.decided.len);
    const why = nesting.decided_why;
    inline for (.{
        .{ report.Format.text, "\nnesting 1: the deepest chain\n  5:17  if       1\n  switch at 2:5, 3:25 opens no level: " ++ why ++ "\n  if at 4:23 opens no level: " ++ why ++ "\n" },
        .{ report.Format.md, "\n`switch` at 2:5, 3:25 opens no level: " ++ why ++ ".\n\n`if` at 4:23 opens no level: " ++ why ++ ".\n" },
        .{ report.Format.json, "\"decided\":[{\"line\":2,\"column\":5,\"construct\":\"switch\",\"why\":\"" ++ why ++ "\"}," },
        .{ report.Format.xml, "<decided line=\"4\" column=\"23\" construct=\"if\" why=\"" ++ why ++ "\"/>" },
        .{ report.Format.csv, ",nesting,switch,3:25,0," ++ why ++ "\n" },
    }) |case| {
        var out: Writer.Allocating = .init(arena);
        try write(&out.writer, case[0], explanations, .{ .version = "0.0.0" });
        if (std.mem.find(u8, out.written(), case[1]) == null) {
            std.debug.print("{t}: no {s} in:\n{s}\n", .{ case[0], case[1], out.written() });
            return error.TestUnexpectedResult;
        }
    }
}

test "write: what makes a function test code, in every format" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        \\fn helper() void {}
        \\const Fake = struct {
        \\    fn send() void {}
        \\};
        \\test "t" {
        \\    const S = struct {
        \\        fn local() void {}
        \\    };
        \\    _ = S;
        \\    helper();
        \\    helper();
        \\    _ = Fake;
        \\}
        \\fn used() void {}
        \\pub fn api() void {
        \\    used();
        \\}
        \\test "u" {
        \\    used();
        \\    many(); many();
        \\    many();
        \\    many();
        \\    many();
        \\    many();
        \\    many();
        \\    many();
        \\}
        \\fn many() void {}
    ;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    var search: Search = try .init(arena, &.{ "helper", "Fake.send", "local", "used", "many" });
    try search.file(arena, arena, "a.zig", &tree, .normal, .defaults);
    var said: Messages = .{ .arena = arena, .echo = false };
    const explanations = (try search.results(arena, &said)).explanations;
    try std.testing.expectEqual(5, explanations.len);
    try std.testing.expectEqual(null, explanations[3].test_code);
    inline for (.{
        .{ report.Format.text, "a.zig:1  helper  (test code: only test code uses it, at lines 10, 11)\n" },
        .{ report.Format.text, "a.zig:3  Fake.send  (test code: declared in Fake at line 2, which only test code uses, at line 12)\n" },
        .{ report.Format.text, "a.zig:7  test \"t\".S.local  (test code: declared in test \"t\" at line 5)\n" },
        .{ report.Format.text, "a.zig:14  used  (normal code)\n" },
        .{ report.Format.text, "a.zig:28  many  (test code: only test code uses it, at lines 20, 21, 22, 23, 24 and 2 more)\n" },
        .{ report.Format.md, "### `helper` at `a.zig:1` (test code: only test code uses it, at lines 10, 11)\n" },
        .{ report.Format.json, "\"test_code\":{\"in\":null,\"used_at\":[10,11]}" },
        .{ report.Format.json, "\"test_code\":{\"in\":{\"name\":\"Fake\",\"line\":2},\"used_at\":[12]}" },
        .{ report.Format.json, "\"test_code\":null" },
        .{ report.Format.xml, "      <test_code>\n        <in name=\"test &quot;t&quot;\" line=\"5\"/>\n      </test_code>\n" },
        .{ report.Format.csv, "a.zig,1,helper,test_code,,,0,\"only test code uses it, at lines 10, 11\"\n" },
    }) |case| {
        var out: Writer.Allocating = .init(arena);
        try write(&out.writer, case[0], explanations, .{ .version = "0.0.0" });
        if (std.mem.find(u8, out.written(), case[1]) == null) {
            std.debug.print("{t}: no {s} in:\n{s}\n", .{ case[0], case[1], out.written() });
            return error.TestUnexpectedResult;
        }
    }
}

test "write: a |, a backtick and a type over several lines keep each Markdown row whole, and each text one" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        \\test "a|`b`" {
        \\    comptime var total: u8 = 0;
        \\    for (xs) |x| {
        \\        switch (x) {
        \\            '|', '`' => total += 1,
        \\            else => {},
        \\        }
        \\    }
        \\}
        \\fn f(opts: struct {
        \\    a: u8,
        \\    b: u8 = '|',
        \\}, x: ?u8) void {
        \\    if (x) |y| {
        \\        while (it.next()) |z| g(y | z, opts);
        \\    }
        \\    for (0..2) |i| g(i, opts);
        \\}
        \\
    ;
    const got = (try explainSource(arena, source, &.{ "a.zig:1", "f", "a.zig:14-16" })).explanations;
    var md: Writer.Allocating = .init(arena);
    try write(&md.writer, .md, got, .{ .version = "0.0.0" });
    try formats.expectWholeTables(md.written());
    for ([_][]const u8{
        "### ``test \"a|`b`\"`` at `a.zig:1` (",
        "| ``prong '\\|', '`'`` |\n",
        "| `opts` | `struct { a: u8, b: u8 = '\\|', }` | 1 |  |\n",
        "| `if (x) \\|y\\| {` |\n",
    }) |line| try std.testing.expect(std.mem.find(u8, md.written(), line) != null);

    var text: Writer.Allocating = .init(arena);
    try write(&text.writer, .text, got, .{ .version = "0.0.0" });
    try std.testing.expect(std.mem.find(u8, text.written(), "\n  opts  struct { a: u8, b: u8 = '|', }  1\n  x     ?u8                             1\n") != null);
    // What the lines asked about would take, on one line too.
    try std.testing.expect(std.mem.find(u8, text.written(), "opts: struct { a: u8, b: u8 = '|', }") != null);
}

test "write: csv and tsv hold a long name and a long parameter type whole" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const name: [800]u8 = @splat('n');
    const field: [600]u8 = @splat('a');
    const e = (try explainSource(arena, "test \"" ++ name ++ "\" {\n    const S = struct {\n        fn f(x: struct { " ++ field ++ ": u8 }) void {\n            _ = x;\n        }\n    };\n    _ = S;\n}\n", &.{"f"})).explanations[0];
    for ([_]formats.Delimited{ .csv, .tsv }) |kind| {
        var out: Writer.Allocating = .init(arena);
        try writeDelimited(&out.writer, kind, &.{e});
        var seen: usize = 0;
        for (try formats.readDelimited(arena, kind, out.written())) |row| {
            if (std.mem.eql(u8, row[3], "test_code")) {
                try std.testing.expectEqualStrings("declared in test \"" ++ name ++ "\" at line 1", row[7]);
                seen += 1;
            } else if (std.mem.startsWith(u8, row[4], "x")) {
                try std.testing.expectEqualStrings("x: struct { " ++ field ++ ": u8 }", row[4]);
                seen += 1;
            }
        }
        try std.testing.expectEqual(2, seen);
    }
}

test "write: xml, csv and tsv say what json does" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const explanations = (try explainSample(arena, &.{"pick"})).explanations;

    var xml: Writer.Allocating = .init(arena);
    try write(&xml.writer, .xml, explanations, .{ .version = "0.0.0" });
    const doc = try formats.readXml(arena, xml.written());
    const e = doc.child("explanations").?.children[0];
    try std.testing.expectEqualStrings("S.pick", e.get("name").?);
    try std.testing.expectEqualStrings("5", e.child("cyclomatic").?.get("value").?);
    try std.testing.expectEqual(5, e.child("cyclomatic").?.children.len);
    try std.testing.expectEqualStrings("8", e.child("cognitive").?.get("value").?);
    try std.testing.expectEqualStrings("2", e.child("cognitive").?.children[3].get("depth").?);
    try std.testing.expectEqualStrings("3", e.child("nesting").?.children[2].get("level").?);
    try std.testing.expectEqualStrings("9", e.child("lines").?.get("span").?);
    try std.testing.expectEqualStrings("Allocator", e.child("params").?.children[1].get("type").?);

    for ([_]report.Format{ .csv, .tsv }) |format| {
        var out: Writer.Allocating = .init(arena);
        try write(&out.writer, format, explanations, .{ .version = "0.0.0" });
        const table = try formats.readDelimited(arena, if (format == .csv) .csv else .tsv, out.written());
        for (delimited_columns, table[0]) |want, got| try std.testing.expectEqualStrings(want, got);
        // The rows say what the totals are made of: cyclomatic's items add
        // up to it, nesting's deepest level is it, and params counts the
        // parameters that weigh anything.
        const metrics = [_][]const u8{ "cyclomatic", "nesting", "lines", "params", "cognitive", "region", "range", "comptime" };
        var totals: [metrics.len]u32 = @splat(0);
        var cyclomatic_sum: u32 = 0;
        var cognitive_sum: u32 = 0;
        var deepest: u32 = 0;
        var counted: u32 = 0;
        for (table[1..]) |row| {
            const m = for (metrics, 0..) |name, i| {
                if (std.mem.eql(u8, row[3], name)) break i;
            } else return error.UnknownMetric;
            const value = try std.fmt.parseInt(u32, row[6], 10);
            if (std.mem.eql(u8, row[4], "total")) {
                totals[m] = value;
                continue;
            }
            switch (m) {
                0 => cyclomatic_sum += value,
                4 => cognitive_sum += value,
                1 => deepest = @max(deepest, value),
                3 => if (!std.mem.eql(u8, row[4], "weighted")) {
                    counted += @intFromBool(value > 0);
                },
                else => {},
            }
        }
        try std.testing.expectEqual(totals[0], cyclomatic_sum);
        try std.testing.expectEqual(totals[4], cognitive_sum);
        try std.testing.expectEqual(totals[1], deepest);
        try std.testing.expectEqual(totals[3], counted);
        try std.testing.expectEqualStrings("cyclomatic", table[3][3]);
        try std.testing.expectEqualStrings("if", table[3][4]);
        try std.testing.expectEqualStrings("3:9", table[3][5]);
    }
}

/// Asserts `element` says all that the json object `value` does: each
/// number and text as an attribute, each object as a child, each item of a
/// list as a child named as the list is.
fn expectSameFields(value: std.json.Value, element: formats.Element) !void {
    const object = value.object;
    var children: usize = 0;
    var attributes: usize = 0;
    var it = object.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        errdefer std.debug.print("{s} in <{s}>\n", .{ name, element.name });
        switch (entry.value_ptr.*) {
            .integer => |n| {
                attributes += 1;
                try std.testing.expectEqual(n, try std.fmt.parseInt(i64, element.get(name) orelse return error.NoAttribute, 10));
            },
            .string => |s| {
                attributes += 1;
                try std.testing.expectEqualStrings(s, element.get(name) orelse return error.NoAttribute);
            },
            .object => {
                children += 1;
                try expectSameFields(entry.value_ptr.*, element.child(name) orelse return error.NoChild);
            },
            .array => |list| {
                var i: usize = 0;
                for (element.children) |c| if (std.mem.eql(u8, c.name, name)) {
                    if (i == list.items.len) return error.TooMany;
                    try expectSameFields(list.items[i], c);
                    i += 1;
                };
                try std.testing.expectEqual(list.items.len, i);
                children += i;
            },
            else => return error.Unexpected,
        }
    }
    try std.testing.expectEqual(children, element.children.len);
    try std.testing.expectEqual(attributes, element.attrs.len);
}

/// The value of the row of `table` for `metric` that counts `construct` at
/// `at`; an error when there is not one.
fn rowValue(table: []const []const []const u8, metric: []const u8, construct: []const u8, at: []const u8) !i64 {
    var found: ?i64 = null;
    for (table[1..]) |row| {
        if (!std.mem.eql(u8, row[3], metric) or !std.mem.eql(u8, row[4], construct) or !std.mem.eql(u8, row[5], at)) continue;
        if (found != null) return error.GivenTwice;
        found = try std.fmt.parseInt(i64, row[6], 10);
    }
    return found orelse {
        std.debug.print("no row {s} {s} {s}\n", .{ metric, construct, at });
        return error.NoRow;
    };
}

/// Asserts the rows of `table` under `metric` say what the json `range`
/// does.
fn expectRangeRows(arena: Allocator, table: []const []const []const u8, metric: []const u8, range: std.json.Value) !void {
    const object = range.object;
    const at = try arena.print("{d}-{d}", .{ object.get("first_line").?.integer, object.get("last_line").?.integer });
    for ([_][]const u8{ "cyclomatic", "cognitive", "depth", "lines", "nesting" }) |name| {
        try std.testing.expectEqual(object.get(name).?.integer, try rowValue(table, metric, name, at));
    }
    for ([_][]const u8{ "helper", "rest" }) |part| {
        var it = object.get("extracted").?.object.get(part).?.object.iterator();
        while (it.next()) |entry| {
            try std.testing.expectEqual(entry.value_ptr.integer, try rowValue(table, metric, try arena.print("{s}.{s}", .{ part, entry.key_ptr.* }), at));
        }
    }
    for (object.get("leaving").?.array.items) |l| {
        const where = try arena.print("{d}:{d}", .{ l.object.get("line").?.integer, l.object.get("column").?.integer });
        try std.testing.expectEqual(1, try rowValue(table, metric, l.object.get("construct").?.string, where));
    }
    for ([_][]const u8{ "needs", "gives" }) |list| {
        var i: usize = 0;
        for (table[1..]) |row| if (std.mem.eql(u8, row[3], metric) and std.mem.eql(u8, row[4], list) and std.mem.eql(u8, row[5], at)) {
            try std.testing.expectEqualStrings(object.get(list).?.array.items[i].object.get("name").?.string, row[7]);
            i += 1;
        };
        try std.testing.expectEqual(object.get(list).?.array.items.len, i);
    }
}

test "write: a function's regions, a range and each suggestion are the same in xml, csv and tsv as in json" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        \\fn long(xs: []const u8, a: u8, b: u8) !u8 {
        \\    var total: u8 = 0;
        \\    var seen: u8 = 0;
        \\    for (xs) |x| {
        \\        if (x == a) {
        \\            if (x > b) { if (a > b) total += x; } else if (x < b) { seen += 1; }
        \\            if (x > 1 and a > 1 or b > 1) { while (seen < x) : (seen += 1) { if (seen == a) break; } }
        \\        }
        \\        if (x == b) {
        \\            if (x > a) { if (a > b) total += x; } else if (x < a) { seen += 1; }
        \\            if (x > 2 and a > 2 or b > 2) { while (seen < x) : (seen += 1) { if (seen == b) return error.Full; } }
        \\        }
        \\    }
        \\    return total + seen;
        \\}
    ;
    // Lines 9 to 12 read what is above them, change both variables, which
    // the return below reads, and return from the function.
    const explanations = (try explainSource(arena, source, &.{"a.zig:9-12"})).explanations;

    var json: Writer.Allocating = .init(arena);
    try write(&json.writer, .json, explanations, .{ .version = "0.0.0" });
    const doc = try std.json.parseFromSliceLeaky(std.json.Value, arena, json.written(), .{});
    const want = doc.object.get("explanations").?.array.items[0].object;
    const range = want.get("range").?;
    // Each list has something in it, or nothing below reads it.
    for ([_][]const u8{ "leaving", "needs", "gives" }) |list| try std.testing.expect(range.object.get(list).?.array.items.len > 0);
    try std.testing.expect(want.get("suggestions").?.array.items.len > 0);
    var parts: usize = 0;
    for (want.get("regions").?.array.items) |r| parts += @intFromBool(r.object.get("level").?.integer > 0);
    try std.testing.expect(parts > 1);

    var xml: Writer.Allocating = .init(arena);
    try write(&xml.writer, .xml, explanations, .{ .version = "0.0.0" });
    const got = (try formats.readXml(arena, xml.written())).child("explanations").?.children[0];
    try expectSameFields(range, got.child("range").?);
    for ([_][2][]const u8{ .{ "regions", "region" }, .{ "suggestions", "suggestion" } }) |list| {
        const items = want.get(list[0]).?.array.items;
        const elements = got.child(list[0]).?.children;
        try std.testing.expectEqual(items.len, elements.len);
        for (items, elements) |item, element| {
            try std.testing.expectEqualStrings(list[1], element.name);
            try expectSameFields(item, element);
        }
    }

    for ([_]report.Format{ .csv, .tsv }) |format| {
        var out: Writer.Allocating = .init(arena);
        try write(&out.writer, format, explanations, .{ .version = "0.0.0" });
        const table = try formats.readDelimited(arena, if (format == .csv) .csv else .tsv, out.written());
        try expectRangeRows(arena, table, "range", range);
        for (want.get("suggestions").?.array.items) |s| try expectRangeRows(arena, table, "suggestion", s);
        // A region and its first part may span the same lines, so the rows
        // are read in order.
        var i: usize = 0;
        const regions_json = want.get("regions").?.array.items;
        for (table[1..]) |row| if (std.mem.eql(u8, row[3], "region")) {
            const names = [_][]const u8{ "cyclomatic", "cognitive", "lines", "nesting" };
            const region = regions_json[i / names.len].object;
            try std.testing.expectEqualStrings(names[i % names.len], row[4]);
            try std.testing.expectEqualStrings(try arena.print("{d}-{d}", .{ region.get("first_line").?.integer, region.get("last_line").?.integer }), row[5]);
            try std.testing.expectEqual(region.get(row[4]).?.integer, try std.fmt.parseInt(i64, row[6], 10));
            try std.testing.expectEqualStrings(region.get("text").?.string, row[7]);
            i += 1;
        };
        try std.testing.expectEqual(4 * regions_json.len, i);
    }
}

/// Asserts `e` has the numbers `row` does, and that its reasons, its lines
/// and its regions each add up to them.
pub fn expectAgrees(row: report.Row, e: Explanation) !void {
    try std.testing.expectEqual(row.cyclomatic, e.cyclomatic.value);
    try std.testing.expectEqual(row.cognitive, e.cognitive.value);
    var cost: u32 = 0;
    for (e.cognitive.costs) |c| cost += c.adds;
    try std.testing.expectEqual(e.cognitive.value, cost);
    // The regions add up to the totals.
    var regions_sum: Region = .{ .first_line = 0, .last_line = 0, .statements = 0, .cyclomatic = 1, .cognitive = 0, .lines = 0, .nesting = 0, .text = "", .level = 0 };
    for (e.regions) |r| {
        regions_sum.cyclomatic += r.cyclomatic;
        regions_sum.cognitive += r.cognitive;
        regions_sum.lines += r.lines;
        regions_sum.nesting = @max(regions_sum.nesting, r.nesting);
    }
    try std.testing.expectEqual(e.cyclomatic.value, regions_sum.cyclomatic);
    try std.testing.expectEqual(e.cognitive.value, regions_sum.cognitive);
    try std.testing.expectEqual(e.lines.value, regions_sum.lines);
    try std.testing.expectEqual(e.nesting.value, regions_sum.nesting);
    try std.testing.expectEqual(row.lines, e.lines.value);
    try std.testing.expectEqual(row.nesting, e.nesting.value);
    try std.testing.expectEqual(row.params, e.params.value);
    try std.testing.expectEqual(row.params_weighted, e.params.weighted);
    var sum: u32 = 1;
    for (e.cyclomatic.branches) |b| sum += b.adds;
    try std.testing.expectEqual(e.cyclomatic.value, sum);
    try std.testing.expectEqual(e.nesting.value, e.nesting.chain.len);
    try std.testing.expectEqual(e.lines.span, e.lines.value + e.lines.blank + e.lines.comment + e.lines.closer + e.lines.nested + e.lines.returned);
}

test "every golden fixture function: the explanation agrees with its golden row" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const measure = @import("measure.zig");
    var dir = try std.Io.Dir.cwd().openDir(io, "test/golden", .{ .iterate = true });
    defer dir.close(io);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var it = dir.iterate();
    var checked: usize = 0;
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        const source = try dir.readFileAllocOptions(io, entry.name, gpa, .limited(std.math.maxInt(u32)), .of(u8), 0);
        defer gpa.free(source);
        var tree = try Ast.parse(gpa, source, .{});
        defer tree.deinit(gpa);
        var rows: std.ArrayList(report.Row) = .empty;
        try measure.file(arena, arena, entry.name, &tree, .normal, &rows);
        var known: comptime_known.File = .{ .arena = arena, .tree = &tree };
        const r: Reading = try .init(arena, entry.name, &known, .normal, .defaults);
        for (r.listed, rows.items) |function, row| {
            try expectAgrees(row, try build(r, function, try known.decided(function), null));
            checked += 1;
        }
    }
    try std.testing.expect(checked > 100);
}

test "a labeled switch decided at compile time is named at its keyword by each metric, not at its label" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const explained = try explainSource(arena,
        \\fn f(x: T) u8 {
        \\    return out: switch (kind(x)) {
        \\        .int => break :out 1,
        \\        else => @compileError("no"),
        \\    };
        \\}
    , &.{"f"});
    var out: Writer.Allocating = .init(arena);
    try write(&out.writer, .text, explained.explanations, .{ .version = "0.0.0" });
    const text = out.written();
    try std.testing.expect(std.mem.find(u8, text, "switch at 2:17 adds nothing") != null);
    try std.testing.expect(std.mem.find(u8, text, "switch at 2:17 opens no level") != null);
    try std.testing.expect(std.mem.find(u8, text, "2:17  comptime switch") != null);
    try std.testing.expect(std.mem.find(u8, text, "2:12") == null);
}

test "a defer whose block goes on past the lines is said apart from the jumps, in text, csv and a suggestion" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const e = (try explainSource(arena,
        \\fn f(gpa: Allocator, xs: []const u8) !usize {
        \\    var list: List = .empty;
        \\    defer list.deinit(gpa);
        \\    errdefer note();
        \\    if (xs.len == 0) return 0;
        \\    return list.items.len;
        \\}
    , &.{ "a.zig:2-3", "a.zig:3-5" })).explanations;
    var out: Writer.Allocating = .init(arena);
    try writeLeaving(&out.writer, e[0].range.?.leaving);
    try std.testing.expectEqualStrings("no return, break or continue leaves those lines; 1 defer runs when a block that goes on past them ends, and would run too early if they moved: defer at 3:5", out.written());
    out.clearRetainingCapacity();
    try writeLeaving(&out.writer, e[1].range.?.leaving);
    try std.testing.expectEqualStrings("1 jump leaves those lines and would need reworking if they moved: return at 5:22; 2 defers run when a block that goes on past them ends, and would run too early if they moved: defer at 3:5, errdefer at 4:5", out.written());
    out.clearRetainingCapacity();
    try writeSuggestion(&out.writer, e[1], e[1].range.?);
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "; 1 jump leaves it; 2 defers would run too early"));
    out.clearRetainingCapacity();
    try write(&out.writer, .csv, e[0..1], .{ .version = "0.0.0" });
    try std.testing.expect(std.mem.find(u8, out.written(), "range,defer,3:5,1,runs after the lines") != null);
}

/// Checks what `a.zig:A-B`, of the first function of `before`, is estimated
/// at against what moving the lines gives: `after`, which has that function
/// as the move leaves it and then the one made of the lines.
fn expectEstimate(before: [:0]const u8, at: []const u8, after: [:0]const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const estimated = (try explainSource(arena, before, &.{at})).explanations[0].range.?.extracted;
    const tree = try Ast.parse(arena, after, .{});
    try std.testing.expectEqual(0, tree.errors.len);
    var rows: std.ArrayList(report.Row) = .empty;
    try @import("measure.zig").file(arena, arena, "a.zig", &tree, .normal, &rows);
    try std.testing.expectEqual(2, rows.items.len);
    const rest, const helper = rows.items[0..2].*;
    try std.testing.expectEqualDeep(regions.Extracted{
        .helper = .{ .cyclomatic = helper.cyclomatic, .cognitive = helper.cognitive, .nesting = helper.nesting, .params = helper.params },
        .rest = .{ .cyclomatic = rest.cyclomatic, .cognitive = rest.cognitive, .lines = rest.lines },
    }, estimated);
}

test "a range's estimate is what moving it gives: headed by a labeled block, which is a level but no structure" {
    try expectEstimate(
        \\fn f(xs: []const u8, limit: u8) u8 {
        \\    const v = blk: {
        \\        for (xs) |x| {
        \\            if (x > limit) break :blk x;
        \\        }
        \\        break :blk 0;
        \\    };
        \\    return v;
        \\}
    , "a.zig:2-7",
        \\fn f(xs: []const u8, limit: u8) u8 {
        \\    const v = lifted(xs, limit);
        \\    return v;
        \\}
        \\fn lifted(xs: []const u8, limit: u8) u8 {
        \\    const v = blk: {
        \\        for (xs) |x| {
        \\            if (x > limit) break :blk x;
        \\        }
        \\        break :blk 0;
        \\    };
        \\    return v;
        \\}
    );
}

test "a range's estimate is what moving it gives: from inside a loop and a decided if, its self and its context aside" {
    try expectEstimate(
        \\const S = struct {
        \\    top: u8,
        \\    fn f(self: *S, comptime T: type, gpa: std.mem.Allocator, arena: *std.heap.ArenaAllocator, fba: std.heap.FixedBufferAllocator, xs: []const T) void {
        \\        for (xs) |x| {
        \\            if (T == u8) {
        \\                if (x > self.top) {
        \\                    while (more(gpa, arena, fba)) self.top = x;
        \\                }
        \\            }
        \\        }
        \\    }
        \\};
    , "a.zig:6-8",
        \\const S = struct {
        \\    top: u8,
        \\    fn f(self: *S, comptime T: type, gpa: std.mem.Allocator, arena: *std.heap.ArenaAllocator, fba: std.heap.FixedBufferAllocator, xs: []const T) void {
        \\        for (xs) |x| {
        \\            if (T == u8) {
        \\                self.lifted(gpa, arena, fba, x);
        \\            }
        \\        }
        \\    }
        \\    fn lifted(self: *S, gpa: std.mem.Allocator, arena: *std.heap.ArenaAllocator, fba: std.heap.FixedBufferAllocator, x: u8) void {
        \\        if (x > self.top) {
        \\            while (more(gpa, arena, fba)) self.top = x;
        \\        }
        \\    }
        \\};
    );
}

test "a range's estimate is what moving it gives: a labeled block that is a statement is a level for nesting alone" {
    try expectEstimate(
        \\fn f(xs: []const u8, io: std.Io) void {
        \\    done: {
        \\        if (xs.len == 0) break :done;
        \\        for (xs) |x| {
        \\            if (x > 0 and x < 9) send(io, x);
        \\        }
        \\        flush(io);
        \\    }
        \\}
    , "a.zig:4-6",
        \\fn f(xs: []const u8, io: std.Io) void {
        \\    done: {
        \\        if (xs.len == 0) break :done;
        \\        lifted(xs, io);
        \\        flush(io);
        \\    }
        \\}
        \\fn lifted(xs: []const u8, io: std.Io) void {
        \\    for (xs) |x| {
        \\        if (x > 0 and x < 9) send(io, x);
        \\    }
        \\}
    );
}
