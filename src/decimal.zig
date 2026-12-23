//! Numbers as gnarl reads them: digits alone, where std.fmt.parseInt
//! takes a sign and underscores as Zig source does.

const std = @import("std");

pub fn parse(comptime T: type, text: []const u8) std.fmt.ParseIntError!T {
    if (std.mem.findNone(u8, text, "0123456789") != null) return error.InvalidCharacter;
    return std.fmt.parseInt(T, text, 10);
}

test parse {
    try std.testing.expectEqual(17, try parse(u32, "17"));
    try std.testing.expectEqual(7, try parse(u32, "007"));
    for ([_][]const u8{ "", "+17", "-1", "1_6", " 1", "0x1", "1.0" }) |text| try std.testing.expectError(error.InvalidCharacter, parse(u32, text));
    try std.testing.expectError(error.Overflow, parse(u8, "256"));
}
