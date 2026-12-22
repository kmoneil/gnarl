//! What a range of a function's lines needs from the rest of it and must
//! give back, were the lines lifted into a function of their own: the
//! names it reads that the function declares outside them (its parameters,
//! locals and captures), which the new function would take; and the names
//! it assigns, or declares, that are read after it, which the new function
//! would have to return or take by pointer. In a loop, what is before the
//! lines is after them too, on the loop's next round. Setting a field or
//! an element of a `var` assigns the `var`; setting one through a pointer
//! or a slice does not, as what it points at is set wherever it is done.
//!
//! Names are matched by their text: Zig lets no local shadow another, so
//! within one function a name means one thing, but for siblings (two
//! blocks each with an `i`), which this may confuse. A field (`a.b`), an
//! enum literal, a label and a name declared outside the function are not
//! the function's, and are left out. Types are given where a declaration
//! writes them.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const children = @import("children.zig");
const functions = @import("functions.zig");
const lines = @import("lines.zig");
const params = @import("params.zig");

pub const Name = struct {
    name: []const u8,
    /// As its declaration writes it; empty when it does not.
    type: []const u8 = "",
};

pub const Given = struct {
    name: []const u8,
    type: []const u8 = "",
    /// `assigned in the lines` or `declared in the lines`, and read after
    /// them either way.
    why: []const u8,
};

pub const Flow = struct {
    needs: []const Name,
    gives: []const Given,
    /// How many of `needs` would count as parameters, by params.zig's rule:
    /// not an Allocator, an Io or the function's own self.
    params: u32,
};

/// What the tokens `first` to `last` of `function` need and give back.
/// Allocated with `arena`.
pub fn of(arena: Allocator, tree: *const Ast, function: functions.Function, first: Ast.TokenIndex, last: Ast.TokenIndex) Allocator.Error!Flow {
    var s: Scan = .{ .arena = arena, .tree = tree, .first = first, .last = last };
    try s.declarations(function);
    try s.assignments(function.node);
    try s.uses(function.node);
    return s.result();
}

const Decl = struct {
    token: Ast.TokenIndex,
    type: []const u8,
    kind: Kind,
    /// Whether it would count as a parameter; one whose declaration writes
    /// no type is taken to.
    counts: bool = true,
    /// Whether it holds its fields and elements itself: a `var` that is no
    /// pointer or slice, as far as its declaration shows.
    holds: bool = false,
};

/// A loop the lines are inside.
const Loop = struct {
    first: Ast.TokenIndex,
    /// Where each round starts: a `while`'s condition, a `for`'s body.
    round: Ast.TokenIndex,
};

/// A capture's name lives only in its own construct, so one in the lines
/// is never read after them: one of that name there is another's.
const Kind = enum { param, local, capture };

const Scan = struct {
    arena: Allocator,
    tree: *const Ast,
    first: Ast.TokenIndex,
    last: Ast.TokenIndex,
    /// Each name the function declares, by its text: where, and its type.
    decls: std.array_hash_map.String(Decl) = .empty,
    /// The names declared in the lines: they are the lines' own.
    inside: std.array_hash_map.String(Ast.TokenIndex) = .empty,
    /// Each token that only receives a value: a declaration's name, the
    /// target of a plain `=`.
    written_only: std.AutoHashMapUnmanaged(Ast.TokenIndex, void) = .empty,
    /// The names assigned in the lines, and where each first is.
    assigned: std.array_hash_map.String(Ast.TokenIndex) = .empty,
    /// The names read in the lines, and where each first is.
    read_in: std.array_hash_map.String(Ast.TokenIndex) = .empty,
    /// The names read before the lines, and where each last is.
    read_before: std.array_hash_map.String(Ast.TokenIndex) = .empty,
    read_after: std.array_hash_map.String(void) = .empty,
    loops: std.ArrayList(Loop) = .empty,
    nested: []const [2]Ast.TokenIndex = &.{},

    fn in(s: *const Scan, t: Ast.TokenIndex) bool {
        return s.first <= t and t <= s.last;
    }

    /// The parameters, the locals (`const`, `var`) and the captures.
    fn declarations(s: *Scan, function: functions.Function) Allocator.Error!void {
        const tree = s.tree;
        s.nested = (try lines.holes(s.arena, tree, function.node)).functions;
        if (function.kind == .@"fn") {
            var buffer: [1]Node.Index = undefined;
            const proto = tree.fullFnProto(&buffer, tree.nodeData(function.node).node_and_node[0]).?;
            var it = proto.iterate(tree);
            var leads = true;
            while (it.next()) |param| {
                defer leads = false;
                const t = param.name_token orelse continue;
                try s.declare(.{
                    .token = t,
                    .type = if (param.type_expr) |e| text(tree, e) else "anytype",
                    .kind = .param,
                    .counts = if (param.type_expr) |e| params.weigh(tree, function, e, leads)[0] > 0 else true,
                });
            }
        }
        var captured: std.ArrayList(Ast.TokenIndex) = .empty;
        var stack: std.ArrayList(Node.Index) = .empty;
        try children.append(s.arena, tree, function.node, &stack);
        while (stack.pop()) |node| {
            switch (tree.nodeTag(node)) {
                .fn_decl, .test_decl => continue,
                .simple_var_decl, .local_var_decl, .aligned_var_decl => {
                    const decl = tree.fullVarDecl(node).?;
                    try s.declare(.{
                        .token = decl.ast.mut_token + 1,
                        .type = if (decl.ast.type_node.unwrap()) |t| text(tree, t) else "",
                        .kind = .local,
                        .counts = if (decl.ast.type_node.unwrap()) |t| params.weigh(tree, function, t, false)[0] > 0 else true,
                        .holds = holdsItself(tree, decl),
                    });
                },
                else => try s.captures(node, &captured),
            }
            try children.append(s.arena, tree, node, &stack);
        }
        // Of two with one name, what is declared last is kept.
        std.mem.sort(Ast.TokenIndex, captured.items, {}, std.sort.asc(Ast.TokenIndex));
        for (captured.items) |t| try s.declare(.{ .token = t, .type = "", .kind = .capture });
    }

    /// Appends each name `node` captures: those of an `if` or a loop and
    /// of its `else`, a prong's, a `catch`'s.
    fn captures(s: *Scan, node: Node.Index, out: *std.ArrayList(Ast.TokenIndex)) Allocator.Error!void {
        const tree = s.tree;
        if (tree.fullIf(node)) |full| {
            try s.capturesFrom(full.payload_token, out);
            try s.capturesFrom(full.error_token, out);
        } else if (tree.fullWhile(node)) |full| {
            try s.capturesFrom(full.payload_token, out);
            try s.capturesFrom(full.error_token, out);
        } else if (tree.fullFor(node)) |full| {
            try s.capturesFrom(full.payload_token, out);
        } else if (tree.fullSwitchCase(node)) |full| {
            try s.capturesFrom(full.payload_token, out);
        } else if (tree.nodeTag(node) == .@"catch") {
            const keyword = tree.nodeMainToken(node);
            if (tree.tokenTag(keyword + 1) == .pipe) try s.capturesFrom(keyword + 2, out);
        }
    }

    /// Appends each name from `first`, the token after a capture's `|`, to
    /// its closing one: `x|`, `*x, i|`.
    fn capturesFrom(s: *Scan, first: ?Ast.TokenIndex, out: *std.ArrayList(Ast.TokenIndex)) Allocator.Error!void {
        var t = first orelse return;
        while (s.tree.tokenTag(t) != .pipe) : (t += 1) {
            if (s.tree.tokenTag(t) == .identifier) try out.append(s.arena, t);
        }
    }

    fn declare(s: *Scan, decl: Decl) Allocator.Error!void {
        const t = decl.token;
        const name = s.tree.tokenSlice(t);
        if (std.mem.eql(u8, name, "_") or s.inNested(t)) return;
        try s.written_only.put(s.arena, t, {});
        if (s.in(t)) try s.inside.put(s.arena, name, t);
        const seen = try s.decls.getOrPut(s.arena, name);
        if (!seen.found_existing or !s.in(t)) seen.value_ptr.* = decl;
    }

    /// The targets of assignments, a plain `=` only writing its target and
    /// a compound one (`+=`) reading it too; and the loops the lines are
    /// inside.
    fn assignments(s: *Scan, function: Node.Index) Allocator.Error!void {
        const tree = s.tree;
        var stack: std.ArrayList(Node.Index) = .empty;
        try children.append(s.arena, tree, function, &stack);
        while (stack.pop()) |node| {
            switch (tree.nodeTag(node)) {
                .fn_decl, .test_decl => continue,
                .assign, .assign_mul, .assign_div, .assign_mod, .assign_add, .assign_sub, .assign_shl, .assign_shl_sat, .assign_shr, .assign_bit_and, .assign_bit_xor, .assign_bit_or, .assign_mul_wrap, .assign_add_wrap, .assign_sub_wrap, .assign_mul_sat, .assign_add_sat, .assign_sub_sat => {
                    try s.assign(tree.nodeData(node).node_and_node[0], tree.nodeTag(node) == .assign);
                },
                .assign_destructure => for (tree.assignDestructure(node).ast.variables) |target| {
                    // A `const` or `var` among them is a declaration.
                    if (tree.fullVarDecl(target) == null) try s.assign(target, true);
                },
                .while_simple, .while_cont, .@"while", .for_simple, .@"for" => try s.around(node),
                else => {},
            }
            try children.append(s.arena, tree, node, &stack);
        }
    }

    /// `target` set by an `=`, or by a compound one, which is not `plain`.
    fn assign(s: *Scan, target: Node.Index, plain: bool) Allocator.Error!void {
        const tree = s.tree;
        const t = root(tree, target) orelse return;
        const name = tree.tokenSlice(t);
        if (tree.nodeTag(target) == .identifier) {
            if (plain) try s.written_only.put(s.arena, t, {});
        } else {
            const decl = s.decls.get(name) orelse return;
            if (!decl.holds) return;
        }
        if (!s.in(t)) return;
        const seen = try s.assigned.getOrPut(s.arena, name);
        if (!seen.found_existing or t < seen.value_ptr.*) seen.value_ptr.* = t;
    }

    /// Adds the loop `node` to `loops` when the lines are inside it.
    fn around(s: *Scan, node: Node.Index) Allocator.Error!void {
        const tree = s.tree;
        const first = tree.firstToken(node);
        if (first >= s.first or tree.lastToken(node) < s.last) return;
        const round = if (tree.fullWhile(node)) |full| full.ast.cond_expr else tree.fullFor(node).?.ast.then_expr;
        try s.loops.append(s.arena, .{ .first = first, .round = tree.firstToken(round) });
    }

    /// Each read of a name: an identifier that is not a declaration, a
    /// field, an enum literal, a label or the bare target of an `=`. A
    /// name in a type (`x: T`) is one.
    fn uses(s: *Scan, function: Node.Index) Allocator.Error!void {
        const tree = s.tree;
        var t = tree.firstToken(function);
        while (t <= tree.lastToken(function)) : (t += 1) {
            if (tree.tokenTag(t) != .identifier or !s.isRead(t)) continue;
            const name = tree.tokenSlice(t);
            if (!s.decls.contains(name)) continue;
            if (t < s.first) {
                try s.read_before.put(s.arena, name, t);
            } else if (t > s.last) {
                try s.read_after.put(s.arena, name, {});
            } else {
                const seen = try s.read_in.getOrPut(s.arena, name);
                if (!seen.found_existing) seen.value_ptr.* = t;
            }
        }
    }

    /// Whether `name`, assigned in the lines, is read on the next round of
    /// a loop they are inside and it is declared outside: read earlier in
    /// the loop, or in the lines before it is assigned there.
    fn carried(s: *const Scan, name: []const u8) bool {
        const declared = s.decls.get(name).?.token;
        const at_start = if (s.read_in.get(name)) |read| read <= s.assigned.get(name).? else false;
        const before = s.read_before.get(name);
        for (s.loops.items) |loop| {
            if (declared > loop.first) continue;
            if (at_start) return true;
            if (before) |t| if (t >= loop.round) return true;
        }
        return false;
    }

    fn isRead(s: *const Scan, t: Ast.TokenIndex) bool {
        const tree = s.tree;
        const before = tree.tokenTag(t - 1);
        if (before == .period) return false;
        // `break :blk`, `continue :outer`; past any other colon is a type.
        if (before == .colon and t > 1) switch (tree.tokenTag(t - 2)) {
            .keyword_break, .keyword_continue => return false,
            else => {},
        };
        // `blk: {`, `name: u8`; but in `[n:0]u8` and `xs[0..n :0]` the
        // colon is before a sentinel.
        if (tree.tokenTag(t + 1) == .colon and before != .l_bracket and before != .ellipsis2) return false;
        return !s.written_only.contains(t) and !s.inNested(t);
    }

    /// Whether `name` is declared in the lines by a `const` or `var`, the
    /// only declaration there that lives on after them.
    fn declaredLocal(s: *const Scan, name: []const u8) bool {
        const t = s.inside.get(name) orelse return false;
        const before = s.tree.tokenTag(t - 1);
        return before == .keyword_const or before == .keyword_var;
    }

    fn inNested(s: *const Scan, t: Ast.TokenIndex) bool {
        for (s.nested) |r| if (r[0] <= t and t <= r[1]) return true;
        return false;
    }

    fn result(s: *Scan) Allocator.Error!Flow {
        var needs: std.ArrayList(Name) = .empty;
        var counted: u32 = 0;
        for (s.read_in.keys()) |name| {
            if (s.inside.contains(name)) continue;
            const decl = s.decls.get(name).?;
            try needs.append(s.arena, .{ .name = name, .type = decl.type });
            counted += @intFromBool(decl.counts);
        }
        // In source order, those assigned first.
        s.assigned.sort(InOrder{ .at = s.assigned.values() });
        s.inside.sort(InOrder{ .at = s.inside.values() });
        var gives: std.ArrayList(Given) = .empty;
        for (s.assigned.keys()) |name| {
            if (s.inside.contains(name) or !s.decls.contains(name)) continue;
            if (!s.read_after.contains(name) and !s.carried(name)) continue;
            try gives.append(s.arena, .{ .name = name, .type = s.decls.get(name).?.type, .why = "assigned in the lines" });
        }
        for (s.inside.keys()) |name| {
            if (!s.read_after.contains(name) or !s.declaredLocal(name)) continue;
            try gives.append(s.arena, .{ .name = name, .type = s.decls.get(name).?.type, .why = "declared in the lines" });
        }
        return .{ .needs = needs.items, .gives = gives.items, .params = counted };
    }
};

/// Whether the variable `decl` declares holds its fields and elements
/// itself, so that setting one changes it: a `var` whose type is no pointer
/// or slice, and that is not set to an address.
fn holdsItself(tree: *const Ast, decl: Ast.full.VarDecl) bool {
    if (tree.tokenTag(decl.ast.mut_token) != .keyword_var) return false;
    if (decl.ast.type_node.unwrap()) |node| {
        const type_expr = if (tree.nodeTag(node) == .optional_type) tree.nodeData(node).node else node;
        if (tree.fullPtrType(type_expr) != null) return false;
    }
    const init = decl.ast.init_node.unwrap() orelse return true;
    return tree.nodeTag(init) != .address_of;
}

/// Sorts names by where each is.
const InOrder = struct {
    at: []const Ast.TokenIndex,

    pub fn lessThan(o: InOrder, a: usize, b: usize) bool {
        return o.at[a] < o.at[b];
    }
};

/// The name whose field or element the target of an assignment is, or that
/// is the target: `s` of `s.a[1].b`. Null when it is set through a pointer
/// (`p.*`) or a call.
fn root(tree: *const Ast, target: Node.Index) ?Ast.TokenIndex {
    var node = target;
    while (true) node = switch (tree.nodeTag(node)) {
        .identifier => return tree.nodeMainToken(node),
        .field_access, .unwrap_optional, .grouped_expression => tree.nodeData(node).node_and_token[0],
        .array_access => tree.nodeData(node).node_and_node[0],
        else => return null,
    };
}

/// The source of `node`, first token to last.
fn text(tree: *const Ast, node: Node.Index) []const u8 {
    const last = tree.lastToken(node);
    return tree.source[tree.tokenStart(tree.firstToken(node)) .. tree.tokenStart(last) + tree.tokenSlice(last).len];
}

fn expectFlow(source: [:0]const u8, first_line: u32, last_line: u32, expected: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree = try Ast.parse(arena, source, .{});
    try std.testing.expectEqual(0, tree.errors.len);
    const function = (try functions.list(arena, &tree))[0];
    var first: Ast.TokenIndex = 0;
    while (tree.tokenLocation(0, first).line + 1 < first_line) first += 1;
    var last = first;
    while (last + 1 < tree.tokens.len and tree.tokenLocation(0, last + 1).line + 1 <= last_line) last += 1;
    const flow = try of(arena, &tree, function, first, last);
    var got: std.ArrayList(u8) = .empty;
    for (flow.needs) |n| try got.print(arena, "needs {s}{s}{s}\n", .{ n.name, if (n.type.len > 0) ": " else "", n.type });
    for (flow.gives) |g| try got.print(arena, "gives {s} ({s})\n", .{ g.name, g.why });
    try std.testing.expectEqualStrings(expected, got.items);
}

test "a prong lifted out: what it reads it takes, what it assigns and is read after it gives back" {
    try expectFlow(
        \\fn pick(rows: []const Row, selectors: []const Selector, picked: []bool) void {
        \\    for (selectors) |selector| {
        \\        var any = false;
        \\        switch (selector) {
        \\            .at => |at| {
        \\                var around: ?usize = null;
        \\                for (rows, 0..) |row, i| {
        \\                    if (row.line == at.line) around = i;
        \\                }
        \\                if (around) |i| {
        \\                    picked[i] = true;
        \\                    any = true;
        \\                }
        \\            },
        \\            .name => {},
        \\        }
        \\        if (!any) fail();
        \\    }
        \\}
    , 6, 13,
        // around, row and i are the lines' own; at is the prong's capture,
        // outside them; any is only written, then read after.
        \\needs rows: []const Row
        \\needs at
        \\needs picked: []bool
        \\gives any (assigned in the lines)
        \\
    );
}

test "a bitwise or is no capture, whatever is before it" {
    const needs =
        \\needs xs: []const u8
        \\needs limit: usize
        \\needs total: usize
        \\gives total (assigned in the lines)
        \\
    ;
    const head =
        \\fn mix(hi: u8, lo: u8, xs: []const u8, limit: usize) usize {
        \\    var total: usize = 0;
        \\
    ;
    const tail =
        \\
        \\    total += word;
        \\    for (xs) |x| {
        \\        if (x > limit) continue;
        \\        total += x;
        \\    }
        \\    return total;
        \\}
    ;
    try expectFlow(head ++ "    const word = lo | (@as(u16, hi) << 8);" ++ tail, 5, 8, needs);
    try expectFlow(head ++ "    const word = (@as(u16, hi) << 8) | lo;" ++ tail, 5, 8, needs);
}

test "every capture is a declaration: an if's and a while's, their else's, a for's, a prong's and a catch's" {
    const source =
        \\fn f(e: E!u8, it: *It, xs: []u8, u: U) void {
        \\    if (e) |b| while (it.next()) |d| for (xs, 0..) |*h, i| switch (u) {
        \\        .p => |j| {
        \\            use(j);
        \\        },
        \\        inline else => |k, tag| {
        \\            use(b, d, h, i, k, tag);
        \\        },
        \\    };
        \\    if (e) |_| {} else |c| while (it.next()) |_| {} else |g| e catch |m| {
        \\        use(c, g, m);
        \\    };
        \\}
    ;
    try expectFlow(source, 4, 4, "needs j\n");
    try expectFlow(source, 7, 7, "needs b\nneeds d\nneeds h\nneeds i\nneeds k\nneeds tag\n");
    try expectFlow(source, 11, 11, "needs c\nneeds g\nneeds m\n");
}

test "a capture in the lines is not given back, though a sibling's of its name is read after" {
    try expectFlow(
        \\fn f(xs: []const u8, ys: []const u8) usize {
        \\    var n: usize = 0;
        \\    for (xs) |x| n += x;
        \\    for (ys) |x| n -= x;
        \\    return n;
        \\}
    , 3, 3,
        \\needs xs: []const u8
        \\needs n: usize
        \\gives n (assigned in the lines)
        \\
    );
}

test "a name declared in the lines and read after them is given back; fields and labels are no names" {
    try expectFlow(
        \\fn f(xs: []const u8) usize {
        \\    var total: usize = 0;
        \\    const n = blk: {
        \\        for (xs) |x| total += x;
        \\        break :blk xs.len;
        \\    };
        \\    const s: S = .{ .total = total };
        \\    return n + s.total;
        \\}
    , 3, 6,
        // total is read (+= reads it) and assigned, and read after; n,
        // declared on line 3, is read after; .total and blk are not names.
        \\needs xs: []const u8
        \\needs total: usize
        \\gives total (assigned in the lines)
        \\gives n (declared in the lines)
        \\
    );
}

test "a destructure assigns each name in it, and declares each const and var" {
    try expectFlow(
        \\fn f(x: u8) u8 {
        \\    var a: u8 = 0;
        \\    var b: u8 = 0;
        \\    a, b = pair(x);
        \\    a, const c = pair(b);
        \\    return a + b + c;
        \\}
    , 4, 5,
        // b is assigned and then read there, so it is taken as well: the
        // lines are not followed closely enough to know it is set first.
        \\needs x: u8
        \\needs b: u8
        \\gives a (assigned in the lines)
        \\gives b (assigned in the lines)
        \\gives c (declared in the lines)
        \\
    );
}

test "a field or an element set changes a var that holds it, and nothing through a pointer or a slice" {
    try expectFlow(
        \\fn f(k: u8, out: []u8, p: *S) u8 {
        \\    var s: S = .{};
        \\    var arr = [_]u8{ 0, 0 };
        \\    var view: []u8 = out;
        \\    var at = &s;
        \\    s.in.n = k;
        \\    arr[1] = k;
        \\    view[0] = k;
        \\    at.n = k;
        \\    out[0] = k;
        \\    p.n = k;
        \\    p.* = .{};
        \\    return s.in.n + arr[1] + view[0] + at.n + out[0] + p.n;
        \\}
    , 6, 12,
        \\needs s: S
        \\needs k: u8
        \\needs arr
        \\needs view: []u8
        \\needs at
        \\needs out: []u8
        \\needs p: *S
        \\gives s (assigned in the lines)
        \\gives arr (assigned in the lines)
        \\
    );
}

test "what a loop around the lines reads on its next round is given back; what starts afresh is not" {
    const source =
        \\fn f(xs: []const u8) void {
        \\    var prev: u8 = 0;
        \\    var seen: usize = 0;
        \\    var spare: u8 = 0;
        \\    for (xs) |x| {
        \\        var first = true;
        \\        if (first and x == prev) note(x);
        \\        spare = x;
        \\        note(spare);
        \\        prev = x;
        \\        seen += 1;
        \\        first = false;
        \\    }
        \\}
    ;
    // prev is read earlier in the loop, and seen where it is assigned.
    // spare is set before it is read, and first is each round's own.
    try expectFlow(source, 8, 12,
        \\needs x
        \\needs spare: u8
        \\needs seen: usize
        \\gives prev (assigned in the lines)
        \\gives seen (assigned in the lines)
        \\
    );
    // A while's condition is read each round; a for's inputs are read once.
    try expectFlow(
        \\fn g(xs: []const u8) void {
        \\    var i: usize = 0;
        \\    var n: usize = xs.len;
        \\    while (i < 9) {
        \\        for (0..n) |_| {
        \\            n = 2;
        \\            i = 3;
        \\        }
        \\    }
        \\}
    , 6, 7,
        \\gives n (assigned in the lines)
        \\gives i (assigned in the lines)
        \\
    );
    try expectFlow(
        \\fn h(xs: []const u8) void {
        \\    var n: usize = xs.len;
        \\    for (0..n) |_| {
        \\        n = 2;
        \\    }
        \\}
    , 4, 4, "");
}

test "a name in a type is taken, and one a sentinel follows; a label is not" {
    try expectFlow(
        \\fn f(comptime T: type, comptime n: usize, x: u8, out: *u8) void {
        \\    out.* = 0;
        \\    out: {
        \\        const y: T = x + 1;
        \\        const z: [n:0]u8 = undefined;
        \\        use(y, z[0..n :0]);
        \\        break :out;
        \\    }
        \\}
    , 4, 7,
        \\needs T: type
        \\needs x: u8
        \\needs n: usize
        \\
    );
}
