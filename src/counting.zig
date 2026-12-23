//! Which gnarl releases count alike. A release that changes a number gnarl
//! gives a function, the class it holds one to, or how it holds one to its
//! limits is added to `changes`; one that changes only what is read or how
//! it is printed is not. complexity.zon's `.gnarl` names the release a
//! repo is judged by, and a gnarl that counts otherwise says so.

const std = @import("std");
const Version = std.SemanticVersion;

/// Each the first release to count as it does, oldest first.
pub const changes = [_]Version{
    // The first release.
    .{ .major = 0, .minor = 1, .patch = 0 },
    // The container a function returns is no part of its numbers.
    .{ .major = 0, .minor = 4, .patch = 0 },
    // A flat dispatch is held to no cyclomatic limit.
    .{ .major = 0, .minor = 5, .patch = 0 },
    // What only test code uses is held as tests.
    .{ .major = 0, .minor = 6, .patch = 0 },
    // A decision made at compile time is no path, an assertion costs
    // nothing, and a decided if or switch opens no level.
    .{ .major = 0, .minor = 10, .patch = 0 },
    // A decision made at compile time opens no nesting level.
    .{ .major = 0, .minor = 11, .patch = 0 },
    // An enum's integer is known at compile time by either of its names; a
    // capture of a switch continued to is not, nor an extern const. A first
    // parameter that is a slice of the container is no self, and one that is
    // the call that makes the container is. A labeled block that is what a
    // defer does is no value.
    .{ .major = 0, .minor = 13, .patch = 0 },
};

/// The golden fixtures (test/golden/*.zig) and their tables (*.txt) as
/// the last of `changes` left them, each hashed. Tables that move while
/// their fixtures do not mean gnarl counts otherwise, and a test in
/// golden.zig fails until the release that goes out in joins `changes`
/// and this names it; the test's message gives the hashes to set.
pub const golden: Golden = .{
    .release = .{ .major = 0, .minor = 13, .patch = 0 },
    .fixtures = "11c99da8d8bd2ed0",
    .tables = "94226050f637f36a",
};

pub const Golden = struct {
    /// The last of `changes` when the hashes were set.
    release: Version,
    /// The first 16 hex digits of a SHA-256 over every fixture's name and
    /// source, in name order.
    fixtures: []const u8,
    /// As `fixtures`, over every fixture's name and the table of what
    /// gnarl measures of it.
    tables: []const u8,
};

/// Which of `changes` `v` counts by: the last at or before it, or null for
/// a version before the first release.
pub fn since(v: Version) ?usize {
    var found: ?usize = null;
    for (changes, 0..) |change, i| {
        if (change.order(v) != .gt) found = i;
    }
    return found;
}

/// Whether `asked` counts as `this` does. A release newer than this one
/// may have changed how it counts, and this one cannot know, so it does
/// not count alike.
pub fn alike(asked: Version, this: Version) bool {
    if (asked.order(this) == .gt) return false;
    return since(asked) == since(this);
}

fn release(text: []const u8) Version {
    return Version.parse(text) catch unreachable;
}

test "changes are in order, each a release" {
    for (changes[1..], changes[0 .. changes.len - 1]) |later, earlier| {
        try std.testing.expectEqual(.gt, later.order(earlier));
    }
    for (changes) |change| {
        try std.testing.expectEqual(null, change.pre);
        try std.testing.expectEqual(null, change.build);
    }
}

test "releases between two changes count alike; across one, not" {
    // 0.2.0 and 0.3.0 changed what is read and printed, not the counting.
    try std.testing.expect(alike(release("0.1.0"), release("0.3.0")));
    try std.testing.expect(alike(release("0.6.0"), release("0.6.1")));
    try std.testing.expect(alike(release("0.4.0"), release("0.4.9")));
    try std.testing.expect(!alike(release("0.3.1"), release("0.4.0")));
    try std.testing.expect(!alike(release("0.5.0"), release("0.6.0")));
    try std.testing.expectEqual(null, since(release("0.0.9")));
    try std.testing.expectEqual(changes.len - 1, since(release("1.0.0")).?);
}

test "a newer release than this one never counts alike: this one cannot know" {
    try std.testing.expect(!alike(release("0.6.1"), release("0.6.0")));
    try std.testing.expect(!alike(release("0.7.0"), release("0.6.0")));
    try std.testing.expect(alike(release("0.6.0"), release("0.6.0")));
}
