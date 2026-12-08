//! Document warnings collected from UTF-8 validation and qwire (math + SVG diagnostics).
//!
//! Pure Zig with no Windows dependencies so grouping, deduplication, and formatting can be
//! unit-tested directly.

const std = @import("std");
const qdiag = @import("qdiag");

pub const Source = enum { utf8, markdown, math, css, svg, file };

pub const Entry = struct {
    source: Source,
    kind: qdiag.Kind,
    /// Short origin name for banner display, e.g. "UTF-8", "math", or "diagram.svg".
    origin: []const u8,
    /// Optional resolved path of the originating file (e.g. full path to `diagram.svg`,
    /// `rubrikator.css`, `macros.tex`, or the current `.md` document) included when copying.
    file: []const u8 = "",
    location: qdiag.Location = .unknown,
    message: []const u8,
    fallback: []const u8 = "",
    /// Document block index to jump to when clicked, if known.
    block: ?u32 = null,
    count: u32 = 1,
};

pub const max_unique = 500;

pub const List = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    items: std.ArrayList(Entry) = .empty,
    total: u32 = 0,
    dropped: u32 = 0,

    pub fn init(gpa: std.mem.Allocator) List {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(self: *List) void {
        self.items.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn clear(self: *List) void {
        self.items.clearRetainingCapacity();
        _ = self.arena.reset(.retain_capacity);
        self.total = 0;
        self.dropped = 0;
    }

    pub fn isEmpty(self: *const List) bool {
        return self.items.items.len == 0;
    }

    /// Systemic fallbacks (missing font, glyph substitution, approximations) collapse across
    /// source locations so one missing font or glyph doesn't flood the warning list.
    /// Actionable authoring errors keep distinct `(line, column)` locations as separate rows
    /// so every broken line in the file is listed and clickable.
    fn collapsesAcrossLocations(kind: qdiag.Kind) bool {
        return switch (kind) {
            .missing_font, .font_substitution, .approximation => true,
            .syntax, .unsupported, .invalid_value, .reference, .limit, .host => false,
        };
    }

    /// Adds a warning, deduplicating identical entries so repeated systemic fallbacks or
    /// duplicate diagnostics at the same location don't flood the list.
    pub fn add(self: *List, e: Entry) void {
        const collapse_loc = collapsesAcrossLocations(e.kind);
        for (self.items.items) |*cur| {
            const same_loc = collapse_loc or
                (cur.location.line == e.location.line and cur.location.column == e.location.column);
            if (cur.source == e.source and cur.kind == e.kind and same_loc and
                std.mem.eql(u8, cur.origin, e.origin) and
                std.mem.eql(u8, cur.file, e.file) and
                std.mem.eql(u8, cur.message, e.message) and
                std.mem.eql(u8, cur.fallback, e.fallback))
            {
                cur.count +|= e.count;
                if (cur.block == null) cur.block = e.block;
                self.total +|= e.count;
                return;
            }
        }
        if (self.items.items.len >= max_unique) {
            self.dropped +|= e.count;
            self.total +|= e.count;
            return;
        }
        const a = self.arena.allocator();
        const origin = a.dupe(u8, e.origin) catch {
            self.dropped +|= e.count;
            return;
        };
        const file = if (e.file.len > 0) (a.dupe(u8, e.file) catch "") else "";
        const message = a.dupe(u8, e.message) catch {
            self.dropped +|= e.count;
            return;
        };
        const fallback = if (e.fallback.len > 0) (a.dupe(u8, e.fallback) catch "") else "";
        self.items.append(self.gpa, .{
            .source = e.source,
            .kind = e.kind,
            .origin = origin,
            .file = file,
            .location = e.location,
            .message = message,
            .fallback = fallback,
            .block = e.block,
            .count = e.count,
        }) catch {
            self.dropped +|= e.count;
            return;
        };
        self.total +|= e.count;
    }

    /// Fingerprint of the current warning list so callers can skip rebuilding UI layouts
    /// when nothing changed.
    pub fn signature(self: *const List) u64 {
        var h = std.hash.Wyhash.init(self.total ^ (@as(u64, self.dropped) << 32));
        for (self.items.items) |e| {
            h.update(&.{ @intFromEnum(e.source), @intFromEnum(e.kind) });
            h.update(e.origin);
            h.update(&.{0});
            h.update(e.file);
            h.update(&.{0});
            h.update(e.message);
            h.update(&.{0});
            h.update(e.fallback);
            h.update(&.{0});
            h.update(std.mem.asBytes(&e.location.line));
            h.update(std.mem.asBytes(&e.location.column));
            const blk: u32 = e.block orelse std.math.maxInt(u32);
            h.update(std.mem.asBytes(&blk));
            h.update(std.mem.asBytes(&e.count));
        }
        return h.final();
    }

    /// Formats one warning row as UTF-8.
    pub fn formatEntry(e: Entry, buf: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        formatEntryTo(&w, e) catch {};
        return w.buffered();
    }

    /// Formats a single warning for the clipboard, always including the file name(s).
    /// When the diagnostic originated in an external file (SVG, CSS, `macros.tex`),
    /// both the external file path and the referencing Markdown document path are included.
    pub fn formatSingleForCopy(e: Entry, doc_path: []const u8, alloc: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        try appendEntryForCopy(&out, alloc, e, doc_path, true);
        return out.toOwnedSlice(alloc);
    }

    /// Formats all warnings for the clipboard (CRLF-separated), including the document path
    /// and each warning's originating file path.
    pub fn formatAllForCopy(self: *const List, doc_path: []const u8, alloc: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        if (self.items.items.len == 1) {
            try appendEntryForCopy(&out, alloc, self.items.items[0], doc_path, true);
            return out.toOwnedSlice(alloc);
        }
        if (doc_path.len > 0) {
            try out.appendSlice(alloc, "Document: ");
            try out.appendSlice(alloc, doc_path);
            try out.appendSlice(alloc, "\r\n");
        }
        for (self.items.items, 0..) |e, idx| {
            if (idx > 0) try out.appendSlice(alloc, "\r\n");
            try appendEntryForCopy(&out, alloc, e, doc_path, false);
        }
        if (self.dropped > 0) {
            try out.appendSlice(alloc, "\r\n");
            var buf: [64]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "... and {d} more warning(s) omitted", .{self.dropped}) catch "";
            try out.appendSlice(alloc, s);
        }
        return out.toOwnedSlice(alloc);
    }

    /// Formats the single-line summary shown in the collapsed warning bar.
    pub fn formatSummary(self: *const List, buf: []u8) []const u8 {
        if (self.items.items.len == 0) return "";
        var w: std.Io.Writer = .fixed(buf);
        if (self.items.items.len == 1 and self.dropped == 0) {
            w.writeAll("\u{26A0}  ") catch {};
            formatEntryTo(&w, self.items.items[0]) catch {};
            return w.buffered();
        }
        var n_utf8: u32 = 0;
        var n_md: u32 = 0;
        var n_math: u32 = 0;
        var n_font: u32 = 0;
        var n_css: u32 = 0;
        var n_svg: u32 = 0;
        var n_file: u32 = 0;
        for (self.items.items) |e| {
            if (e.source == .utf8) {
                n_utf8 += e.count;
            } else if (e.source == .file) {
                n_file += e.count;
            } else if (e.source == .markdown) {
                n_md += e.count;
            } else if (e.kind == .font_substitution or e.kind == .missing_font) {
                n_font += e.count;
            } else if (e.source == .math) {
                n_math += e.count;
            } else if (e.source == .css) {
                n_css += e.count;
            } else {
                n_svg += e.count;
            }
        }
        if (self.total > self.items.items.len and self.dropped == 0) {
            // Reconcile headline occurrence count with the deduplicated row count shown in Details.
            w.print("\u{26A0}  {d} warning{s} ({d} unique): ", .{
                self.total,
                if (self.total == 1) "" else "s",
                self.items.items.len,
            }) catch {};
        } else {
            w.print("\u{26A0}  {d} warning{s}: ", .{ self.total, if (self.total == 1) "" else "s" }) catch {};
        }
        var first = true;
        appendCat(&w, &first, n_utf8, "UTF-8 error", "UTF-8 errors");
        appendCat(&w, &first, n_file, "file issue", "file issues");
        appendCat(&w, &first, n_md, "Markdown issue", "Markdown issues");
        appendCat(&w, &first, n_math, "math issue", "math issues");
        appendCat(&w, &first, n_font, "font fallback", "font fallbacks");
        appendCat(&w, &first, n_css, "CSS issue", "CSS issues");
        appendCat(&w, &first, n_svg, "SVG issue", "SVG issues");
        if (self.dropped > 0) appendCat(&w, &first, self.dropped, "more", "more");
        return w.buffered();
    }
};

fn appendCat(w: *std.Io.Writer, first: *bool, n: u32, singular: []const u8, plural: []const u8) void {
    if (n == 0) return;
    if (!first.*) w.writeAll(", ") catch {};
    first.* = false;
    w.print("{d} {s}", .{ n, if (n == 1) singular else plural }) catch {};
}

fn appendEntryForCopy(
    out: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    e: Entry,
    doc_path: []const u8,
    include_doc_ref: bool,
) !void {
    const file = if (e.file.len > 0) e.file else doc_path;
    const is_external = e.file.len > 0 and doc_path.len > 0 and !std.mem.eql(u8, e.file, doc_path);
    var num_buf: [64]u8 = undefined;

    if (e.source == .utf8 or e.source == .file) {
        if (file.len > 0) {
            try out.appendSlice(alloc, file);
            try out.appendSlice(alloc, ": ");
        }
        try out.appendSlice(alloc, e.message);
        return;
    }

    if (file.len > 0) {
        try out.appendSlice(alloc, file);
        if (e.location.line != 0) {
            const loc = if (e.location.column != 0)
                std.fmt.bufPrint(&num_buf, ":{d}:{d}", .{ e.location.line, e.location.column }) catch ""
            else
                std.fmt.bufPrint(&num_buf, ":{d}", .{e.location.line}) catch "";
            try out.appendSlice(alloc, loc);
        }
        if (e.file.len == 0 and e.origin.len > 0) {
            try out.appendSlice(alloc, ": ");
            try out.appendSlice(alloc, e.origin);
        } else if (e.file.len > 0 and std.mem.eql(u8, e.origin, "header-includes")) {
            try out.appendSlice(alloc, ": header-includes");
        }
        try out.appendSlice(alloc, ": ");
        try out.appendSlice(alloc, e.kind.label());
        try out.appendSlice(alloc, ": ");
        try out.appendSlice(alloc, e.message);
        if (e.fallback.len > 0) {
            try out.appendSlice(alloc, "; ");
            try out.appendSlice(alloc, e.fallback);
        }
        if (e.count > 1) {
            const cnt = std.fmt.bufPrint(&num_buf, " (\u{00D7}{d})", .{e.count}) catch "";
            try out.appendSlice(alloc, cnt);
        }
        if (include_doc_ref and is_external) {
            try out.appendSlice(alloc, " (in ");
            try out.appendSlice(alloc, doc_path);
            try out.append(alloc, ')');
        }
        return;
    }

    var buf: [512]u8 = undefined;
    try out.appendSlice(alloc, List.formatEntry(e, &buf));
}

fn formatEntryTo(w: *std.Io.Writer, e: Entry) !void {
    if (e.source == .utf8 or e.source == .file) {
        try w.writeAll(e.message);
        return;
    }
    try w.writeAll(e.origin);
    if (e.location.line != 0) {
        if (e.location.column != 0) {
            try w.print(":{d}:{d}", .{ e.location.line, e.location.column });
        } else {
            try w.print(":{d}", .{e.location.line});
        }
    }
    try w.print(": {s}: {s}", .{ e.kind.label(), e.message });
    if (e.fallback.len > 0) try w.print("; {s}", .{e.fallback});
    if (e.count > 1) try w.print(" (\u{00D7}{d})", .{e.count});
}

test "deduplicates identical warnings and summarizes by category" {
    var list: List = .init(std.testing.allocator);
    defer list.deinit();

    list.add(.{
        .source = .svg,
        .kind = .font_substitution,
        .origin = "diagram.svg",
        .location = .{ .line = 12, .column = 5 },
        .message = "'Arial' has no glyph for U+2081",
        .fallback = "drawn with 'Segoe UI'",
        .block = 4,
    });
    list.add(.{
        .source = .svg,
        .kind = .font_substitution,
        .origin = "diagram.svg",
        .location = .{ .line = 18, .column = 2 },
        .message = "'Arial' has no glyph for U+2081",
        .fallback = "drawn with 'Segoe UI'",
        .block = 9,
    });
    list.add(.{
        .source = .math,
        .kind = .unsupported,
        .origin = "math",
        .message = "unknown or unsupported command '\\matrx'",
        .block = 7,
    });

    try std.testing.expectEqual(@as(usize, 2), list.items.items.len);
    try std.testing.expectEqual(@as(u32, 3), list.total);
    try std.testing.expectEqual(@as(u32, 2), list.items.items[0].count);
    try std.testing.expectEqual(@as(?u32, 4), list.items.items[0].block);

    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "\u{26A0}  3 warnings (2 unique): 1 math issue, 2 font fallbacks",
        list.formatSummary(&buf),
    );
    try std.testing.expectEqualStrings(
        "diagram.svg:12:5: font substitution: 'Arial' has no glyph for U+2081; drawn with 'Segoe UI' (\u{00D7}2)",
        List.formatEntry(list.items.items[0], &buf),
    );
}

test "actionable syntax errors at distinct locations stay separate rows" {
    var list: List = .init(std.testing.allocator);
    defer list.deinit();

    list.add(.{
        .source = .math,
        .kind = .syntax,
        .origin = "math",
        .location = .{ .line = 41, .column = 65 },
        .message = "unexpected end of formula, expected '}'",
        .block = 10,
    });
    list.add(.{
        .source = .math,
        .kind = .syntax,
        .origin = "math",
        .location = .{ .line = 42, .column = 18 },
        .message = "unexpected end of formula, expected '}'",
        .block = 10,
    });
    // Exact same location still deduplicates with (×2).
    list.add(.{
        .source = .math,
        .kind = .syntax,
        .origin = "math",
        .location = .{ .line = 42, .column = 18 },
        .message = "unexpected end of formula, expected '}'",
        .block = 10,
    });

    try std.testing.expectEqual(@as(usize, 2), list.items.items.len);
    try std.testing.expectEqual(@as(u32, 3), list.total);
    try std.testing.expectEqual(@as(u32, 1), list.items.items[0].count);
    try std.testing.expectEqual(@as(u32, 2), list.items.items[1].count);

    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "\u{26A0}  3 warnings (2 unique): 3 math issues",
        list.formatSummary(&buf),
    );
}

test "single warning shows full message directly in summary" {
    var list: List = .init(std.testing.allocator);
    defer list.deinit();
    list.add(.{
        .source = .math,
        .kind = .syntax,
        .origin = "math",
        .message = "unexpected '}'",
        .block = 2,
    });
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("\u{26A0}  math: syntax: unexpected '}'", list.formatSummary(&buf));
}

test "file warning formats message directly" {
    var list: List = .init(std.testing.allocator);
    defer list.deinit();
    list.add(.{
        .source = .file,
        .kind = .unsupported,
        .origin = "file",
        .message = "Cannot save checkbox: file is read-only.",
    });
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("\u{26A0}  Cannot save checkbox: file is read-only.", list.formatSummary(&buf));
}

test "copy formatting includes file names for both external and document diagnostics" {
    var list: List = .init(std.testing.allocator);
    defer list.deinit();

    const doc_path = "D:\\docs\\chapter1.md";
    const svg_path = "D:\\docs\\diagram.svg";

    list.add(.{
        .source = .svg,
        .kind = .syntax,
        .origin = "diagram.svg",
        .file = svg_path,
        .location = .{ .line = 8, .column = 56 },
        .message = "XML parse error: Unexpected token '--'",
        .block = 3,
    });
    list.add(.{
        .source = .math,
        .kind = .unsupported,
        .origin = "math",
        .message = "unknown or unsupported command '\\foo'",
        .block = 5,
    });

    const one_svg = try List.formatSingleForCopy(list.items.items[0], doc_path, std.testing.allocator);
    defer std.testing.allocator.free(one_svg);
    try std.testing.expectEqualStrings(
        "D:\\docs\\diagram.svg:8:56: syntax: XML parse error: Unexpected token '--' (in D:\\docs\\chapter1.md)",
        one_svg,
    );

    const one_math = try List.formatSingleForCopy(list.items.items[1], doc_path, std.testing.allocator);
    defer std.testing.allocator.free(one_math);
    try std.testing.expectEqualStrings(
        "D:\\docs\\chapter1.md: math: unsupported: unknown or unsupported command '\\foo'",
        one_math,
    );

    const all = try list.formatAllForCopy(doc_path, std.testing.allocator);
    defer std.testing.allocator.free(all);
    try std.testing.expectEqualStrings(
        "Document: D:\\docs\\chapter1.md\r\n" ++
            "D:\\docs\\diagram.svg:8:56: syntax: XML parse error: Unexpected token '--'\r\n" ++
            "D:\\docs\\chapter1.md: math: unsupported: unknown or unsupported command '\\foo'",
        all,
    );
}

test "CSS warnings group as CSS issues and signature tracks location and block" {
    var a = List.init(std.testing.allocator);
    defer a.deinit();
    a.add(.{ .source = .css, .kind = .unsupported, .origin = "rubrikator.css", .location = .{ .line = 4, .column = 2 }, .message = "unknown property", .block = null });
    a.add(.{ .source = .math, .kind = .unsupported, .origin = "math", .message = "bad macro", .block = 1 });
    var buf: [256]u8 = undefined;
    const sum = a.formatSummary(&buf);
    try std.testing.expect(std.mem.indexOf(u8, sum, "1 CSS issue") != null);
    try std.testing.expect(std.mem.indexOf(u8, sum, "SVG") == null);

    var b = List.init(std.testing.allocator);
    defer b.deinit();
    b.add(.{ .source = .css, .kind = .unsupported, .origin = "rubrikator.css", .location = .{ .line = 10, .column = 2 }, .message = "unknown property", .block = null });
    b.add(.{ .source = .math, .kind = .unsupported, .origin = "math", .message = "bad macro", .block = 1 });
    try std.testing.expect(a.signature() != b.signature());

    var c = List.init(std.testing.allocator);
    defer c.deinit();
    c.add(.{ .source = .css, .kind = .unsupported, .origin = "rubrikator.css", .location = .{ .line = 4, .column = 2 }, .message = "unknown property", .block = 2 });
    c.add(.{ .source = .math, .kind = .unsupported, .origin = "math", .message = "bad macro", .block = 1 });
    try std.testing.expect(a.signature() != c.signature());
}
