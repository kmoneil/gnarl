//! What gnarl has to say besides its report: errors, which make the exit
//! status 2, warnings, which do not but may change what the report means,
//! and notes. Each is written to stderr as it is added, and kept
//! for the formats that carry everything (json and xml), so a program
//! reading stdout never needs stderr.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const formats = @import("formats.zig");
const mended = @import("utf8.zig").mended;

pub const Level = enum { @"error", warning, note };

pub const Message = struct {
    level: Level,
    /// The file or argument it is about, or "" for neither.
    path: []const u8 = "",
    /// Where in the file, both from 1, when it is about a place in one.
    line: ?u32 = null,
    column: ?u32 = null,
    text: []const u8,
    /// Each a further line: the functions a name fits, say.
    more: []const []const u8 = &.{},
};

pub const Messages = struct {
    arena: Allocator,
    items: std.ArrayList(Message) = .empty,
    /// Whether each is written to stderr as it is added.
    echo: bool = true,

    /// Adds `message`, its text mended: it may quote a file's name, an
    /// argument or what git said.
    pub fn add(m: *Messages, message: Message) Allocator.Error!void {
        var valid = message;
        valid.path = try mended(m.arena, message.path);
        valid.text = try mended(m.arena, message.text);
        const more = try m.arena.alloc([]const u8, message.more.len);
        for (message.more, more) |line, *out| out.* = try mended(m.arena, line);
        valid.more = more;
        try m.items.append(m.arena, valid);
        if (m.echo) print(valid);
    }

    /// Adds an error about `path`.
    pub fn fail(m: *Messages, path: []const u8, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try m.add(.{ .level = .@"error", .path = path, .text = try m.arena.print(fmt, args) });
    }

    pub fn errors(m: Messages) usize {
        var n: usize = 0;
        for (m.items.items) |message| n += @intFromBool(message.level == .@"error");
        return n;
    }
};

/// What stopped the reading or the writing of a file, in words; the
/// error's own name for one seldom met.
pub fn reason(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "no such file or directory",
        error.AccessDenied, error.PermissionDenied => "permission denied",
        error.IsDir => "it is a directory, not a file",
        error.NotDir => "what is above it in its path is a file, not a directory",
        error.SymLinkLoop => "its symbolic links lead back to it",
        error.NameTooLong => "its name is too long",
        error.NoSpaceLeft => "the disk is full",
        error.ReadOnlyFileSystem => "the file system is read-only",
        error.NotOpenForWriting => "it is not open for writing",
        error.OutOfMemory => "out of memory",
        else => @errorName(err),
    };
}

/// `message` as stderr shows it: `gnarl: path:line:column: text`, as much
/// of the place as it has, then each further line indented.
fn print(message: Message) void {
    var buffer: [256]u8 = undefined;
    const locked = std.debug.lockStderr(&buffer);
    defer std.debug.unlockStderr();
    // With stderr gone there is nowhere to say so.
    format(&locked.file_writer.interface, message) catch {};
}

pub fn format(w: *std.Io.Writer, message: Message) std.Io.Writer.Error!void {
    try w.writeAll("gnarl: ");
    if (message.path.len > 0) {
        try w.writeAll(message.path);
        if (message.line) |line| try w.print(":{d}", .{line});
        if (message.column) |column| try w.print(":{d}", .{column});
        try w.writeAll(": ");
    }
    switch (message.level) {
        .@"error" => {},
        .warning => try w.writeAll("warning: "),
        .note => try w.writeAll("note: "),
    }
    try w.print("{s}\n", .{message.text});
    for (message.more) |more| try w.print("  {s}\n", .{more});
}

/// `,"errors":[...],"warnings":[...],"notes":[...]`, for a json document:
/// each message by its level, as an object with the same fields but
/// `level`.
pub fn writeJson(w: *Writer, items: []const Message) Writer.Error!void {
    inline for (.{ .{ "errors", Level.@"error" }, .{ "warnings", Level.warning }, .{ "notes", Level.note } }) |pair| {
        try w.print(",\"{s}\":[", .{pair[0]});
        var first = true;
        for (items) |m| if (m.level == pair[1]) {
            if (!first) try w.writeByte(',');
            first = false;
            try std.json.Stringify.value(.{ .path = m.path, .line = m.line, .column = m.column, .text = m.text, .more = m.more }, .{}, w);
        };
        try w.writeByte(']');
    }
}

/// `<errors>`, `<warnings>` and `<notes>`, for an xml document: each
/// message an element with its fields as attributes, and a
/// `<more text="..."/>` for each further line.
pub fn writeXml(w: *Writer, items: []const Message) Writer.Error!void {
    for ([_]Level{ .@"error", .warning, .note }) |level| try writeElements(w, items, level);
}

/// The messages of `level`, each an element named as the level is, in one
/// named as more than one of them.
fn writeElements(w: *Writer, items: []const Message, level: Level) Writer.Error!void {
    var any = false;
    for (items) |m| if (m.level == level) {
        if (!any) try w.print("  <{t}s>\n", .{level});
        any = true;
        try writeElement(w, @tagName(level), m);
    };
    try if (any) w.print("  </{t}s>\n", .{level}) else w.print("  <{t}s/>\n", .{level});
}

/// One message as an element named `tag`, its further lines inside.
fn writeElement(w: *Writer, tag: []const u8, m: Message) Writer.Error!void {
    try w.print("    <{s}", .{tag});
    try formats.attr(w, "path", m.path);
    if (m.line) |line| try formats.attrInt(w, "line", line);
    if (m.column) |column| try formats.attrInt(w, "column", column);
    try formats.attr(w, "text", m.text);
    if (m.more.len == 0) {
        try w.writeAll("/>\n");
    } else {
        try w.writeAll(">\n");
        for (m.more) |more| {
            try w.writeAll("      <more");
            try formats.attr(w, "text", more);
            try w.writeAll("/>\n");
        }
        try w.print("    </{s}>\n", .{tag});
    }
}

test "format: as much of the place as there is, then the further lines" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try format(&out.writer, .{ .level = .@"error", .path = "a.zig", .line = 3, .column = 7, .text = "expected ';'" });
    try format(&out.writer, .{ .level = .@"error", .path = "nope", .text = reason(error.FileNotFound) });
    try format(&out.writer, .{ .level = .warning, .path = "complexity.zon", .text = "counts otherwise" });
    try format(&out.writer, .{ .level = .note, .text = "plain", .more = &.{ "a.zig:1  f", "b.zig:2  S.f" } });
    try std.testing.expectEqualStrings(
        \\gnarl: a.zig:3:7: expected ';'
        \\gnarl: nope: no such file or directory
        \\gnarl: complexity.zon: warning: counts otherwise
        \\gnarl: note: plain
        \\  a.zig:1  f
        \\  b.zig:2  S.f
        \\
    , out.written());
}
