// Small functions, each at the edge of one counting rule: what is known at
// compile time, which first parameter is the container's own, and what a
// labeled block is for.

const Mode = enum(u8) { off, on, auto };

/// The two spellings of an enum's integer read the same.
fn byOldName(comptime m: Mode, x: u8) void {
    if (@intFromEnum(m) == 0) act();
    if (@intFromEnum(m) == 1) act();
    if (@as(Mode, @enumFromInt(1)) == m) act();
    if (x > 3) act();
}

fn byNewName(comptime m: Mode, x: u8) void {
    if (@backingInt(m) == 0) act();
    if (@backingInt(m) == 1) act();
    if (@as(Mode, @fromBackingInt(@intCast(1))) == m) act();
    if (x > 3) act();
}

/// `continue :sw` gives the operand a new value, so what a prong captures
/// is not the known one the switch began with.
fn labeled(x: u8) void {
    sw: switch (@as(u8, 0)) {
        0 => continue :sw x,
        else => |v| if (v > 3) act(),
    }
}

fn unlabeled(comptime x: u8) void {
    switch (x) {
        0 => {},
        else => |v| if (v > 3) act(),
    }
}

extern const linked: bool;
extern var changing: bool;
const written = true;

fn readsLinked() void {
    if (linked) act();
}

fn readsChanging() void {
    if (changing) act();
}

fn readsWritten() void {
    if (written) act();
}

const Item = struct {
    n: u32,

    fn one(item: *const Item) u32 {
        return item.n;
    }

    fn maybe(item: ?*Item) u32 {
        return if (item) |i| i.n else 0;
    }

    fn total(items: []const Item) u32 {
        var sum: u32 = 0;
        for (items) |item| sum += item.n;
        return sum;
    }

    fn first(items: [*]const Item, len: usize) ?u32 {
        return if (len == 0) null else items[0].n;
    }

    fn until(items: [*:.{ .n = 0 }]const Item) usize {
        var i: usize = 0;
        while (items[i].n != 0) i += 1;
        return i;
    }
};

/// The container a function returns, named by the call that makes it.
fn Box(comptime T: type, comptime n: usize) type {
    return struct {
        items: [n]T,

        fn len(box: *const Box(T, n)) usize {
            return box.items.len;
        }

        fn ofBytes(box: *const Box(u8, n)) usize {
            return box.items.len;
        }

        fn total(boxes: []const Box(T, n)) usize {
            return boxes.len * n;
        }
    };
}

fn boxed(box: *const Box(u8, 4)) usize {
    return box.items.len;
}

/// A labeled block that is a statement, whatever keyword is before it.
fn blockAlone(c: bool) void {
    blk: {
        if (c) break :blk;
        act();
    }
}

fn blockDeferred(c: bool) void {
    defer blk: {
        if (c) break :blk;
        act();
    }
}

fn blockOnError(c: bool) !void {
    errdefer blk: {
        if (c) break :blk;
        act();
    }
    try tryIt();
}

fn blockAsValue(c: bool) u8 {
    const v = blk: {
        if (c) break :blk 1;
        break :blk 2;
    };
    return v;
}

fn act() void {}

fn tryIt() !void {}
