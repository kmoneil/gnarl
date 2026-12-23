//! The pieces the xml, csv and tsv writers share.
//!
//! What they are given is UTF-8, mended where it entered (utf8.zig).
//!
//! xml: every value is an attribute, escaped; the documents have no text
//! content. csv: RFC 4180 quoting, a field quoted only when it holds a
//! comma, a quote or a line break, a quote inside doubled. tsv: no field
//! holds a tab or a line break; a tab, newline, carriage return or
//! backslash in one is written `\t`, `\n`, `\r` or `\\`. Both end each row
//! with a newline and begin with a header row.

const std = @import("std");
const Writer = std.Io.Writer;

const utf8 = @import("utf8.zig");

/// ` name="value"`, the value escaped for an attribute. What XML 1.0 does
/// not allow in a document at all is written as U+FFFD: a control
/// character, U+FFFE, U+FFFF, and a byte that is not UTF-8, which `value`
/// is not to hold.
pub fn attr(w: *Writer, name: []const u8, value: []const u8) Writer.Error!void {
    try w.print(" {s}=\"", .{name});
    var i: usize = 0;
    while (i < value.len) {
        const n = utf8.sequenceAt(value, i) orelse 0;
        if (n > 1) try attrWide(w, value[i..][0..n]) else try attrByte(w, if (n == 0) 0 else value[i]);
        i += @max(n, 1);
    }
    try w.writeByte('"');
}

/// A character of two bytes or more, in an attribute.
fn attrWide(w: *Writer, c: []const u8) Writer.Error!void {
    const barred = std.mem.eql(u8, c, "\u{FFFE}") or std.mem.eql(u8, c, "\u{FFFF}");
    try w.writeAll(if (barred) "\u{FFFD}" else c);
}

/// A character of one byte, in an attribute.
fn attrByte(w: *Writer, c: u8) Writer.Error!void {
    switch (c) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '"' => try w.writeAll("&quot;"),
        '\'' => try w.writeAll("&apos;"),
        '\t' => try w.writeAll("&#9;"),
        '\n' => try w.writeAll("&#10;"),
        '\r' => try w.writeAll("&#13;"),
        0...8, 11, 12, 14...31 => try w.writeAll("\u{FFFD}"),
        else => try w.writeByte(c),
    }
}

/// What a count of `n` puts after the noun it counts.
pub fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

pub fn attrInt(w: *Writer, name: []const u8, value: anytype) Writer.Error!void {
    try w.print(" {s}=\"{d}\"", .{ name, value });
}

pub fn attrBool(w: *Writer, name: []const u8, value: bool) Writer.Error!void {
    try w.print(" {s}=\"{s}\"", .{ name, if (value) "true" else "false" });
}

pub const Delimited = enum { csv, tsv };

/// One field of a row: a separator first unless it is the row's first.
pub fn field(w: *Writer, kind: Delimited, first: bool, value: []const u8) Writer.Error!void {
    try fieldPrint(w, kind, first, "{s}", .{value});
}

pub fn fieldInt(w: *Writer, kind: Delimited, first: bool, value: u64) Writer.Error!void {
    try fieldPrint(w, kind, first, "{d}", .{value});
}

/// One field whose value is what `fmt` prints of `args`, however long:
/// each piece is escaped as it is printed, and none is held.
pub fn fieldPrint(w: *Writer, kind: Delimited, first: bool, comptime fmt: []const u8, args: anytype) Writer.Error!void {
    if (!first) try w.writeByte(if (kind == .csv) ',' else '\t');
    const quoted = kind == .csv and try needsQuotes(fmt, args);
    if (quoted) try w.writeByte('"');
    var pieces: Pieces = .{ .out = w, .as = if (kind == .csv) .csv else .tsv };
    try pieces.writer.print(fmt, args);
    if (quoted) try w.writeByte('"');
}

/// Whether a csv field printed so holds what only a quoted one may.
fn needsQuotes(comptime fmt: []const u8, args: anytype) Writer.Error!bool {
    var pieces: Pieces = .{ .out = null, .as = .csv };
    try pieces.writer.print(fmt, args);
    return pieces.special;
}

/// A writer that passes what it is given on to `out`, escaped as the
/// inside of a quoted csv field, of a tsv field or of a Markdown table's
/// cell. With no `out`, it only looks.
const Pieces = struct {
    out: ?*Writer,
    as: enum { csv, tsv, cell },
    /// Whether anything written needs a csv field to be quoted.
    special: bool = false,
    /// No buffer, so every byte written is passed on at once.
    writer: Writer = .{ .buffer = &.{}, .vtable = &.{ .drain = drain } },

    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const p: *Pieces = @alignCast(@fieldParentPtr("writer", w));
        const last = data[data.len - 1];
        var n = last.len * splat;
        for (data[0 .. data.len - 1]) |bytes| {
            try p.pass(bytes);
            n += bytes.len;
        }
        for (0..splat) |_| try p.pass(last);
        return n;
    }

    fn pass(p: *Pieces, bytes: []const u8) Writer.Error!void {
        const out = p.out orelse {
            p.special = p.special or std.mem.findAny(u8, bytes, ",\"\r\n") != null;
            return;
        };
        for (bytes) |c| switch (p.as) {
            .csv => if (c == '"') try out.writeAll("\"\"") else try out.writeByte(c),
            .tsv => try tsvByte(out, c),
            .cell => if (c == '|') try out.writeAll("\\|") else try out.writeByte(c),
        };
    }
};

fn tsvByte(w: *Writer, c: u8) Writer.Error!void {
    switch (c) {
        '\t' => try w.writeAll("\\t"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\\' => try w.writeAll("\\\\"),
        else => try w.writeByte(c),
    }
}

/// A piece of source on one line: each line break in it, and the space
/// around it, as one space.
pub const Folded = struct {
    text: []const u8,

    pub fn format(f: Folded, w: *Writer) Writer.Error!void {
        var lines = std.mem.tokenizeAny(u8, f.text, "\r\n");
        var first = true;
        while (lines.next()) |line| {
            // As written up to its first line break, trimmed after it.
            const part = if (first) line else std.mem.trimStart(u8, line, " \t");
            const last = lines.peek() == null;
            if (!first and part.len > 0) try w.writeByte(' ');
            try w.writeAll(if (last) part else std.mem.trimEnd(u8, part, " \t"));
            first = false;
        }
    }
};

/// `text`, and then `line` and `more`, as one Markdown code span, on one
/// line: fenced with one more backtick than the longest run in it.
pub const Code = struct {
    text: []const u8,
    line: ?u32 = null,
    more: []const u8 = "",
    /// Whether it is in a table, where each `|` is escaped so that it ends
    /// no cell. Elsewhere the escape would show.
    in: enum { cell, prose } = .cell,

    pub fn format(c: Code, w: *Writer) Writer.Error!void {
        var longest: usize = 0;
        var run: usize = 0;
        for (c.text) |byte| {
            run = if (byte == '`') run + 1 else 0;
            longest = @max(longest, run);
        }
        const pad = c.text.len > 0 and (c.text[0] == '`' or c.text[c.text.len - 1] == '`');
        try w.splatByteAll('`', longest + 1);
        if (pad) try w.writeByte(' ');
        const folded: Folded = .{ .text = c.text };
        switch (c.in) {
            .cell => {
                var pieces: Pieces = .{ .out = w, .as = .cell };
                try pieces.writer.print("{f}", .{folded});
            },
            .prose => try folded.format(w),
        }
        if (c.line) |line| try w.print(":{d}", .{line});
        try w.writeAll(c.more);
        if (pad) try w.writeByte(' ');
        try w.splatByteAll('`', longest + 1);
    }
};

/// `items`, separated by spaces: a list in one field.
pub const Spaced = struct {
    items: []const []const u8,

    pub fn format(s: Spaced, w: *Writer) Writer.Error!void {
        for (s.items, 0..) |item, i| {
            if (i > 0) try w.writeByte(' ');
            try w.writeAll(item);
        }
    }
};

/// The header row: `names`, then the newline.
pub fn header(w: *Writer, kind: Delimited, names: []const []const u8) Writer.Error!void {
    for (names, 0..) |name, i| try field(w, kind, i == 0, name);
    try w.writeByte('\n');
}

// For the tests: read the documents back.

/// Fails when a row of a Markdown table in `document` has not the cells
/// its header has. Every line of a table begins with `|`, and nothing else
/// does.
pub fn expectWholeTables(document: []const u8) !void {
    var header_cells: ?usize = null;
    var lines = std.mem.splitScalar(u8, document, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "|")) {
            header_cells = null;
            continue;
        }
        var cells: usize = 0;
        for (line, 0..) |c, i| cells += @intFromBool(c == '|' and (i == 0 or line[i - 1] != '\\'));
        errdefer std.debug.print("in this row: {s}\n", .{line});
        try std.testing.expectEqual(header_cells orelse cells, cells);
        try std.testing.expect(line[line.len - 1] == '|');
        header_cells = cells;
    }
}

/// Splits csv or tsv text into rows of fields, undoing the quoting or
/// escaping. Allocated with `arena`.
pub fn readDelimited(arena: std.mem.Allocator, kind: Delimited, text: []const u8) ![]const []const []const u8 {
    var r: DelimitedReader = .{ .arena = arena, .kind = kind, .text = text };
    while (r.i < text.len) : (r.i += 1) {
        if (kind == .csv and r.quoted) try r.inQuotes() else try r.outside();
    }
    if (r.quoted or r.current.items.len > 0 or r.fields.items.len > 0) return error.Unterminated;
    return r.rows.items;
}

/// Where `readDelimited` is in its text, and what it has read.
const DelimitedReader = struct {
    arena: std.mem.Allocator,
    kind: Delimited,
    text: []const u8,
    i: usize = 0,
    /// Inside a csv quote.
    quoted: bool = false,
    rows: std.ArrayList([]const []const u8) = .empty,
    fields: std.ArrayList([]const u8) = .empty,
    current: std.ArrayList(u8) = .empty,

    /// A byte inside a csv quote: a doubled quote is one, a lone one
    /// ends it.
    fn inQuotes(r: *DelimitedReader) !void {
        const c = r.text[r.i];
        if (c != '"') return r.current.append(r.arena, c);
        if (r.i + 1 < r.text.len and r.text[r.i + 1] == '"') {
            try r.current.append(r.arena, '"');
            r.i += 1;
        } else r.quoted = false;
    }

    /// A byte outside quotes: one opening a csv quote, a tsv escape, the
    /// separator, a line's end, or a byte of the field.
    fn outside(r: *DelimitedReader) !void {
        const c = r.text[r.i];
        if (r.kind == .csv and c == '"' and r.current.items.len == 0) {
            r.quoted = true;
        } else if (r.kind == .tsv and c == '\\' and r.i + 1 < r.text.len) {
            r.i += 1;
            try r.current.append(r.arena, try unescapeTsv(r.text[r.i]));
        } else if (c == (if (r.kind == .csv) @as(u8, ',') else '\t')) {
            try r.fields.append(r.arena, try r.current.toOwnedSlice(r.arena));
        } else if (c == '\n') {
            try r.fields.append(r.arena, try r.current.toOwnedSlice(r.arena));
            try r.rows.append(r.arena, try r.fields.toOwnedSlice(r.arena));
        } else try r.current.append(r.arena, c);
    }
};

/// What `\c` stands for in tsv.
fn unescapeTsv(c: u8) error{BadEscape}!u8 {
    return switch (c) {
        't' => '\t',
        'n' => '\n',
        'r' => '\r',
        '\\' => '\\',
        else => error.BadEscape,
    };
}

/// An element as the xml documents write them: a name, attributes, and
/// elements inside.
pub const Element = struct {
    name: []const u8,
    attrs: []const [2][]const u8,
    children: []const Element,

    pub fn get(e: Element, name: []const u8) ?[]const u8 {
        for (e.attrs) |a| if (std.mem.eql(u8, a[0], name)) return a[1];
        return null;
    }

    pub fn child(e: Element, name: []const u8) ?Element {
        for (e.children) |c| if (std.mem.eql(u8, c.name, name)) return c;
        return null;
    }
};

/// Reads a document of elements and attributes alone, checking that each
/// element is closed in order and that nothing but whitespace is between
/// them. Allocated with `arena`.
pub fn readXml(arena: std.mem.Allocator, text: []const u8) !Element {
    if (!std.unicode.utf8ValidateSlice(text)) return error.BadXml;
    var r: XmlReader = .{ .arena = arena, .text = text };
    if (std.mem.startsWith(u8, text, "<?xml")) r.pos = (std.mem.find(u8, text, "?>") orelse return error.BadXml) + 2;
    const root = try r.element();
    r.skipSpace();
    if (r.pos != text.len) return error.BadXml;
    return root;
}

const XmlReader = struct {
    arena: std.mem.Allocator,
    text: []const u8,
    pos: usize = 0,

    fn skipSpace(r: *XmlReader) void {
        while (r.pos < r.text.len and std.ascii.isWhitespace(r.text[r.pos])) r.pos += 1;
    }

    fn name(r: *XmlReader) ![]const u8 {
        const start = r.pos;
        while (r.pos < r.text.len and (std.ascii.isAlphanumeric(r.text[r.pos]) or r.text[r.pos] == '_' or r.text[r.pos] == '-')) r.pos += 1;
        if (r.pos == start) return error.BadXml;
        return r.text[start..r.pos];
    }

    fn element(r: *XmlReader) anyerror!Element {
        r.skipSpace();
        if (!r.take("<")) return error.BadXml;
        const tag = try r.name();
        var attrs: std.ArrayList([2][]const u8) = .empty;
        while (try r.attribute()) |pair| try attrs.append(r.arena, pair);
        if (r.take("/>")) return .{ .name = tag, .attrs = attrs.items, .children = &.{} };
        if (!r.take(">")) return error.BadXml;
        return .{ .name = tag, .attrs = attrs.items, .children = try r.childrenOf(tag) };
    }

    /// Moves past `s` if it comes next, and says whether it did.
    fn take(r: *XmlReader, s: []const u8) bool {
        if (!std.mem.startsWith(u8, r.text[r.pos..], s)) return false;
        r.pos += s.len;
        return true;
    }

    /// The next attribute of a tag, `key="value"`; null where the tag ends.
    fn attribute(r: *XmlReader) !?[2][]const u8 {
        r.skipSpace();
        if (r.pos >= r.text.len or r.text[r.pos] == '/' or r.text[r.pos] == '>') return null;
        const key = try r.name();
        if (!r.take("=\"")) return error.BadXml;
        const end = std.mem.findScalarPos(u8, r.text, r.pos, '"') orelse return error.BadXml;
        defer r.pos = end + 1;
        return .{ key, try unescape(r.arena, r.text[r.pos..end]) };
    }

    /// The elements inside `tag`, up to and past its closing tag.
    fn childrenOf(r: *XmlReader, tag: []const u8) anyerror![]const Element {
        var children: std.ArrayList(Element) = .empty;
        while (true) {
            r.skipSpace();
            if (r.take("</")) {
                if (!std.mem.eql(u8, try r.name(), tag)) return error.Unbalanced;
                if (!r.take(">")) return error.BadXml;
                return children.items;
            }
            try children.append(r.arena, try r.element());
        }
    }
};

fn unescape(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '<') return error.BadXml;
        if (text[i] != '&') {
            try out.append(arena, text[i]);
            continue;
        }
        const end = std.mem.findScalarPos(u8, text, i, ';') orelse return error.BadXml;
        const entity = text[i + 1 .. end];
        const entities = [_][2][]const u8{ .{ "amp", "&" }, .{ "lt", "<" }, .{ "gt", ">" }, .{ "quot", "\"" }, .{ "apos", "'" }, .{ "#9", "\t" }, .{ "#10", "\n" }, .{ "#13", "\r" } };
        for (entities) |e| {
            if (std.mem.eql(u8, entity, e[0])) {
                try out.appendSlice(arena, e[1]);
                break;
            }
        } else return error.BadXml;
        i = end;
    }
    return out.items;
}

test "attr: everything that would break an attribute is escaped, and reads back" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: Writer.Allocating = .init(arena);
    const value = "test \"a<b>&'c'\"\twith é";
    try out.writer.writeAll("<x");
    try attr(&out.writer, "name", value);
    try out.writer.writeAll("/>");
    try std.testing.expectEqualStrings("<x name=\"test &quot;a&lt;b&gt;&amp;&apos;c&apos;&quot;&#9;with é\"/>", out.written());
    try std.testing.expectEqualStrings(value, (try readXml(arena, out.written())).get("name").?);
}

test "attr: what an XML document may not hold is U+FFFD, and the quote after it closes the value" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "a\x01b", "a\u{FFFD}b" },
        .{ "\u{FFFE}\u{FFFF}", "\u{FFFD}\u{FFFD}" },
        // Not UTF-8, which nothing gnarl holds is; not to be written on
        // without end all the same, nor to take the quote with it.
        .{ "\xff", "\u{FFFD}" },
        .{ "\xe6", "\u{FFFD}" },
        .{ "\xe6\x97", "\u{FFFD}\u{FFFD}" },
    }) |case| {
        var out: Writer.Allocating = .init(arena);
        try out.writer.writeAll("<x");
        try attr(&out.writer, "name", case[0]);
        try out.writer.writeAll("/>");
        try std.testing.expectEqualStrings(case[1], (try readXml(arena, out.written())).get("name").?);
    }
}

test "field: csv quotes only when it must, tsv escapes; both read back" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const values = [_][]const u8{ "plain", "a,b", "say \"hi\"", "two\nlines", "tab\there", "back\\slash" };
    for ([_]Delimited{ .csv, .tsv }) |kind| {
        var out: Writer.Allocating = .init(arena);
        try header(&out.writer, kind, &values);
        const rows = try readDelimited(arena, kind, out.written());
        try std.testing.expectEqual(1, rows.len);
        for (values, rows[0]) |want, got| try std.testing.expectEqualStrings(want, got);
        if (kind == .tsv) try std.testing.expectEqual(1, std.mem.countScalar(u8, out.written(), '\n'));
    }
    var out: Writer.Allocating = .init(arena);
    try header(&out.writer, .csv, &values);
    try std.testing.expectEqualStrings("plain,\"a,b\",\"say \"\"hi\"\"\",\"two\nlines\",tab\there,back\\slash\n", out.written());
}

test "fieldPrint: a field in pieces reads back as if it were one, whatever its length" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var items: std.ArrayList([]const u8) = .empty;
    // The one byte that calls for quotes comes last, after 6 KB.
    for (0..600) |i| try items.append(arena, try arena.print("src/f{d}.zig", .{i}));
    try items.append(arena, "a\t\"b\",c.zig");
    const list: Spaced = .{ .items = items.items };
    for ([_]Delimited{ .csv, .tsv }) |kind| {
        var out: Writer.Allocating = .init(arena);
        try fieldPrint(&out.writer, kind, true, "{f}", .{list});
        try fieldPrint(&out.writer, kind, false, "{s}:{d: >4}", .{ "x", 12 });
        try fieldInt(&out.writer, kind, false, std.math.maxInt(u64));
        try out.writer.writeByte('\n');
        const rows = try readDelimited(arena, kind, out.written());
        try std.testing.expectEqual(3, rows[0].len);
        try std.testing.expectEqualStrings(try std.mem.join(arena, " ", items.items), rows[0][0]);
        try std.testing.expectEqualStrings("x:  12", rows[0][1]);
        try std.testing.expectEqualStrings("18446744073709551615", rows[0][2]);
    }
}

test "Code: fenced past its backticks, on one line, its bars escaped in a table alone" {
    for ([_]struct { Code, []const u8 }{
        .{ .{ .text = "f" }, "`f`" },
        .{ .{ .text = "src/a.zig", .line = 12 }, "`src/a.zig:12`" },
        .{ .{ .text = "for (xs) |x| {", .more = "..." }, "`for (xs) \\|x\\| {...`" },
        .{ .{ .text = "for (xs) |x| {", .in = .prose }, "`for (xs) |x| {`" },
        .{ .{ .text = "a`b" }, "``a`b``" },
        .{ .{ .text = "`a``" }, "``` `a`` ```" },
        .{ .{ .text = "struct {\r\n    a: u8,\n\n    b: u8,  \n}" }, "`struct { a: u8, b: u8, }`" },
    }) |case| try std.testing.expectFmt(case[1], "{f}", .{case[0]});
}

test "readXml: an element left open, or closed out of order, is an error" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectError(error.Unbalanced, readXml(arena, "<a><b></a></b>"));
    try std.testing.expectError(error.BadXml, readXml(arena, "<a x=\"1\">text</a>"));
    const doc = try readXml(arena, "<?xml version=\"1.0\"?>\n<a x=\"1\">\n  <b y=\"&amp;\"/>\n</a>\n");
    try std.testing.expectEqualStrings("&", doc.child("b").?.get("y").?);
}
