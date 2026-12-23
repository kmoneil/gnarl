//! Parameters: how many inputs a caller must give a function, in two
//! numbers.
//!
//! The count leaves out what is context rather than input: a leading self
//! (a first parameter whose type, past any `*` or `?`, is `@This()`, the
//! container's own name, or a name the container gives `@This()`), and an
//! `Allocator` or `Io` wherever it stands. The weighted count is the same
//! with a `type` parameter and an `anytype` counted twice: each is a
//! contract the caller must meet that the signature does not spell out.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;

const functions = @import("functions.zig");

pub const Count = struct {
    count: u32,
    weighted: u32,
};

/// The parameters of `function`. A test block has none.
pub fn count(tree: *const Ast, function: functions.Function) Count {
    // Only a list of each parameter could run out of memory.
    return walk(tree, function, null) catch unreachable;
}

/// One parameter, and what it adds.
pub const Param = struct {
    /// Its name, or "" when it has none.
    name: []const u8,
    /// Its type as written, or `anytype`.
    type: []const u8,
    /// What it adds to the weighted count; 0 when it is left out of both.
    weight: u32,
    /// Why it is left out or weighs 2.
    why: []const u8,
};

/// The counts of `function`, as `count` gives them, with each parameter
/// appended to `out`. Allocated with `arena`.
pub fn explain(arena: std.mem.Allocator, tree: *const Ast, function: functions.Function, out: *std.ArrayList(Param)) std.mem.Allocator.Error!Count {
    return walk(tree, function, .{ .arena = arena, .out = out });
}

const Sink = struct { arena: std.mem.Allocator, out: *std.ArrayList(Param) };

fn walk(tree: *const Ast, function: functions.Function, sink: ?Sink) std.mem.Allocator.Error!Count {
    var total: Count = .{ .count = 0, .weighted = 0 };
    if (function.kind == .@"test") return total;
    var buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, tree.nodeData(function.node).node_and_node[0]).?;
    var it = proto.iterate(tree);
    var first = true;
    while (it.next()) |param| {
        defer first = false;
        const weight, const why = weighParam(tree, function, param, first);
        if (sink) |s| try s.out.append(s.arena, .{
            .name = if (param.name_token) |t| tree.tokenSlice(t) else "",
            .type = if (param.type_expr) |t| text(tree, t) else tree.tokenSlice(param.anytype_ellipsis3.?),
            .weight = weight,
            .why = why,
        });
        if (weight == 0) continue;
        total.count += 1;
        total.weighted += weight;
    }
    return total;
}

/// What a parameter adds to the weighted count, and why when that is not 1.
pub const Weight = struct { u32, []const u8 };

/// What `param` adds, `first` when it leads the list.
fn weighParam(tree: *const Ast, function: functions.Function, param: Ast.full.FnProto.Param, first: bool) Weight {
    const type_expr = param.type_expr orelse return switch (tree.tokenTag(param.anytype_ellipsis3.?)) {
        .keyword_anytype => .{ 2, "anytype: a contract the signature does not spell out" },
        // `...`: what is past the named ones, which `@cVaArg` reads.
        else => .{ 0, "variadic" },
    };
    return weigh(tree, function, type_expr, first);
}

/// What a parameter of `function` typed `type_expr` adds, `first` when it
/// leads the list.
pub fn weigh(tree: *const Ast, function: functions.Function, type_expr: Node.Index, first: bool) Weight {
    if (first and isSelf(tree, type_expr, function)) return .{ 0, "a leading self" };
    if (contextName(tree, type_expr)) |name| return .{ 0, if (name[0] == 'A') "an Allocator: context, not input" else "an Io: context, not input" };
    if (isTypeType(tree, type_expr)) return .{ 2, "a type parameter: a contract the signature does not spell out" };
    return .{ 1, "" };
}

/// The source of `node`, first token to last.
fn text(tree: *const Ast, node: Node.Index) []const u8 {
    const last = tree.lastToken(node);
    return tree.source[tree.tokenStart(tree.firstToken(node)) .. tree.tokenStart(last) + tree.tokenSlice(last).len];
}

/// Whether `type_expr`, the first parameter's type, is the container the
/// function is declared in, or a `*` or `?` of it. A slice of it, or a
/// `[*]`, is a list of them: input, not the one the function is of.
fn isSelf(tree: *const Ast, type_expr: Node.Index, function: functions.Function) bool {
    const base = pastPointers(tree, type_expr) orelse return false;
    if (functions.isThis(tree, base)) return true;
    if (tree.nodeTag(base) != .identifier) return false;
    const name = tree.tokenSlice(tree.nodeMainToken(base));
    if (function.container_name) |token| {
        if (std.mem.eql(u8, name, tree.tokenSlice(token))) return true;
    }
    for (function.this_names) |token| if (std.mem.eql(u8, name, tree.tokenSlice(token))) return true;
    return false;
}

/// What `type_expr` is past any `*` and `?`, or null when one of them is a
/// slice or a pointer to many.
fn pastPointers(tree: *const Ast, type_expr: Node.Index) ?Node.Index {
    var base = type_expr;
    while (true) switch (tree.nodeTag(base)) {
        .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => {
            const pointer = tree.fullPtrType(base).?;
            if (pointer.size != .one) return null;
            base = pointer.ast.child_type;
        },
        .optional_type => base = tree.nodeData(base).node,
        else => return base,
    };
}

/// Whether the type `node` is an `Allocator` or an `Io`, named alone or as
/// the last field of a path (`std.mem.Allocator`).
fn contextName(tree: *const Ast, node: Node.Index) ?[]const u8 {
    const name_token = switch (tree.nodeTag(node)) {
        .identifier => tree.nodeMainToken(node),
        .field_access => tree.nodeData(node).node_and_token[1],
        else => return null,
    };
    const name = tree.tokenSlice(name_token);
    if (std.mem.eql(u8, name, "Allocator") or std.mem.eql(u8, name, "Io")) return name;
    return null;
}

/// Whether the type `node` is `type`.
fn isTypeType(tree: *const Ast, node: Node.Index) bool {
    return tree.nodeTag(node) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "type");
}

/// Checks each function in `source` has its expected counts, given a line
/// each as `name count weighted`.
fn expectCounts(source: [:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var got: std.ArrayList(u8) = .empty;
    for (try functions.list(arena, &tree)) |function| {
        const c = count(&tree, function);
        try got.print(arena, "{s} {d} {d}\n", .{ function.name, c.count, c.weighted });
        // The explanation gives the same counts.
        var each: std.ArrayList(Param) = .empty;
        try std.testing.expectEqual(c, try explain(arena, &tree, function, &each));
        var weighted: u32 = 0;
        for (each.items) |p| weighted += p.weight;
        try std.testing.expectEqual(c.weighted, weighted);
    }
    try std.testing.expectEqualStrings(expected, got.items);
}

test "explain: each parameter, its type as written, and why it is left out or weighs 2" {
    const gpa = std.testing.allocator;
    const source =
        \\const S = struct {
        \\    fn m(s: *const S, gpa: std.mem.Allocator, comptime T: type, x: anytype, n: []const T) void {}
        \\};
    ;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var each: std.ArrayList(Param) = .empty;
    const c = try explain(arena, &tree, (try functions.list(arena, &tree))[0], &each);
    try std.testing.expectEqual(Count{ .count = 3, .weighted = 5 }, c);
    var got: std.ArrayList(u8) = .empty;
    for (each.items) |p| try got.print(arena, "{s}|{s}|{d}|{s}\n", .{ p.name, p.type, p.weight, p.why });
    try std.testing.expectEqualStrings(
        \\s|*const S|0|a leading self
        \\gpa|std.mem.Allocator|0|an Allocator: context, not input
        \\T|type|2|a type parameter: a contract the signature does not spell out
        \\x|anytype|2|anytype: a contract the signature does not spell out
        \\n|[]const T|1|
        \\
    , got.items);
}

// Each count is worked out by hand in the comment beside it.

test "each parameter counts once" {
    try expectCounts(
        \\fn none() void {}
        \\fn two(a: u8, b: []const u8) void {}
        \\fn values(comptime n: usize, noalias p: *u8) void {}
    ,
        // A comptime value and a noalias pointer are plain parameters.
        \\none 0 0
        \\two 2 2
        \\values 2 2
        \\
    );
}

test "a leading self is left out, however the container is named" {
    try expectCounts(
        \\const S = struct {
        \\    const Self = @This();
        \\    fn byName(s: *S, x: u8) void {}
        \\    fn byThis(self: *const @This()) void {}
        \\    fn byAlias(self: Self, y: u8) void {}
        \\    fn optional(s: ?*S) void {}
        \\    fn notLeading(x: u8, s: *S) void {}
        \\    fn other(t: *T) void {}
        \\};
        \\const File = @This();
        \\fn fileMethod(f: *File, z: u8) void {}
        \\fn free(s: *S) void {}
    ,
        // Self dropped in the first four; only a leading one is; T is not
        // the container; the file's own alias is self at the top; S is not
        // the file.
        \\S.byName 1 1
        \\S.byThis 0 0
        \\S.byAlias 1 1
        \\S.optional 0 0
        \\S.notLeading 2 2
        \\S.other 1 1
        \\fileMethod 1 1
        \\free 1 1
        \\
    );
}

test "a slice of the container, or a pointer to many, is a parameter: a list, not self" {
    try expectCounts(
        \\const S = struct {
        \\    fn one(s: *S) void {}
        \\    fn aligned(s: *align(16) const S) void {}
        \\    fn slice(all: []const S) void {}
        \\    fn many(all: [*]S) void {}
        \\    fn ended(all: [*:end]const S) void {}
        \\    fn c(all: [*c]S) void {}
        \\    fn ofPointers(all: []const *S) void {}
        \\    fn toSlice(all: *[]S) void {}
        \\    fn maybe(all: ?[]const @This()) void {}
        \\};
    ,
        \\S.one 0 0
        \\S.aligned 0 0
        \\S.slice 1 1
        \\S.many 1 1
        \\S.ended 1 1
        \\S.c 1 1
        \\S.ofPointers 1 1
        \\S.toSlice 1 1
        \\S.maybe 1 1
        \\
    );
}

test "an Allocator or an Io is left out wherever it stands" {
    try expectCounts(
        \\fn ctx(gpa: std.mem.Allocator, io: std.Io, arena: Allocator, n: u8, w: *std.Io.Writer) void {}
        \\fn made(arena: *std.heap.ArenaAllocator, fba: std.heap.FixedBufferAllocator, b: FixedBufferAllocator) void {}
    ,
        // n and w: an Io.Writer is input, and so is what an allocator is
        // made of.
        \\ctx 2 2
        \\made 3 3
        \\
    );
}

test "a type parameter and an anytype weigh 2" {
    try expectCounts(
        \\fn generic(comptime T: type, value: T, x: anytype) void {}
        \\fn implicit(T: type) void {}
    ,
        // 3 parameters weighing 2 + 1 + 2; a type parameter needs no
        // comptime to weigh 2.
        \\generic 3 5
        \\implicit 1 2
        \\
    );
}

test "the struct a generic function returns, and one declared in a function" {
    try expectCounts(
        \\fn List(comptime T: type) type {
        \\    return struct {
        \\        const Self = @This();
        \\        fn append(self: *Self, gpa: Allocator, item: T) !void {}
        \\    };
        \\}
        \\fn outer() void {
        \\    const Local = struct {
        \\        fn m(l: Local) void {}
        \\    };
        \\}
        \\test "t" {}
    ,
        // T weighs 2; append's self and gpa are left out; Local is m's
        // container; a test has none.
        \\List 1 2
        \\List.append 1 1
        \\outer 0 0
        \\outer.Local.m 0 0
        \\test "t" 0 0
        \\
    );
}
