const std = @import("std");

const Item = struct { qty: u32, tags: []const []const u8 };

/// How many of `items` are tagged `wanted`, or with `strict` off, with a
/// tag that starts or ends so. `out` gets how many of each such tag.
pub fn tally(items: []const Item, wanted: []const u8, strict: bool, out: *std.StringHashMap(u32)) !u32 {
    var total: u32 = 0;
    for (items) |item| {
        if (item.qty == 0) continue;
        for (item.tags) |tag| {
            if (!matches(tag, wanted, strict)) continue;
            try add(out, tag, item.qty);
            total += item.qty;
        }
    }
    return total;
}

fn matches(tag: []const u8, wanted: []const u8, strict: bool) bool {
    if (strict) return std.mem.eql(u8, tag, wanted);
    return std.mem.startsWith(u8, tag, wanted) or std.mem.endsWith(u8, tag, wanted);
}

fn add(out: *std.StringHashMap(u32), tag: []const u8, qty: u32) !void {
    const entry = try out.getOrPut(tag);
    entry.value_ptr.* = if (entry.found_existing) entry.value_ptr.* + qty else qty;
}
