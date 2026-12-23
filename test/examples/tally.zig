const std = @import("std");

const Item = struct { qty: u32, tags: []const []const u8 };

/// How many of `items` are tagged `wanted`, or with `strict` off, with a
/// tag that starts or ends so. `out` gets how many of each such tag.
pub fn tally(items: []const Item, wanted: []const u8, strict: bool, out: *std.StringHashMap(u32)) !u32 {
    var total: u32 = 0;
    for (items) |item| {
        if (item.qty == 0) continue;
        if (strict) {
            for (item.tags) |tag| {
                if (std.mem.eql(u8, tag, wanted)) {
                    const entry = try out.getOrPut(tag);
                    if (entry.found_existing) {
                        entry.value_ptr.* += item.qty;
                    } else {
                        entry.value_ptr.* = item.qty;
                    }
                    total += item.qty;
                }
            }
        } else {
            for (item.tags) |tag| {
                if (std.mem.startsWith(u8, tag, wanted) or std.mem.endsWith(u8, tag, wanted)) {
                    const entry = try out.getOrPut(tag);
                    if (entry.found_existing) {
                        entry.value_ptr.* += item.qty;
                    } else {
                        entry.value_ptr.* = item.qty;
                    }
                    total += item.qty;
                }
            }
        }
    }
    return total;
}
