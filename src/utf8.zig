//! Text gnarl did not write: a source file's, an argument's, a name git
//! gives. Any of it may hold bytes that are not UTF-8 (Zig takes them in a
//! string literal, so in a test's name too), and a json or xml document may
//! not. So it is mended where it enters, and all gnarl holds after is valid.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// How many bytes the UTF-8 sequence at `bytes[i]` takes; null when there
/// is no whole, valid one there.
pub fn sequenceAt(bytes: []const u8, i: usize) ?usize {
    const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch return null;
    if (i + n > bytes.len or !std.unicode.utf8ValidateSlice(bytes[i..][0..n])) return null;
    return n;
}

/// Makes `bytes` valid UTF-8 in place: each byte that is part of no valid
/// sequence becomes `?`. One byte for one, so every offset, and so every
/// line and column, stays what it was.
pub fn mend(bytes: []u8) void {
    if (std.unicode.utf8ValidateSlice(bytes)) return;
    var i: usize = 0;
    while (i < bytes.len) {
        if (sequenceAt(bytes, i)) |n| {
            i += n;
        } else {
            bytes[i] = '?';
            i += 1;
        }
    }
}

/// `bytes` as `mend` leaves them: `bytes` itself when they are valid, else
/// a copy in `arena`.
pub fn mended(arena: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    const copy = try arena.dupe(u8, bytes);
    mend(copy);
    return copy;
}

test "mended: each byte of no valid sequence is a ?, and nothing else moves" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "", "" },
        .{ "plain é \u{1F600}", "plain é \u{1F600}" },
        // No sequence starts with 0xFF, or with a byte that continues one.
        .{ "a\xff\xfeb", "a??b" },
        .{ "\x80", "?" },
        // Cut short: the quote after it is no part of it, and stays.
        .{ "\"\xe6\"", "\"?\"" },
        .{ "\xe6\x97", "??" },
        // Longer than it need be, and half of a surrogate pair.
        .{ "\xc0\xaf", "??" },
        .{ "\xed\xa0\x80", "???" },
    }) |case| {
        const got = try mended(arena, case[0]);
        try std.testing.expectEqualStrings(case[1], got);
        try std.testing.expect(std.unicode.utf8ValidateSlice(got));
    }
}
