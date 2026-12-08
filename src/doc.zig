//! Document model: vellum push events flattened into a list of blocks with styled
//! UTF-16 text runs (ready for DirectWrite). Pure Zig, no Windows dependencies.

const std = @import("std");
const vellum = @import("vellum");
const Allocator = std.mem.Allocator;

pub const Style = packed struct(u16) {
    bold: bool = false,
    italic: bool = false,
    code: bool = false,
    strike: bool = false,
    underline: bool = false,
    link: bool = false,
    math: bool = false,
    image: bool = false,
    icon: bool = false, // decoration (e.g. the "leaves rubrikator" arrow), not document text
    display: bool = false, // with `math`: $$...$$ (display style)
    _pad: u6 = 0,

    fn eql(a: Style, b: Style) bool {
        return @as(u16, @bitCast(a)) == @as(u16, @bitCast(b));
    }
};

pub const no_link = std.math.maxInt(u32);

/// `start` is an absolute index into Doc.text.
pub const Run = struct { start: u32, len: u32, style: Style, link: u32 = no_link };
pub const Span = struct { start: u32 = 0, len: u32 = 0 };

pub const TaskMarker = struct {
    checked: bool,
    mark_offset: u32,
};

pub const Marker = union(enum) {
    none,
    bullet: u8, // nesting depth (0-based) picks the glyph
    number: u32,
    task: TaskMarker,
};

pub const Kind = enum(u8) { paragraph, heading, code, math, hr, table, images, raw };

/// Raw LaTeX blocks (Pandoc-style raw_tex) that rubrikator can't typeset itself.
pub const RawKind = enum(u8) { none, tikz, other };

pub const Block = struct {
    kind: Kind,
    level: u8 = 0, // heading level 1..6
    depth: u8 = 0, // list nesting
    quote: u8 = 0, // blockquote nesting
    tight: bool = false, // inside a tight list item
    first_in_item: bool = false,
    marker: Marker = .none,
    text: Span = .{},
    runs: Span = .{},
    cells: Span = .{}, // tables
    images: Span = .{}, // image-only paragraphs
    raw: RawKind = .none, // for .raw blocks
    callout: u16 = 0, // innermost callout box this block is in (index + 1), 0 = none
    cols: u16 = 0,
    src_start: u32 = 0, // half-open UTF-8 byte range in source
    src_end: u32 = 0,
};

pub const Align = enum(u8) { default, left, center, right };
pub const Cell = struct {
    text: Span,
    runs: Span,
    row: u32,
    col: u32,
    header: bool,
    alignment: Align,
    src_start: u32 = 0,
    src_end: u32 = 0,

    fn extendSource(o: *Open, sp: vellum.SourceSpan) void {
        if (sp.end == 0 and sp.start == 0) return;
        if (o.src_start == 0 and o.src_end == 0) {
            o.src_start = sp.start;
            o.src_end = sp.end;
        } else {
            o.src_start = @min(o.src_start, sp.start);
            o.src_end = @max(o.src_end, sp.end);
        }
    }
};
pub const LinkKind = enum {
    anchor, // #heading in this document
    markdown, // local Markdown file: opens in rubrikator
    folder, // local folder: opens in rubrikator (Files tree + README/index)
    file, // other local file: opens in its default app
    external, // has a URL scheme: browser, mail app, ...
    footnote, // #fn-label (to the note) or #fnref-label (back to the reference)

    /// True when following the link takes you out of rubrikator.
    pub fn leaves(k: LinkKind) bool {
        return k == .file or k == .external;
    }
};

/// An image reference. Images in a paragraph on their own become an `.images` block;
/// elsewhere they stay as their "[alt]" text.
pub const Image = struct {
    src: []const u8,
    link: u32 = no_link, // enclosing link (clickable image), if any
    src_link: u32 = no_link, // the image's own link to its file
    alt: Span = .{}, // alt text (without the brackets)
    text: Span = .{}, // the whole "[alt]" placeholder in the text (replaced by the picture in text)
};

/// A callout box: a blockquote starting with "[!type] title" (GitHub alerts, Obsidian
/// callouts), or a LaTeX tcolorbox (converted to that form by the pre-pass).
pub const CalloutKind = enum(u8) {
    note,
    tip,
    important,
    warning,
    caution,
    box, // tcolorbox: colours from its options, title in a bar

    fn parse(name: []const u8) CalloutKind {
        const map = [_]struct { []const u8, CalloutKind }{
            .{ "tcolorbox", .box },  .{ "note", .note },       .{ "info", .note },        .{ "abstract", .note },
            .{ "summary", .note },   .{ "todo", .note },       .{ "example", .note },     .{ "quote", .note },
            .{ "tip", .tip },        .{ "hint", .tip },        .{ "success", .tip },      .{ "check", .tip },
            .{ "done", .tip },       .{ "important", .important }, .{ "warning", .warning }, .{ "attention", .warning },
            .{ "question", .warning }, .{ "help", .warning },  .{ "faq", .warning },      .{ "caution", .caution },
            .{ "danger", .caution }, .{ "error", .caution },   .{ "failure", .caution },  .{ "fail", .caution },
            .{ "bug", .caution },
        };
        for (map) |m| if (std.ascii.eqlIgnoreCase(name, m[0])) return m[1];
        return .note;
    }
};

pub const Callout = struct {
    kind: CalloutKind,
    title: Span = .{}, // may be empty (alerts then show their type, e.g. "Note")
    title_runs: Span = .{}, // styling of the title (bold, inline math, ...)
    quote: u8, // the blockquote level that forms the box
    depth: u8, // list nesting around the box
    back: []const u8 = "", // xcolor specs from tcolorbox options, e.g. "lightgray!25"
    frame: []const u8 = "",
};

/// A footnote: referenced as a superscript number link, its text in a section at the end.
pub const Footnote = struct {
    label: []const u8,
    ref_pos: u32 = no_link, // text position of the first reference
    block: u32 = no_link, // first block of the note in the footnote section
};

pub const ContainerKind = enum(u8) { list_item, list, blockquote, callout, footnote };
/// Block-range container `[first_block, last_block)` recorded during parsing (innermost first).
pub const Container = struct { kind: ContainerKind, first_block: u32, last_block: u32 };

pub const Link = struct {
    target: []const u8,
    wiki: bool = false,
    autolink: bool = false, // bare URL: the text already shows the target
    kind: LinkKind = .anchor,
    broken: bool = false, // set by the app after checking the target exists
};

/// Classifies a link target from its text alone (no filesystem access).
pub fn classifyLink(target: []const u8, wiki: bool) LinkKind {
    if (std.mem.startsWith(u8, target, "#fn-") or std.mem.startsWith(u8, target, "#fnref-")) return .footnote;
    if (target.len == 0 or target[0] == '#') return .anchor;
    if (schemeOf(target) != null) return .external;
    const path = target[0 .. std.mem.indexOfAny(u8, target, "#?") orelse target.len];
    if (!wiki and path.len > 0 and (path[path.len - 1] == '/' or path[path.len - 1] == '\\' or isDotDir(path))) return .folder;
    const ext = extOf(path);
    if (ext.len == 0) return if (wiki) .markdown else .file;
    return if (isMarkdownExt(ext)) .markdown else .file;
}

fn isDotDir(path: []const u8) bool {
    return std.mem.eql(u8, path, ".") or
        std.mem.eql(u8, path, "..") or
        std.mem.endsWith(u8, path, "/.") or
        std.mem.endsWith(u8, path, "/..") or
        std.mem.endsWith(u8, path, "\\.") or
        std.mem.endsWith(u8, path, "\\..");
}

/// "https" from "https://...", null for relative paths and drive letters ("C:\...").
pub fn schemeOf(s: []const u8) ?[]const u8 {
    const colon = std.mem.indexOfScalar(u8, s, ':') orelse return null;
    if (colon < 2 or !std.ascii.isAlphabetic(s[0])) return null;
    for (s[0..colon]) |c| if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') return null;
    return s[0..colon];
}

fn extOf(path: []const u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return "";
    const slash = std.mem.lastIndexOfAny(u8, path, "/\\");
    if (slash) |sl| if (dot < sl) return "";
    return path[dot..];
}

pub const markdown_exts = [_][]const u8{ ".md", ".markdown", ".mdown", ".mkd", ".mkdn", ".mdwn", ".mdx", ".txt" };

pub fn isMarkdownExt(ext: []const u8) bool {
    for (markdown_exts) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    return false;
}

pub const Dialect = enum {
    commonmark,
    github,
    obsidian,

    pub fn extensions(d: Dialect) vellum.Extensions {
        return switch (d) {
            .commonmark => .commonmark,
            .github => blk: {
                var ext = vellum.Extensions.github_mdview;
                ext.anchor_attributes = true;
                break :blk ext;
            },
            .obsidian => blk: {
                var ext = vellum.Extensions.obsidian;
                ext.anchor_attributes = true;
                break :blk ext;
            },
        };
    }
    pub fn name(d: Dialect) []const u8 {
        return switch (d) {
            .commonmark => "CommonMark",
            .github => "GFM",
            .obsidian => "Obsidian",
        };
    }
    /// Cheap sniffing; GFM is the default.
    pub fn detect(src: []const u8) Dialect {
        if (std.mem.indexOf(u8, src, "[[")) |i| {
            if (std.mem.indexOfPos(u8, src, i, "]]") != null) return .obsidian;
        }
        return .github;
    }
};

/// 1-based line and column in the originating Markdown source (0 = unknown).
pub const SrcPos = struct {
    line: u32 = 0,
    column: u32 = 0,
};

/// Maps a math block or inline math run (`[text_start, text_start + text_len)` in `Doc.text`)
/// to the 1-based Markdown `(line, column)` of each line in its raw LaTeX text.
pub const MathOrigin = struct {
    text_start: u32,
    text_len: u32,
    lines: Span,
};

/// Selected YAML front-matter keys (Pandoc conventions; unknown keys are ignored).
pub const FrontMatter = struct {
    math_font: ?[]const u8 = null,
    css: []const []const u8 = &.{},
    macros: []const []const u8 = &.{},
    header_includes: []const u8 = "",
    /// 1-based Markdown source line for each `\n`-separated line in `header_includes`.
    header_includes_lines: []const u32 = &.{},
};

/// Diagnostic produced by `vellum` during Markdown parsing (e.g. unclosed front matter,
/// unclosed LaTeX environment, undefined footnote reference).
pub const MarkdownDiag = struct {
    line: u32,
    column: u32,
    message: []const u8,
    block: ?u32 = null,
};

pub const Doc = struct {
    arena: std.heap.ArenaAllocator,
    meta: FrontMatter = .{},
    text: std.ArrayList(u16) = .empty,
    runs: std.ArrayList(Run) = .empty,
    blocks: std.ArrayList(Block) = .empty,
    cells: std.ArrayList(Cell) = .empty,
    containers: std.ArrayList(Container) = .empty,
    links: std.ArrayList(Link) = .empty,
    images: std.ArrayList(Image) = .empty,
    callouts: std.ArrayList(Callout) = .empty,
    footnotes: std.ArrayList(Footnote) = .empty, // in number order (1, 2, ...)
    diagnostics: std.ArrayList(MarkdownDiag) = .empty,
    math_origins: std.ArrayList(MathOrigin) = .empty,
    math_lines: std.ArrayList(SrcPos) = .empty,
    anchors: std.StringHashMapUnmanaged(u32) = .empty, // heading slug -> block (see findHeading)

    pub fn deinit(self: *Doc) void {
        var arena = self.arena; // Doc itself lives in the arena
        arena.deinit();
    }
    pub fn slice(self: *const Doc, s: Span) []const u16 {
        return self.text.items[s.start..][0..s.len];
    }
    pub fn runsOf(self: *const Doc, s: Span) []const Run {
        return self.runs.items[s.start..][0..s.len];
    }
    pub fn cellsOf(self: *const Doc, s: Span) []const Cell {
        return self.cells.items[s.start..][0..s.len];
    }
    pub fn imagesOf(self: *const Doc, s: Span) []const Image {
        return self.images.items[s.start..][0..s.len];
    }
    /// Returns the 1-based Markdown `(line, column)` for each line of the math block or
    /// inline math run covering `text_start` in `Doc.text`, or an empty slice if unknown.
    pub fn mathOriginAt(self: *const Doc, text_start: u32) []const SrcPos {
        const items = self.math_origins.items;
        var lo: usize = 0;
        var hi: usize = items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const m = items[mid];
            if (text_start < m.text_start) {
                hi = mid;
            } else if (text_start >= m.text_start + m.text_len) {
                lo = mid + 1;
            } else {
                return self.math_lines.items[m.lines.start..][0..m.lines.len];
            }
        }
        return &.{};
    }

    // --- text ranges (selection, copy, find). Positions are indexes into `text`; only text
    // that belongs to blocks and table cells counts (not callout header lines etc.).

    /// True if block `b` holds selectable/navigable text.
    pub fn isTextBlock(b: Block) bool {
        if (b.kind == .table) return b.cells.len > 0;
        return b.kind != .hr and b.kind != .images and !(b.kind == .raw and b.raw == .tikz) and b.text.len > 0;
    }

    pub fn blockStartPos(self: *const Doc, bi: usize) ?u32 {
        if (bi >= self.blocks.items.len) return null;
        const b = self.blocks.items[bi];
        if (b.kind == .table) {
            const cells = self.cellsOf(b.cells);
            return if (cells.len > 0) cells[0].text.start else null;
        }
        return if (isTextBlock(b)) b.text.start else null;
    }

    pub fn blockEndPos(self: *const Doc, bi: usize) ?u32 {
        if (bi >= self.blocks.items.len) return null;
        const b = self.blocks.items[bi];
        if (b.kind == .table) {
            const cells = self.cellsOf(b.cells);
            if (cells.len == 0) return null;
            const last = cells[cells.len - 1].text;
            return last.start + last.len;
        }
        return if (isTextBlock(b)) b.text.start + b.text.len else null;
    }

    pub const SpanLoc = struct {
        block: usize,
        cell: ?usize = null, // index into doc.cells (absolute)
        span: Span,
        runs: Span,
    };

    /// The navigable block or table cell containing `pos`.
    pub fn spanLocAt(self: *const Doc, pos: u32) ?SpanLoc {
        for (self.blocks.items, 0..) |b, bi| {
            if (b.kind == .table) {
                for (self.cellsOf(b.cells), 0..) |c, ci| {
                    if (pos >= c.text.start and pos <= c.text.start + c.text.len) {
                        return .{ .block = bi, .cell = b.cells.start + ci, .span = c.text, .runs = c.runs };
                    }
                }
            } else if (isTextBlock(b) and pos >= b.text.start and pos <= b.text.start + b.text.len) {
                return .{ .block = bi, .span = b.text, .runs = b.runs };
            }
        }
        return null;
    }

    /// The unique block or table cell containing `[lo, hi)`, or null if spanning multiple.
    pub fn spanLocForRange(self: *const Doc, lo: u32, hi: u32) ?SpanLoc {
        if (lo == hi) return self.spanLocAt(lo);
        for (self.blocks.items, 0..) |b, bi| {
            if (b.kind == .table) {
                for (self.cellsOf(b.cells), 0..) |c, ci| {
                    if (lo >= c.text.start and hi <= c.text.start + c.text.len) {
                        return .{ .block = bi, .cell = b.cells.start + ci, .span = c.text, .runs = c.runs };
                    }
                }
            } else if (isTextBlock(b) and lo >= b.text.start and hi <= b.text.start + b.text.len) {
                return .{ .block = bi, .span = b.text, .runs = b.runs };
            }
        }
        return null;
    }

    pub fn firstNavPos(self: *const Doc) ?u32 {
        for (0..self.blocks.items.len) |bi| {
            if (self.blockStartPos(bi)) |p| return p;
        }
        return null;
    }

    pub fn lastNavPos(self: *const Doc) ?u32 {
        var bi = self.blocks.items.len;
        while (bi > 0) {
            bi -= 1;
            if (self.blockEndPos(bi)) |p| return p;
        }
        return null;
    }

    /// Clamps `pos` to the nearest valid navigable text position in the document.
    pub fn clampNavPos(self: *const Doc, pos: u32) ?u32 {
        if (self.spanLocAt(pos)) |loc| {
            // Avoid landing strictly inside an atomic math/image/icon run.
            if (self.atomicRunAt(loc.runs, pos)) |r| {
                if (pos > r.start and pos < r.start + r.len) return r.start;
            }
            return pos;
        }
        var prev_end: ?u32 = null;
        for (self.blocks.items) |b| {
            if (b.kind == .table) {
                for (self.cellsOf(b.cells)) |c| {
                    if (c.text.start >= pos) return c.text.start;
                    prev_end = c.text.start + c.text.len;
                }
            } else if (isTextBlock(b)) {
                if (b.text.start >= pos) return b.text.start;
                prev_end = b.text.start + b.text.len;
            }
        }
        return prev_end;
    }

    pub fn nextNavLoc(self: *const Doc, loc: SpanLoc) ?SpanLoc {
        if (loc.cell) |ci| {
            const b = self.blocks.items[loc.block];
            const rel = ci - b.cells.start;
            if (rel + 1 < b.cells.len) {
                const c = self.cells.items[ci + 1];
                return .{ .block = loc.block, .cell = ci + 1, .span = c.text, .runs = c.runs };
            }
        }
        var bi = loc.block + 1;
        while (bi < self.blocks.items.len) : (bi += 1) {
            const b = self.blocks.items[bi];
            if (b.kind == .table) {
                const cells = self.cellsOf(b.cells);
                if (cells.len > 0) return .{ .block = bi, .cell = b.cells.start, .span = cells[0].text, .runs = cells[0].runs };
            } else if (isTextBlock(b)) {
                return .{ .block = bi, .span = b.text, .runs = b.runs };
            }
        }
        return null;
    }

    pub fn prevNavLoc(self: *const Doc, loc: SpanLoc) ?SpanLoc {
        if (loc.cell) |ci| {
            const b = self.blocks.items[loc.block];
            if (ci > b.cells.start) {
                const c = self.cells.items[ci - 1];
                return .{ .block = loc.block, .cell = ci - 1, .span = c.text, .runs = c.runs };
            }
        }
        var bi = loc.block;
        while (bi > 0) {
            bi -= 1;
            const b = self.blocks.items[bi];
            if (b.kind == .table) {
                const cells = self.cellsOf(b.cells);
                if (cells.len > 0) {
                    const last_ci = b.cells.start + cells.len - 1;
                    const c = self.cells.items[last_ci];
                    return .{ .block = bi, .cell = last_ci, .span = c.text, .runs = c.runs };
                }
            } else if (isTextBlock(b)) {
                return .{ .block = bi, .span = b.text, .runs = b.runs };
            }
        }
        return null;
    }

    /// Returns the atomic inline run (math, image, or decoration icon) covering `pos`, if any.
    pub fn atomicRunAt(self: *const Doc, runs: Span, pos: u32) ?Run {
        for (self.runsOf(runs)) |r| {
            if ((r.style.math or r.style.image or r.style.icon) and pos >= r.start and pos < r.start + r.len) return r;
        }
        return null;
    }

    /// Moves one grapheme cluster (or atomic inline run) right, across blocks/cells.
    pub fn stepRight(self: *const Doc, pos: u32) u32 {
        const loc = self.spanLocAt(pos) orelse return self.clampNavPos(pos) orelse pos;
        const end = loc.span.start + loc.span.len;
        if (pos < end) {
            if (self.atomicRunAt(loc.runs, pos)) |r| return r.start + r.len;
            return graphemeEnd(self.text.items, pos, end);
        }
        if (self.nextNavLoc(loc)) |next| return next.span.start;
        return pos;
    }

    /// Moves one grapheme cluster (or atomic inline run) left, across blocks/cells.
    pub fn stepLeft(self: *const Doc, pos: u32) u32 {
        const loc = self.spanLocAt(pos) orelse return self.clampNavPos(pos) orelse pos;
        if (pos > loc.span.start) {
            if (self.atomicRunAt(loc.runs, pos - 1)) |r| return r.start;
            return graphemeStart(self.text.items, pos, loc.span.start);
        }
        if (self.prevNavLoc(loc)) |prev| return prev.span.start + prev.span.len;
        return pos;
    }

    /// Moves to the end of the current/next word (Ctrl+Right).
    pub fn stepWordRight(self: *const Doc, pos: u32) u32 {
        const loc = self.spanLocAt(pos) orelse return self.clampNavPos(pos) orelse pos;
        const end = loc.span.start + loc.span.len;
        if (pos >= end) {
            if (self.nextNavLoc(loc)) |next| return next.span.start;
            return pos;
        }
        const t = self.text.items;
        var p = pos;
        // Skip non-word units (treating inline math/image as a single word).
        while (p < end) {
            if (self.atomicRunAt(loc.runs, p)) |r| {
                if (r.style.icon) {
                    p = r.start + r.len;
                    continue;
                }
                return r.start + r.len;
            }
            if (isWordChar(t[p])) break;
            p = graphemeEnd(t, p, end);
        }
        // Advance through word characters.
        while (p < end) {
            if (self.atomicRunAt(loc.runs, p) != null) break;
            if (!isWordChar(t[p])) break;
            p = graphemeEnd(t, p, end);
        }
        return p;
    }

    /// Moves to the start of the current/previous word (Ctrl+Left).
    pub fn stepWordLeft(self: *const Doc, pos: u32) u32 {
        const loc = self.spanLocAt(pos) orelse return self.clampNavPos(pos) orelse pos;
        if (pos <= loc.span.start) {
            if (self.prevNavLoc(loc)) |prev| return prev.span.start + prev.span.len;
            return pos;
        }
        const t = self.text.items;
        var p = pos;
        while (p > loc.span.start) {
            if (self.atomicRunAt(loc.runs, p - 1)) |r| {
                if (r.style.icon) {
                    p = r.start;
                    continue;
                }
                return r.start;
            }
            if (isWordChar(t[p - 1])) break;
            p = graphemeStart(t, p, loc.span.start);
        }
        while (p > loc.span.start) {
            if (self.atomicRunAt(loc.runs, p - 1) != null) break;
            if (!isWordChar(t[p - 1])) break;
            p = graphemeStart(t, p, loc.span.start);
        }
        return p;
    }

    /// The block (or table cell) text span containing `pos`.
    pub fn spanAt(self: *const Doc, pos: u32) ?Span {
        const loc = self.spanLocAt(pos) orelse return null;
        return loc.span;
    }

    /// The word around `pos` (letters, digits, '_'), within its block, respecting surrogate pairs
    /// and atomic inline math/image runs.
    pub fn wordAt(self: *const Doc, pos: u32) Span {
        const loc = self.spanLocAt(pos) orelse return .{ .start = pos };
        const span = loc.span;
        const end = span.start + span.len;
        const t = self.text.items;
        var a = pos;
        var b = pos;
        // If caret is strictly inside an atomic math/image run, select the whole run.
        if (pos < end) if (self.atomicRunAt(loc.runs, pos)) |r| {
            if (pos > r.start) {
                return if (r.style.math or r.style.image) .{ .start = r.start, .len = r.len } else .{ .start = pos };
            }
        };
        while (a > span.start and isWordChar(t[a - 1]) and self.atomicRunAt(loc.runs, a - 1) == null) a -= 1;
        while (b < end and isWordChar(t[b]) and self.atomicRunAt(loc.runs, b) == null) b += 1;
        if (a == b) {
            if (pos > span.start) if (self.atomicRunAt(loc.runs, pos - 1)) |r| {
                if (r.style.math or r.style.image) return .{ .start = r.start, .len = r.len };
            };
            if (b < end) {
                if (self.atomicRunAt(loc.runs, b)) |r| {
                    if (r.style.math or r.style.image) return .{ .start = r.start, .len = r.len };
                    return .{ .start = pos }; // icon run: let inline/link handle it
                }
                b = graphemeEnd(t, a, end);
            }
        }
        return .{ .start = a, .len = b - a };
    }

    /// Next structurally larger selection strictly containing `[cur_lo, cur_hi)`, or null when at document root.
    pub fn expandSelection(self: *const Doc, cur_lo: u32, cur_hi: u32) ?Span {
        const doc_len: u32 = @intCast(self.text.items.len);
        if (doc_len == 0) return null;
        const lo = @min(cur_lo, doc_len);
        const hi = @min(@max(cur_lo, cur_hi), doc_len);
        if (lo == 0 and hi == doc_len) return null;

        // Levels 1..4 apply when `[lo, hi)` sits inside a single navigable block or table cell.
        if (self.spanLocForRange(lo, hi)) |loc| {
            // Level 1: Word (wordAt on empty caret, or align partial word bounds for an existing range).
            if (lo == hi) {
                const w = self.wordAt(lo);
                if (strictlyContains(w.start, w.len, lo, hi)) return w;
            } else {
                const w = self.alignWordRange(loc, lo, hi);
                if (strictlyContains(w.start, w.len, lo, hi)) return w;
            }

            // Levels 2 & 3: Smallest enclosing inline span (styled run or quoted text) or sentence/line.
            var best_inner: ?Span = null;
            if (self.smallestInlineSpan(loc, lo, hi)) |isp| {
                best_inner = pickSmaller(best_inner, isp);
            }
            if (self.sentenceOrLineAt(loc, lo, hi)) |sl| {
                best_inner = pickSmaller(best_inner, sl);
            }
            if (best_inner) |sp| return sp;

            // Level 4: Whole block or table cell.
            if (strictlyContains(loc.span.start, loc.span.len, lo, hi)) return loc.span;
        }

        // Levels 5..7: Table row -> Whole table -> Containers -> Sections -> Whole document.
        var b_lo: usize = 0;
        var b_hi: usize = 0;
        if (self.blockRangeOverlapping(lo, hi)) |br| {
            b_lo = br.first;
            b_hi = br.last;
        } else {
            return if (strictlyContains(0, doc_len, lo, hi)) .{ .start = 0, .len = doc_len } else null;
        }

        if (b_lo + 1 == b_hi and self.blocks.items[b_lo].kind == .table) {
            const tbl = self.blocks.items[b_lo];
            const cells = self.cellsOf(tbl.cells);
            if (cells.len > 0) {
                if (tableRowSpanFor(cells, lo, hi)) |row_sp| {
                    if (strictlyContains(row_sp.start, row_sp.len, lo, hi)) return row_sp;
                }
                const tbl_start = cells[0].text.start;
                const last_cell = cells[cells.len - 1].text;
                const tbl_len = last_cell.start + last_cell.len - tbl_start;
                if (strictlyContains(tbl_start, tbl_len, lo, hi)) return .{ .start = tbl_start, .len = tbl_len };
            }
        }

        // Enclosing container (list item -> list -> blockquote/callout/footnote) and enclosing section.
        var best_block_scope: ?Span = null;
        for (self.containers.items) |cont| {
            if (cont.first_block <= b_lo and b_hi <= cont.last_block) {
                if (self.blockRangeTextSpan(cont.first_block, cont.last_block)) |sp| {
                    if (strictlyContains(sp.start, sp.len, lo, hi)) {
                        best_block_scope = sp;
                        break; // containers are stored innermost-first
                    }
                }
            }
        }

        var min_level: u8 = 7;
        var idx: usize = b_lo + 1;
        while (idx > 0) {
            idx -= 1;
            const b = self.blocks.items[idx];
            if (b.kind != .heading or b.level >= min_level) continue;
            min_level = b.level;
            var sec_end = idx + 1;
            while (sec_end < self.blocks.items.len) : (sec_end += 1) {
                const nb = self.blocks.items[sec_end];
                if (nb.kind == .heading and nb.level <= b.level) break;
            }
            if (idx <= b_lo and b_hi <= sec_end) {
                if (self.blockRangeTextSpan(idx, sec_end)) |sp| {
                    if (strictlyContains(sp.start, sp.len, lo, hi)) {
                        best_block_scope = pickSmaller(best_block_scope, sp);
                        break;
                    }
                }
            }
            if (b.level <= 1) break;
        }
        if (best_block_scope) |sp| return sp;

        // Level 7: Whole document.
        if (strictlyContains(0, doc_len, lo, hi)) return .{ .start = 0, .len = doc_len };
        return null;
    }

    fn alignWordRange(self: *const Doc, loc: SpanLoc, lo: u32, hi: u32) Span {
        const t = self.text.items;
        const end = loc.span.start + loc.span.len;
        var a = lo;
        var b = hi;
        if (self.atomicRunAt(loc.runs, a)) |r| a = r.start;
        if (b > loc.span.start) {
            if (self.atomicRunAt(loc.runs, b - 1)) |r| b = r.start + r.len;
        }
        if (a > loc.span.start and a < end and isWordChar(t[a - 1]) and isWordChar(t[a]) and self.atomicRunAt(loc.runs, a - 1) == null) {
            while (a > loc.span.start and isWordChar(t[a - 1]) and self.atomicRunAt(loc.runs, a - 1) == null) a -= 1;
        }
        if (b > loc.span.start and b < end and isWordChar(t[b - 1]) and isWordChar(t[b]) and self.atomicRunAt(loc.runs, b) == null) {
            while (b < end and isWordChar(t[b]) and self.atomicRunAt(loc.runs, b) == null) b += 1;
        }
        // Keep surrogate pairs / combining clusters intact.
        if (a > loc.span.start and a < end and (isLowSurrogate(t[a]) or isCombiningMark(t[a]))) {
            a = graphemeStart(t, a + 1, loc.span.start);
        }
        if (b > loc.span.start and b < end and (isLowSurrogate(t[b]) or isCombiningMark(t[b]))) {
            b = graphemeEnd(t, b - 1, end);
        }
        return .{ .start = a, .len = b - a };
    }

    fn smallestInlineSpan(self: *const Doc, loc: SpanLoc, lo: u32, hi: u32) ?Span {
        const runs = self.runsOf(loc.runs);
        var best: ?Span = null;
        if (runs.len > 0) {
            const Attr = enum { math, image, code, italic, bold, strike, underline, link };
            inline for (std.enums.values(Attr)) |attr| {
                const hasAttr = struct {
                    fn f(r: Run) bool {
                        if (r.style.icon) return false;
                        return switch (attr) {
                            .math => r.style.math,
                            .image => r.style.image,
                            .code => r.style.code,
                            .italic => r.style.italic,
                            .bold => r.style.bold,
                            .strike => r.style.strike,
                            .underline => r.style.underline,
                            .link => r.link != no_link,
                        };
                    }
                }.f;
                const matchLink = struct {
                    fn f(r: Run, link_id: u32) bool {
                        return if (attr == .link) !r.style.icon and r.link == link_id else hasAttr(r);
                    }
                }.f;

                // Locate runs covering `[lo, hi)` (or touching `lo` when `lo == hi`).
                var r0: ?usize = null;
                var r1: usize = 0;
                if (lo < hi) {
                    var ok = true;
                    for (runs, 0..) |r, idx| {
                        if (r.start + r.len <= lo or r.start >= hi) continue;
                        if (!hasAttr(r)) {
                            ok = false;
                            break;
                        }
                        if (r0 == null) r0 = idx else if (attr == .link and r.link != runs[r0.?].link) {
                            ok = false;
                            break;
                        }
                        r1 = idx;
                    }
                    if (!ok) r0 = null;
                } else {
                    for (runs, 0..) |r, idx| {
                        if (lo >= r.start and lo < r.start + r.len and hasAttr(r)) {
                            r0 = idx;
                            r1 = idx;
                            break;
                        }
                    }
                    if (r0 == null and lo > loc.span.start) {
                        for (runs, 0..) |r, idx| {
                            if (lo == r.start + r.len and hasAttr(r)) {
                                r0 = idx;
                                r1 = idx;
                                break;
                            }
                        }
                    }
                }
                if (r0) |start_idx| {
                    const link_id = runs[start_idx].link;
                    var a_idx = start_idx;
                    while (a_idx > 0 and matchLink(runs[a_idx - 1], link_id)) a_idx -= 1;
                    var b_idx = r1;
                    while (b_idx + 1 < runs.len and matchLink(runs[b_idx + 1], link_id)) b_idx += 1;
                    const sp_start = runs[a_idx].start;
                    const sp_end = runs[b_idx].start + runs[b_idx].len;
                    if (strictlyContains(sp_start, sp_end - sp_start, lo, hi)) {
                        best = pickSmaller(best, .{ .start = sp_start, .len = sp_end - sp_start });
                    }
                }
            }
        }

        // Paired quotes: "...", “...”, '...', ‘...’ within `loc.span`.
        const is_code = blk_code: {
            const k = self.blocks.items[loc.block].kind;
            break :blk_code k == .code or k == .raw;
        };
        if (self.smallestQuoteSpan(loc, lo, hi, is_code)) |qsp| {
            best = pickSmaller(best, qsp);
        }
        return best;
    }

    fn smallestQuoteSpan(self: *const Doc, loc: SpanLoc, lo: u32, hi: u32, is_code: bool) ?Span {
        const t = self.text.items;
        const start = loc.span.start;
        const end = start + loc.span.len;
        var best: ?Span = null;
        var open_dbl: ?u32 = null; // ASCII "
        var open_curly_dbl: ?u32 = null; // “ ... ”
        var open_sgl: ?u32 = null; // ASCII '
        var open_curly_sgl: ?u32 = null; // ‘ ... ’

        const considerPair = struct {
            fn f(cur_best: *?Span, open_p: u32, close_p: u32, sel_lo: u32, sel_hi: u32) void {
                if (open_p + 1 < close_p and strictlyContains(open_p + 1, close_p - open_p - 1, sel_lo, sel_hi)) {
                    cur_best.* = pickSmaller(cur_best.*, .{ .start = open_p + 1, .len = close_p - open_p - 1 });
                }
                if (strictlyContains(open_p, close_p + 1 - open_p, sel_lo, sel_hi)) {
                    cur_best.* = pickSmaller(cur_best.*, .{ .start = open_p, .len = close_p + 1 - open_p });
                }
            }
        }.f;

        var i = start;
        while (i < end) : (i += 1) {
            const c = t[i];
            if (is_code and c == '\n') {
                open_dbl = null;
                open_sgl = null;
                continue;
            }
            if (self.atomicRunAt(loc.runs, i)) |r| {
                i = r.start + r.len - 1;
                continue;
            }
            if (is_code and (c == '"' or c == '\'')) {
                var bs: u32 = 0;
                var k = i;
                while (k > start and t[k - 1] == '\\') : (k -= 1) bs += 1;
                if (bs % 2 == 1) continue;
            }
            switch (c) {
                '"' => {
                    if (open_dbl) |op| {
                        considerPair(&best, op, i, lo, hi);
                        open_dbl = null;
                    } else open_dbl = i;
                },
                0x201C => open_curly_dbl = i,
                0x201D => if (open_curly_dbl) |op| {
                    considerPair(&best, op, i, lo, hi);
                    open_curly_dbl = null;
                },
                '\'' => {
                    // Ignore apostrophes inside words (e.g. don't, Bob's).
                    const is_apos = i > start and i + 1 < end and isWordChar(t[i - 1]) and isWordChar(t[i + 1]);
                    if (is_apos) continue;
                    if (open_sgl) |op| {
                        considerPair(&best, op, i, lo, hi);
                        open_sgl = null;
                    } else open_sgl = i;
                },
                0x2018 => open_curly_sgl = i,
                0x2019 => {
                    const is_apos = i > start and i + 1 < end and isWordChar(t[i - 1]) and isWordChar(t[i + 1]);
                    if (is_apos) continue;
                    if (open_curly_sgl) |op| {
                        considerPair(&best, op, i, lo, hi);
                        open_curly_sgl = null;
                    }
                },
                else => {},
            }
        }
        return best;
    }

    fn sentenceOrLineAt(self: *const Doc, loc: SpanLoc, lo: u32, hi: u32) ?Span {
        const t = self.text.items;
        const start = loc.span.start;
        const end = start + loc.span.len;
        const blk_kind = self.blocks.items[loc.block].kind;
        if (blk_kind == .code or blk_kind == .raw) {
            var line_lo = start;
            var p = start;
            while (p <= end) : (p += 1) {
                if (p == end or t[p] == '\n') {
                    if (strictlyContains(line_lo, p - line_lo, lo, hi)) {
                        return .{ .start = line_lo, .len = p - line_lo };
                    }
                    line_lo = p + 1;
                }
            }
            return null;
        }

        // Prose sentence splitting within `loc.span`.
        var sent_start = start;
        var i = start;
        while (i < end) : (i += 1) {
            const c = t[i];
            if (self.isCodeOrMath(loc.runs, i)) continue;
            if (!isSentencePunct(c)) continue;

            // Consume runs of terminator punctuation like "...", "?!", "!!".
            var p = i;
            while (p + 1 < end and !self.isCodeOrMath(loc.runs, p + 1) and isSentencePunct(t[p + 1])) p += 1;

            // A dot followed directly by alnum/slash/dot is a decimal, version, path, or domain.
            if (t[p] == '.' and p + 1 < end and isIdentifierCont(t[p + 1])) {
                i = p;
                continue;
            }
            // Check abbreviations before a single '.'.
            if (c == '.' and p == i and isAbbrevBeforeDot(t, start, i, end)) {
                i = p;
                continue;
            }

            // Include trailing closing quotes, parens, brackets, footnote superscripts, and link icons.
            var close_end = p + 1;
            while (close_end < end) {
                if (self.atomicRunAt(loc.runs, close_end)) |ar| {
                    if (ar.style.icon) {
                        close_end = ar.start + ar.len;
                        continue;
                    }
                    break;
                }
                if (isSentenceClosing(t[close_end])) {
                    close_end += 1;
                } else break;
            }

            // Must end at span boundary or whitespace/break.
            if (close_end < end and !isBlank(t[close_end])) {
                i = p;
                continue;
            }

            // Ellipsis "..." followed by lowercase continues the same sentence.
            if (p > i and t[p] == '.') {
                var nw = close_end;
                while (nw < end and isBlank(t[nw])) nw += 1;
                if (nw < end and isLowerLetter(t[nw])) {
                    i = p;
                    continue;
                }
            }

            if (trimmedSentence(t, sent_start, close_end)) |sp| {
                if (strictlyContains(sp.start, sp.len, lo, hi)) return sp;
            }
            sent_start = close_end;
            i = close_end -| 1;
        }
        if (sent_start < end) {
            if (trimmedSentence(t, sent_start, end)) |sp| {
                if (strictlyContains(sp.start, sp.len, lo, hi)) return sp;
            }
        }
        return null;
    }

    fn isCodeOrMath(self: *const Doc, runs: Span, pos: u32) bool {
        for (self.runsOf(runs)) |r| {
            if (pos >= r.start and pos < r.start + r.len) return r.style.code or r.style.math or r.style.icon;
        }
        return false;
    }

    fn blockRangeOverlapping(self: *const Doc, lo: u32, hi: u32) ?struct { first: usize, last: usize } {
        var first: ?usize = null;
        var last: usize = 0;
        for (self.blocks.items, 0..) |b, bi| {
            const sp_start = self.blockStartPos(bi) orelse continue;
            const sp_end = self.blockEndPos(bi) orelse continue;
            _ = b;
            const overlaps = if (lo == hi) (lo >= sp_start and lo <= sp_end) else (sp_end > lo and sp_start < hi);
            if (!overlaps) continue;
            if (first == null) first = bi;
            last = bi + 1;
        }
        return if (first) |f| .{ .first = f, .last = last } else null;
    }

    fn blockRangeTextSpan(self: *const Doc, first_block: usize, last_block: usize) ?Span {
        var min_s: ?u32 = null;
        var max_e: u32 = 0;
        for (first_block..last_block) |bi| {
            const s = self.blockStartPos(bi) orelse continue;
            const e = self.blockEndPos(bi) orelse continue;
            min_s = if (min_s) |m| @min(m, s) else s;
            max_e = @max(max_e, e);
        }
        return if (min_s) |s| .{ .start = s, .len = max_e - s } else null;
    }

    /// Plain text of [a, b) for the clipboard: blocks separated by line breaks, table cells by
    /// tabs, decorations (link arrows) left out. Inline formulas copy as their LaTeX source.
    pub fn copyText(self: *const Doc, gpa: Allocator, a: u32, b: u32, out: *std.ArrayList(u16)) !void {
        var first = true;
        for (self.blocks.items) |blk| {
            if (blk.kind == .table) {
                var row: ?u32 = null;
                for (self.cellsOf(blk.cells), 0..) |c, k| {
                    const before = if (c.text.len > 0) c.text.start + c.text.len <= a else c.text.start < a;
                    if (before or c.text.start >= b) {
                        // Keep column positions for cells that are skipped inside a selected row.
                        if (row != null and row.? == c.row and c.text.start < b) try out.append(gpa, '\t');
                        continue;
                    }
                    if (row) |r| {
                        try out.appendSlice(gpa, if (r == c.row) &.{'\t'} else &.{ '\r', '\n' });
                    } else if (!first) try out.appendSlice(gpa, &.{ '\r', '\n' });
                    row = c.row;
                    first = false;
                    try self.appendRange(gpa, c.text, c.runs, a, b, out);
                    _ = k;
                }
                continue;
            }
            if (blk.kind == .hr) {
                if (blk.text.start <= a or blk.text.start >= b) continue;
            } else {
                if (blk.text.len == 0) continue;
                if (blk.text.start + blk.text.len <= a or blk.text.start >= b) continue;
            }
            if (!first) try out.appendSlice(gpa, &.{ '\r', '\n' });
            first = false;
            try self.appendRange(gpa, blk.text, blk.runs, a, b, out);
        }
    }

    fn appendRange(self: *const Doc, gpa: Allocator, span: Span, runs: Span, a: u32, b: u32, out: *std.ArrayList(u16)) !void {
        const lo = @max(a, span.start);
        const hi = @min(b, span.start + span.len);
        var p = lo;
        while (p < hi) : (p += 1) {
            if (self.isIcon(runs, p)) continue;
            const c = self.text.items[p];
            if (c == 0x2028) try out.appendSlice(gpa, &.{ '\r', '\n' }) else try out.append(gpa, c);
        }
    }

    fn isIcon(self: *const Doc, runs: Span, pos: u32) bool {
        for (self.runsOf(runs)) |r| if (pos >= r.start and pos < r.start + r.len) return r.style.icon;
        return false;
    }

    /// All case-insensitive occurrences of `query` inside blocks and table cells, in order.
    pub fn findAll(self: *const Doc, gpa: Allocator, query: []const u16, out: *std.ArrayList(Span)) !void {
        out.clearRetainingCapacity();
        if (query.len == 0) return;
        for (self.blocks.items) |b| {
            if (b.kind == .table) {
                for (self.cellsOf(b.cells)) |c| try self.findIn(gpa, c.text, query, out);
            } else try self.findIn(gpa, b.text, query, out);
            if (out.items.len >= 10000) return;
        }
    }

    pub const SourceJump = struct {
        block: ?usize = null,
        span: ?Span = null,
    };

    /// Finds the block whose source UTF-8 byte span contains `byte_offset` (or the nearest preceding block).
    pub fn blockAtSourceOffset(self: *const Doc, byte_offset: u32) ?usize {
        var best_before: ?usize = null;
        for (self.blocks.items, 0..) |b, i| {
            if (b.src_end > b.src_start) {
                if (byte_offset >= b.src_start and byte_offset < b.src_end) return i;
                if (b.src_start <= byte_offset) best_before = i;
            }
        }
        if (best_before) |bi| return bi;
        return if (self.blocks.items.len > 0) 0 else null;
    }

    /// Maps a raw UTF-8 file search match (`byte_offset`, `query`, surrounding snippet context)
    /// to the exact parsed block and matching `doc.text` span.
    pub fn resolveMatchAtSourceOffset(
        self: *const Doc,
        gpa: Allocator,
        byte_offset: u32,
        query: []const u16,
        ctx_before: []const u16,
        ctx_after: []const u16,
    ) SourceJump {
        const bi = self.blockAtSourceOffset(byte_offset);
        if (query.len == 0) return .{ .block = bi };

        var matches: std.ArrayList(Span) = .empty;
        defer matches.deinit(gpa);
        self.findAll(gpa, query, &matches) catch return .{ .block = bi };

        const block_idx = bi orelse {
            return .{ .block = null, .span = if (matches.items.len > 0) matches.items[0] else null };
        };
        const b = self.blocks.items[block_idx];
        var range_lo: u32 = b.text.start;
        var range_hi: u32 = b.text.start + b.text.len;
        var src_lo: u32 = b.src_start;
        var src_hi: u32 = b.src_end;

        if (b.kind == .table) {
            const cells = self.cellsOf(b.cells);
            if (cells.len == 0) return .{ .block = block_idx };
            range_lo = cells[0].text.start;
            range_hi = cells[cells.len - 1].text.start + cells[cells.len - 1].text.len;
            for (cells) |c| {
                if (c.src_end > c.src_start and byte_offset >= c.src_start and byte_offset < c.src_end) {
                    range_lo = c.text.start;
                    range_hi = c.text.start + c.text.len;
                    src_lo = c.src_start;
                    src_hi = c.src_end;
                    break;
                }
            }
        }

        var best: ?Span = null;
        var best_score: i64 = std.math.minInt(i64);
        const src_span: f64 = @floatFromInt(@max(@as(u32, 1), src_hi -| src_lo));
        const src_rel: f64 = @as(f64, @floatFromInt(byte_offset -| src_lo)) / src_span;
        const doc_span: f64 = @floatFromInt(@max(@as(u32, 1), range_hi -| range_lo));

        for (matches.items) |m| {
            if (m.start < range_lo or m.start + m.len > range_hi) continue;
            const ctx_s = contextMatchScore(self.text.items, m, ctx_before, ctx_after);
            const doc_rel: f64 = @as(f64, @floatFromInt(m.start -| range_lo)) / doc_span;
            const dist_pen: i64 = @intFromFloat(@abs(doc_rel - src_rel) * 100.0);
            const score = ctx_s * 1000 - dist_pen;
            if (best == null or score > best_score) {
                best = m;
                best_score = score;
            }
        }
        return .{ .block = block_idx, .span = best };
    }

    fn contextMatchScore(doc_text: []const u16, m: Span, ctx_before: []const u16, ctx_after: []const u16) i64 {
        var score: i64 = 0;
        var di: usize = m.start;
        var ci: usize = ctx_before.len;
        var steps: usize = 0;
        while (di > 0 and ci > 0 and steps < 32) {
            const cc = ctx_before[ci - 1];
            if (isMarkdownSyntaxChar(cc)) {
                ci -= 1;
                continue;
            }
            const dc = doc_text[di - 1];
            if (dc == 0) break;
            if (fold(dc) == fold(cc)) {
                score += 1;
                di -= 1;
                ci -= 1;
                steps += 1;
            } else if (dc == ' ' and (cc == '\t' or cc == '\n')) {
                score += 1;
                di -= 1;
                ci -= 1;
                steps += 1;
            } else break;
        }

        di = m.start + m.len;
        ci = 0;
        steps = 0;
        while (di < doc_text.len and ci < ctx_after.len and steps < 32) {
            const cc = ctx_after[ci];
            if (isMarkdownSyntaxChar(cc)) {
                ci += 1;
                continue;
            }
            const dc = doc_text[di];
            if (dc == 0) break;
            if (fold(dc) == fold(cc)) {
                score += 1;
                di += 1;
                ci += 1;
                steps += 1;
            } else if (dc == ' ' and (cc == '\t' or cc == '\n')) {
                score += 1;
                di += 1;
                ci += 1;
                steps += 1;
            } else break;
        }
        return score;
    }

    fn isMarkdownSyntaxChar(c: u16) bool {
        return switch (c) {
            '*', '_', '`', '~', '[', ']', '\\' => true,
            else => false,
        };
    }

    fn findIn(self: *const Doc, gpa: Allocator, span: Span, query: []const u16, out: *std.ArrayList(Span)) !void {
        if (span.len < query.len) return;
        const t = self.text.items[span.start..][0..span.len];
        var i: usize = 0;
        outer: while (i + query.len <= t.len) : (i += 1) {
            for (query, 0..) |q, k| if (fold(t[i + k]) != fold(q)) continue :outer;
            try out.append(gpa, .{ .start = span.start + @as(u32, @intCast(i)), .len = @intCast(query.len) });
            i += query.len - 1;
        }
    }

    /// Link index at an absolute text position within the given run span.
    pub fn linkAt(self: *const Doc, runs: Span, pos: u32) ?u32 {
        for (self.runsOf(runs)) |r| {
            if (pos >= r.start and pos < r.start + r.len) return if (r.link != no_link) r.link else null;
        }
        return null;
    }

    /// Block index of the task-list item containing `pos` (directly or via its innermost
    /// `list_item` container for multi-block items), or null if `pos` is not in a task item.
    pub fn taskBlockAt(self: *const Doc, pos: u32) ?usize {
        const loc = self.spanLocAt(pos) orelse return null;
        const bi = loc.block;
        if (self.blocks.items[bi].marker == .task) return bi;
        for (self.containers.items) |cont| {
            if (cont.kind != .list_item) continue;
            if (cont.first_block <= bi and bi < cont.last_block) {
                if (cont.first_block < self.blocks.items.len and self.blocks.items[cont.first_block].marker == .task) {
                    return cont.first_block;
                }
                return null;
            }
        }
        return null;
    }

    /// A block's text without decorations (the arrow after links that leave rubrikator) or image
    /// placeholders ("[alt]"), like a browser's text content: for heading slugs and the TOC.
    /// Truncated to `buf`.
    pub fn plainText(self: *const Doc, b: Block, buf: []u16) []const u16 {
        var n: usize = 0;
        for (self.runsOf(b.runs)) |r| {
            if (r.style.icon or r.style.image) continue;
            const part = self.text.items[r.start..][0..@min(r.len, buf.len - n)];
            @memcpy(buf[n..][0..part.len], part);
            n += part.len;
        }
        return buf[0..n];
    }

    /// Finds the heading whose GitHub-style slug equals `fragment` (UTF-8, may be percent-encoded).
    pub fn findHeading(self: *const Doc, fragment: []const u8) ?usize {
        var want_buf: [512]u8 = undefined;
        const want = percentDecode(fragment, &want_buf);
        var lower: [512]u8 = undefined;
        if (want.len > lower.len) return null;
        return self.anchors.get(std.ascii.lowerString(&lower, want)) orelse null;
    }

    /// Heading anchors, GitHub-style: the slug, with "-1", "-2", ... for repeats. Lowercase keys.
    /// Explicit HTML `id="..."` / `<a name="...">` anchors recorded during parsing take priority.
    fn buildAnchors(self: *Doc) !void {
        if (self.blocks.items.len == 0) {
            self.anchors.clearRetainingCapacity();
            return;
        }
        // Clamp any trailing HTML anchor placed after the last block.
        const max_block: u32 = @intCast(self.blocks.items.len - 1);
        var ait = self.anchors.valueIterator();
        while (ait.next()) |v| {
            if (v.* > max_block) v.* = max_block;
        }

        const a = self.arena.allocator();
        var seen: std.StringHashMapUnmanaged(u32) = .empty; // slug -> times seen
        defer seen.deinit(a);
        for (self.blocks.items, 0..) |b, i| {
            if (b.kind != .heading) continue;
            var tbuf: [512]u16 = undefined;
            var buf: [512]u8 = undefined;
            const slug = slugify(self.plainText(b, &tbuf), &buf);
            const key = try a.alloc(u8, slug.len);
            _ = std.ascii.lowerString(key, slug);
            const n = try seen.getOrPut(a, key);
            if (!n.found_existing) n.value_ptr.* = 0;
            const full = if (n.value_ptr.* == 0) key else try std.fmt.allocPrint(a, "{s}-{d}", .{ key, n.value_ptr.* });
            n.value_ptr.* += 1;
            const e = try self.anchors.getOrPut(a, full);
            if (!e.found_existing) e.value_ptr.* = @intCast(i);
        }
    }
};

fn percentDecode(s: []const u8, buf: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len and n < buf.len) : (n += 1) {
        if (s[i] == '%' and i + 2 < s.len) {
            if (std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16)) |v| {
                buf[n] = v;
                i += 3;
                continue;
            } else |_| {}
        }
        buf[n] = s[i];
        i += 1;
    }
    return buf[0..n];
}

/// GitHub-ish heading slug: lowercase, keep letters/digits/-/_, spaces become '-'.
pub fn slugify(text: []const u16, buf: []u8) []const u8 {
    var n: usize = 0;
    var it = std.unicode.Utf16LeIterator.init(text);
    while (it.nextCodepoint() catch null) |cp| {
        if (cp < 0x80) {
            const c: u8 = @intCast(cp);
            const out: ?u8 = if (std.ascii.isAlphanumeric(c)) std.ascii.toLower(c) else switch (c) {
                ' ' => '-',
                '-', '_' => c,
                else => null,
            };
            if (out) |o| {
                if (n >= buf.len) break;
                buf[n] = o;
                n += 1;
            }
        } else {
            var tmp: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(cp, &tmp) catch continue;
            if (n + len > buf.len) break;
            @memcpy(buf[n..][0..len], tmp[0..len]);
            n += len;
        }
    }
    return buf[0..n];
}

// ---------------------------------------------------------------- parsing

/// Optional filesystem check so local folder links without a trailing slash (like
/// `../lattice`) are classified as `.folder` during parsing (avoiding the external `↗` arrow).
pub const LinkFolderCheck = struct {
    ctx: *const anyopaque,
    isFolder: *const fn (ctx: *const anyopaque, target: []const u8) bool,
};

pub const ParseOptions = struct {
    is_folder: ?LinkFolderCheck = null,
};

pub fn parse(gpa: Allocator, source: []const u8, dialect: Dialect) !*Doc {
    return parseWith(gpa, source, dialect, .{});
}

pub fn parseWith(gpa: Allocator, source: []const u8, dialect: Dialect, opts: ParseOptions) !*Doc {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const doc = try arena.allocator().create(Doc);
    doc.* = .{ .arena = arena };
    errdefer doc.deinit();

    // UTF-16 never needs more code units than UTF-8 has bytes.
    try doc.text.ensureTotalCapacity(doc.arena.allocator(), source.len + 64);

    var diag = vellum.Diagnostics.init(gpa);
    defer diag.deinit();

    // Precompute 1-based line start offsets (LF / CRLF / lone CR, matching vellum.lineCol)
    // so embedded LaTeX formulas and front-matter `header-includes` map back to exact .md lines.
    var line_starts: std.ArrayList(u32) = .empty;
    defer line_starts.deinit(gpa);
    try line_starts.append(gpa, 0);
    {
        var i: usize = 0;
        while (i < source.len) {
            if (source[i] == '\n') {
                i += 1;
                try line_starts.append(gpa, @intCast(i));
            } else if (source[i] == '\r') {
                i += if (i + 1 < source.len and source[i + 1] == '\n') 2 else 1;
                try line_starts.append(gpa, @intCast(i));
            } else {
                i += 1;
            }
        }
    }

    var b: Builder = .{
        .doc = doc,
        .gpa = doc.arena.allocator(),
        .source = source,
        .line_starts = line_starts.items,
        .is_folder = opts.is_folder,
    };
    try vellum.parse(gpa, source, .{
        .extensions = dialect.extensions(),
        .diagnostics = &diag,
    }, &b);

    for (diag.items.items) |d| {
        const blk: ?u32 = if (doc.blockAtSourceOffset(d.span.start)) |bi| @intCast(bi) else null;
        try doc.diagnostics.append(doc.arena.allocator(), .{
            .line = d.line,
            .column = d.column,
            .message = try doc.arena.allocator().dupe(u8, d.message),
            .block = blk,
        });
    }

    try doc.buildAnchors();
    return doc;
}

pub const SelRange = struct {
    a: u32,
    b: u32,
    caret: bool = false,

    pub fn lo(self: SelRange) u32 {
        return @min(self.a, self.b);
    }
    pub fn hi(self: SelRange) u32 {
        return @max(self.a, self.b);
    }
};

/// Bounded selection history stack for structural Ctrl+W / Ctrl+Shift+W expand and shrink.
pub const ExpandStack = struct {
    items: [128]SelRange = undefined,
    len: usize = 0,

    pub fn clear(self: *ExpandStack) void {
        self.len = 0;
    }
    pub fn push(self: *ExpandStack, r: SelRange) void {
        if (self.len < self.items.len) {
            self.items[self.len] = r;
            self.len += 1;
        } else {
            std.mem.copyForwards(SelRange, self.items[0 .. self.items.len - 1], self.items[1..]);
            self.items[self.items.len - 1] = r;
        }
    }
    pub fn pop(self: *ExpandStack) ?SelRange {
        if (self.len == 0) return null;
        self.len -= 1;
        return self.items[self.len];
    }
};

fn strictlyContains(start: u32, len: u32, lo: u32, hi: u32) bool {
    const end = start + len;
    return len > 0 and start <= lo and end >= hi and (start < lo or end > hi);
}

fn pickSmaller(cur: ?Span, cand: Span) Span {
    const existing = cur orelse return cand;
    return if (cand.len < existing.len) cand else existing;
}

fn tableRowSpanFor(cells: []const Cell, lo: u32, hi: u32) ?Span {
    var target_row: ?u32 = null;
    for (cells) |c| {
        const overlaps = if (lo == hi)
            (lo >= c.text.start and lo <= c.text.start + c.text.len)
        else if (c.text.len == 0)
            (c.text.start >= lo and c.text.start < hi)
        else
            (c.text.start + c.text.len > lo and c.text.start < hi);
        if (!overlaps) continue;
        if (target_row == null) target_row = c.row else if (target_row.? != c.row) return null;
    }
    const row = target_row orelse return null;
    var r_start: ?u32 = null;
    var r_end: u32 = 0;
    for (cells) |c| {
        if (c.row != row) continue;
        if (r_start == null) r_start = c.text.start;
        r_end = c.text.start + c.text.len;
    }
    return if (r_start) |s| .{ .start = s, .len = r_end - s } else null;
}

fn isHighSurrogate(c: u16) bool {
    return c >= 0xD800 and c <= 0xDBFF;
}

fn isLowSurrogate(c: u16) bool {
    return c >= 0xDC00 and c <= 0xDFFF;
}

fn isCombiningMark(c: u16) bool {
    return (c >= 0x0300 and c <= 0x036F) or
        (c >= 0x1AB0 and c <= 0x1AFF) or
        (c >= 0x1DC0 and c <= 0x1DFF) or
        (c >= 0x20D0 and c <= 0x20FF) or
        (c >= 0xFE00 and c <= 0xFE0F) or
        (c >= 0xFE20 and c <= 0xFE2F);
}

fn isSkinToneModifier(t: []const u16, pos: u32, limit: u32) bool {
    return pos + 1 < limit and t[pos] == 0xD83C and t[pos + 1] >= 0xDFFB and t[pos + 1] <= 0xDFFF;
}

fn graphemeEnd(t: []const u16, pos: u32, limit: u32) u32 {
    if (pos >= limit) return limit;
    var p = pos;
    if (isHighSurrogate(t[p]) and p + 1 < limit and isLowSurrogate(t[p + 1])) p += 2 else p += 1;
    while (p < limit) {
        if (isCombiningMark(t[p])) {
            p += 1;
        } else if (isSkinToneModifier(t, p, limit)) {
            p += 2;
        } else if (t[p] == 0x200D and p + 1 < limit) {
            p += 1;
            if (isHighSurrogate(t[p]) and p + 1 < limit and isLowSurrogate(t[p + 1])) p += 2 else p += 1;
        } else break;
    }
    return p;
}

fn graphemeStart(t: []const u16, pos: u32, start: u32) u32 {
    if (pos <= start) return start;
    var p = pos;
    while (p > start) {
        if (p >= start + 2 and isLowSurrogate(t[p - 1]) and isHighSurrogate(t[p - 2])) p -= 2 else p -= 1;
        if (p == start) break;
        if (isCombiningMark(t[p])) continue;
        if (p + 1 < pos and isSkinToneModifier(t, p, pos)) continue;
        if (t[p - 1] == 0x200D) {
            p -= 1;
            continue;
        }
        break;
    }
    return p;
}

fn isSentencePunct(c: u16) bool {
    return c == '.' or c == '!' or c == '?' or c == 0x3002 or c == 0xFF01 or c == 0xFF1F;
}

fn isIdentifierCont(c: u16) bool {
    if (c < 0x80) return std.ascii.isAlphanumeric(@intCast(c)) or c == '_' or c == '/' or c == '\\';
    return false;
}

fn isSentenceClosing(c: u16) bool {
    return c == '"' or c == '\'' or c == ')' or c == ']' or c == 0x201D or c == 0x2019 or
        c == 0x00B2 or c == 0x00B3 or c == 0x00B9 or (c >= 0x2070 and c <= 0x2079);
}

fn isLowerLetter(c: u16) bool {
    if (c < 0x80) return std.ascii.isLower(@intCast(c));
    return c >= 0xDF and c <= 0xFF and c != 0xF7;
}

fn isAbbrevBeforeDot(t: []const u16, span_start: u32, dot: u32, span_end: u32) bool {
    if (dot <= span_start) return false;
    var a = dot;
    while (a > span_start and !isBlank(t[a - 1]) and t[a - 1] != '(' and t[a - 1] != '[') a -= 1;
    // Strip leading quote if any.
    while (a < dot and (t[a] == '"' or t[a] == '\'' or t[a] == 0x201C or t[a] == 0x2018)) a += 1;
    if (a >= dot) return false;
    const tok = t[a..dot];
    var buf: [24]u8 = undefined;
    if (tok.len > buf.len) return false;
    var has_internal_dot = false;
    for (tok, 0..) |u, k| {
        if (u >= 0x80) return false;
        const ch: u8 = @intCast(u);
        if (ch == '.') has_internal_dot = true;
        buf[k] = std.ascii.toLower(ch);
    }
    const low = buf[0..tok.len];
    if (has_internal_dot) {
        // Multi-dot abbreviations like "e.g.", "i.e.", "U.S.", "a.m.", "Ph.D.": not a sentence end
        // unless followed by whitespace + uppercase/digit/EOF? Even then, check next word.
        var nw = dot + 1;
        while (nw < span_end and isSentenceClosing(t[nw])) nw += 1;
        while (nw < span_end and isBlank(t[nw])) nw += 1;
        if (nw < span_end and isLowerLetter(t[nw])) return true;
        if (std.mem.eql(u8, low, "e.g") or std.mem.eql(u8, low, "i.e")) return true;
        return false;
    }
    const always = [_][]const u8{ "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "fig", "eq", "sec", "ch", "vol", "pp", "no" };
    for (always) |ab| if (std.mem.eql(u8, low, ab)) return true;

    // Context-sensitive abbreviations ("etc.", "vs.", "al.", "approx.", "inc.", "ltd.", "st."):
    // not a sentence end if followed by lowercase, digit, or comma.
    const contextual = [_][]const u8{ "etc", "vs", "al", "approx", "inc", "ltd", "st" };
    var is_ctx = false;
    for (contextual) |ab| if (std.mem.eql(u8, low, ab)) {
        is_ctx = true;
        break;
    };
    if (!is_ctx) return false;
    var nw = dot + 1;
    while (nw < span_end and isSentenceClosing(t[nw])) nw += 1;
    while (nw < span_end and isBlank(t[nw])) nw += 1;
    if (nw >= span_end) return false;
    return isLowerLetter(t[nw]) or (t[nw] >= '0' and t[nw] <= '9') or t[nw] == ',';
}

fn trimmedSentence(t: []const u16, start: u32, end: u32) ?Span {
    var a = start;
    var b = end;
    while (a < b and isBlank(t[a])) a += 1;
    while (b > a and isBlank(t[b - 1])) b -= 1;
    return if (b > a) .{ .start = a, .len = b - a } else null;
}

fn appendSuperscript(a: Allocator, out: *std.ArrayList(u16), n: u32) !void {
    const sup = [_]u16{ 0x2070, 0x00B9, 0x00B2, 0x00B3, 0x2074, 0x2075, 0x2076, 0x2077, 0x2078, 0x2079 };
    var buf: [20]u8 = undefined;
    const digits = std.fmt.bufPrint(&buf, "{d}", .{n}) catch return;
    for (digits) |c| try out.append(a, sup[c - '0']);
}

fn isWordChar(c: u16) bool {
    if (c < 0x80) return std.ascii.isAlphanumeric(@intCast(c)) or c == '_';
    return c != 0x2028 and c != 0x00A0 and c != 0x202F and !(c >= 0x2000 and c <= 0x206F); // letters etc.
}

/// Simple case folding for find: ASCII and Latin-1 letters.
fn fold(c: u16) u16 {
    if (c >= 'A' and c <= 'Z') return c + 32;
    if (c >= 0xC0 and c <= 0xDE and c != 0xD7) return c + 32;
    return c;
}

fn isBlank(c: u16) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x2028;
}

fn unquoteYaml(a: Allocator, raw: []const u8) ![]const u8 {
    const t = std.mem.trim(u8, raw, " \t\r");
    if (t.len >= 2 and t[0] == '\'' and t[t.len - 1] == '\'') {
        // Single-quoted YAML: '' escapes a literal single quote.
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 1;
        const end = t.len - 1;
        while (i < end) : (i += 1) {
            if (t[i] == '\'' and i + 1 < end and t[i + 1] == '\'') i += 1;
            try out.append(a, t[i]);
        }
        return out.toOwnedSlice(a);
    }
    if (t.len >= 2 and t[0] == '"' and t[t.len - 1] == '"') {
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 1;
        const end = t.len - 1;
        while (i < end) : (i += 1) {
            if (t[i] == '\\' and i + 1 < end) {
                i += 1;
                const c: u8 = switch (t[i]) {
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    '"' => '"',
                    '\\' => '\\',
                    else => blk: {
                        try out.append(a, '\\');
                        break :blk t[i];
                    },
                };
                try out.append(a, c);
            } else try out.append(a, t[i]);
        }
        return out.toOwnedSlice(a);
    }
    // Strip trailing inline comment (` #...`) on unquoted scalars.
    var end = t.len;
    if (std.mem.indexOf(u8, t, " #")) |ci| end = ci;
    if (std.mem.indexOf(u8, t, "\t#")) |ci| end = @min(end, ci);
    return a.dupe(u8, std.mem.trimEnd(u8, t[0..end], " \t"));
}

fn lineIndent(line: []const u8) usize {
    var n: usize = 0;
    while (n < line.len and (line[n] == ' ' or line[n] == '\t')) n += 1;
    return n;
}

fn parseYamlStringList(a: Allocator, val: []const u8, lines: []const []const u8, i: *usize, out: *std.ArrayList([]const u8)) !void {
    if (val.len >= 2 and val[0] == '[' and val[val.len - 1] == ']') {
        var it = std.mem.splitScalar(u8, val[1 .. val.len - 1], ',');
        while (it.next()) |item| {
            const v = try unquoteYaml(a, item);
            if (v.len > 0) try out.append(a, v);
        }
    } else if (val.len > 0) {
        const v = try unquoteYaml(a, val);
        if (v.len > 0) try out.append(a, v);
    } else {
        while (i.* < lines.len) : (i.* += 1) {
            const sub = lines[i.*];
            const st = std.mem.trim(u8, sub, " \t");
            if (st.len == 0 or st[0] == '#') continue;
            if (lineIndent(sub) == 0 and !std.mem.startsWith(u8, st, "- ")) break;
            if (std.mem.startsWith(u8, st, "- ")) {
                const v = try unquoteYaml(a, st[2..]);
                if (v.len > 0) try out.append(a, v);
            } else break;
        }
    }
}

fn appendHeaderLine(a: Allocator, buf: *std.ArrayList(u8), line_nums: *std.ArrayList(u32), text: []const u8, md_line: u32) !void {
    if (buf.items.len > 0) try buf.append(a, '\n');
    try buf.appendSlice(a, text);
    try line_nums.append(a, md_line);
    // If a quoted scalar decoded embedded '\n' characters, keep `line_nums` 1:1 with lines in `buf`.
    for (text) |c| if (c == '\n') try line_nums.append(a, md_line);
}

fn parseYamlFrontMatter(a: Allocator, yaml: []const u8, body_start_line: u32) !FrontMatter {
    var meta: FrontMatter = .{};
    var css_list: std.ArrayList([]const u8) = .empty;
    var macros_list: std.ArrayList([]const u8) = .empty;
    var header_buf: std.ArrayList(u8) = .empty;
    var header_lines: std.ArrayList(u32) = .empty;

    var lines: std.ArrayList([]const u8) = .empty;
    var p: usize = 0;
    while (p < yaml.len) {
        const nl = std.mem.indexOfScalarPos(u8, yaml, p, '\n') orelse yaml.len;
        try lines.append(a, std.mem.trimEnd(u8, yaml[p..nl], "\r"));
        p = @min(nl + 1, yaml.len);
    }

    var i: usize = 0;
    while (i < lines.items.len) {
        const key_line = i;
        const raw = lines.items[i];
        const trimmed = std.mem.trim(u8, raw, " \t");
        if (trimmed.len == 0 or trimmed[0] == '#' or lineIndent(raw) != 0) {
            i += 1;
            continue;
        }
        const colon = std.mem.indexOfScalar(u8, raw, ':') orelse {
            i += 1;
            continue;
        };
        const key = std.mem.trim(u8, raw[0..colon], " \t");
        const val = std.mem.trim(u8, raw[colon + 1 ..], " \t");
        i += 1;

        if (std.mem.eql(u8, key, "math-font")) {
            const v = try unquoteYaml(a, val);
            if (v.len > 0) meta.math_font = v;
        } else if (std.mem.eql(u8, key, "css")) {
            try parseYamlStringList(a, val, lines.items, &i, &css_list);
        } else if (std.mem.eql(u8, key, "macros")) {
            try parseYamlStringList(a, val, lines.items, &i, &macros_list);
        } else if (std.mem.eql(u8, key, "header-includes")) {
            const is_block = val.len > 0 and (val[0] == '|' or val[0] == '>');
            if (is_block) {
                var base_indent: ?usize = null;
                while (i < lines.items.len) : (i += 1) {
                    const sub = lines.items[i];
                    const st = std.mem.trim(u8, sub, " \t");
                    const md_line = body_start_line + @as(u32, @intCast(i));
                    if (st.len == 0) {
                        if (header_buf.items.len > 0) try appendHeaderLine(a, &header_buf, &header_lines, "", md_line);
                        continue;
                    }
                    const ind = lineIndent(sub);
                    if (ind == 0) break;
                    if (base_indent == null) base_indent = ind;
                    const cut = @min(base_indent.?, ind);
                    try appendHeaderLine(a, &header_buf, &header_lines, sub[cut..], md_line);
                }
            } else if (val.len > 0) {
                const v = try unquoteYaml(a, val);
                if (v.len > 0) {
                    try appendHeaderLine(a, &header_buf, &header_lines, v, body_start_line + @as(u32, @intCast(key_line)));
                }
            } else {
                // Block sequence (`- \newcommand{...}` or `- | ...`)
                while (i < lines.items.len) : (i += 1) {
                    const sub = lines.items[i];
                    const st = std.mem.trim(u8, sub, " \t");
                    if (st.len == 0 or st[0] == '#') continue;
                    if (lineIndent(sub) == 0 and !std.mem.startsWith(u8, st, "- ")) break;
                    if (std.mem.startsWith(u8, st, "- ")) {
                        const v = try unquoteYaml(a, st[2..]);
                        if (v.len > 0) {
                            try appendHeaderLine(a, &header_buf, &header_lines, v, body_start_line + @as(u32, @intCast(i)));
                        }
                    } else break;
                }
            }
        }
    }

    if (css_list.items.len > 0) meta.css = try css_list.toOwnedSlice(a);
    if (macros_list.items.len > 0) meta.macros = try macros_list.toOwnedSlice(a);
    if (header_buf.items.len > 0) {
        meta.header_includes = try header_buf.toOwnedSlice(a);
        meta.header_includes_lines = try header_lines.toOwnedSlice(a);
    }
    return meta;
}

const List = struct { ordered: bool, next: u32, tight: bool };
const OpenContainer = struct { kind: ContainerKind, first_block: u32 };

const Open = struct {
    kind: Kind,
    level: u8 = 0,
    raw: RawKind = .none,
    sep_pos: u32 = 0,
    text_start: u32,
    run_start: u32,
    implicit: bool = false, // paragraph opened for bare text in a tight list item
    html: bool = false,
    img_start: u32 = 0,
    img_only: bool = true, // nothing but images (and whitespace) so far
    src_start: u32 = 0,
    src_end: u32 = 0,
    math_lines_start: u32 = 0,
    math_lines_end: u32 = 0,
    math_at_line_start: bool = true,

    fn extendSource(o: *Open, sp: vellum.SourceSpan) void {
        if (sp.end == 0 and sp.start == 0) return;
        if (o.src_start == 0 and o.src_end == 0) {
            o.src_start = sp.start;
            o.src_end = sp.end;
        } else {
            o.src_start = @min(o.src_start, sp.start);
            o.src_end = @max(o.src_end, sp.end);
        }
    }
};

const Builder = struct {
    doc: *Doc,
    gpa: Allocator,
    source: []const u8 = "",
    line_starts: []const u32 = &.{},
    is_folder: ?LinkFolderCheck = null,

    quote: u8 = 0,
    lists: [32]List = undefined,
    nlists: u8 = 0,
    pending: Marker = .none,
    item_start: bool = false,
    containers: [136]OpenContainer = undefined,
    ncontainers: u16 = 0,

    open: ?Open = null,
    run_floor: u32 = 0,
    ignore_block: bool = false,

    // tables
    in_cell: bool = false,
    cell_sep: u32 = 0,
    cell_text: u32 = 0,
    cell_align: Align = .default,
    cell_src_start: u32 = 0,
    cell_src_end: u32 = 0,
    table_cells: u32 = 0,
    table_cols: u16 = 0,
    table_src_start: u32 = 0,
    row: u32 = 0,
    col: u32 = 0,

    // callouts
    quote_callout: [32]u16 = @splat(0),
    in_callout_title: bool = false,
    title_text: u32 = 0,
    title_callout: u16 = 0,

    // footnotes
    footnotes_started: bool = false,
    fn_start_block: usize = 0,

    // inline style state
    bold: u16 = 0,
    italic: u16 = 0,
    code: u16 = 0,
    strike: u16 = 0,
    underline: u16 = 0,
    math: u16 = 0,
    image: u16 = 0,
    icon: u16 = 0,
    display: u16 = 0,
    link: u32 = no_link,
    link_stack: [16]u32 = undefined,
    nlink: u8 = 0,
    cur_img: u32 = no_link,
    split_display: bool = false,
    math_new_run: bool = false,
    inline_math_span: vellum.SourceSpan = .{},
    inline_math_delim: u32 = 0,

    // HTML tag stripping state
    in_tag: bool = false,

    /// Converts a UTF-8 byte offset in `b.source` to a 1-based `(line, column)` position.
    fn posAt(b: *const Builder, byte_offset: u32) SrcPos {
        const starts = b.line_starts;
        if (starts.len == 0) return .{};
        const off: u32 = @min(byte_offset, @as(u32, @intCast(b.source.len)));
        var lo: usize = 0;
        var hi: usize = starts.len;
        while (lo + 1 < hi) {
            const mid = lo + (hi - lo) / 2;
            if (starts[mid] <= off) lo = mid else hi = mid;
        }
        return .{ .line = @intCast(lo + 1), .column = off - starts[lo] + 1 };
    }

    /// Records the 1-based Markdown `(line, column)` of each line inside `b.source[start..end]`.
    fn recordSourceLines(b: *Builder, start_off: u32, end_off: u32) !Span {
        const first_idx: u32 = @intCast(b.doc.math_lines.items.len);
        const s_len: u32 = @intCast(b.source.len);
        const s0 = @min(start_off, s_len);
        const s1 = @min(@max(end_off, s0), s_len);
        try b.doc.math_lines.append(b.gpa, b.posAt(s0));
        var p: usize = s0;
        while (p < s1) {
            if (b.source[p] == '\n') {
                p += 1;
            } else if (b.source[p] == '\r') {
                p += if (p + 1 < s1 and b.source[p + 1] == '\n') 2 else 1;
            } else {
                p += 1;
                continue;
            }
            // Strip blockquote `>` prefixes on wrapped continuation lines inside blockquotes.
            var cont = p;
            var q: u8 = 0;
            while (q < b.quote and cont < s1) : (q += 1) {
                var k = cont;
                var sp: u8 = 0;
                while (k < s1 and b.source[k] == ' ' and sp < 3) : (sp += 1) k += 1;
                if (k < s1 and b.source[k] == '>') {
                    k += 1;
                    if (k < s1 and (b.source[k] == ' ' or b.source[k] == '\t')) k += 1;
                    cont = k;
                } else break;
            }
            try b.doc.math_lines.append(b.gpa, b.posAt(@intCast(cont)));
        }
        return .{ .start = first_idx, .len = @as(u32, @intCast(b.doc.math_lines.items.len)) - first_idx };
    }

    fn style(b: *const Builder) Style {
        return .{
            .bold = b.bold > 0,
            .italic = b.italic > 0,
            .code = b.code > 0,
            .strike = b.strike > 0,
            .underline = b.underline > 0,
            .link = b.link != no_link,
            .math = b.math > 0,
            .image = b.image > 0,
            .icon = b.icon > 0,
            .display = b.display > 0,
        };
    }

    fn textLen(b: *const Builder) u32 {
        return @intCast(b.doc.text.items.len);
    }

    fn innermostCallout(b: *const Builder) u16 {
        var q: usize = @min(b.quote, b.quote_callout.len - 1);
        while (q > 0) : (q -= 1) if (b.quote_callout[q] != 0) return b.quote_callout[q];
        return 0;
    }

    fn pushContainer(b: *Builder, kind: ContainerKind) void {
        if (b.ncontainers < b.containers.len) {
            b.containers[b.ncontainers] = .{ .kind = kind, .first_block = @intCast(b.doc.blocks.items.len) };
        }
        b.ncontainers +|= 1;
    }

    fn popContainer(b: *Builder, expected: ContainerKind) !void {
        if (b.ncontainers == 0) return;
        b.ncontainers -= 1;
        if (b.ncontainers >= b.containers.len) return;
        const top = b.containers[b.ncontainers];
        if (top.kind != expected) return;
        const last: u32 = @intCast(b.doc.blocks.items.len);
        if (last > top.first_block) {
            try b.doc.containers.append(b.gpa, .{ .kind = top.kind, .first_block = top.first_block, .last_block = last });
        }
    }

    // --- vellum push-event callbacks

    pub fn enterBlock(b: *Builder, block: vellum.Block, span: vellum.SourceSpan) !void {
        switch (block) {
            .document, .table_head, .table_body, .front_matter => {},
            else => try b.closeImplicit(),
        }
        switch (block) {
            .document, .table_head, .table_body => {},
            .front_matter => |fm| {
                if (fm.kind == .yaml) {
                    // `fm.raw` begins on the line immediately after the opening `---` fence.
                    const body_line = b.posAt(span.start).line + 1;
                    b.doc.meta = try parseYamlFrontMatter(b.gpa, fm.raw, body_line);
                }
            },
            .block_quote => {
                b.pushContainer(.blockquote);
                b.quote +|= 1;
                if (b.quote < b.quote_callout.len) b.quote_callout[b.quote] = 0;
            },
            .callout => |c| {
                b.pushContainer(.callout);
                b.quote +|= 1;
                var co: Callout = .{
                    .kind = CalloutKind.parse(c.kind_name),
                    .quote = b.quote,
                    .depth = @intCast(@min(b.nlists, 255)),
                };
                if (c.attrs.len > 0) {
                    var parts = std.mem.splitScalar(u8, c.attrs, '|');
                    while (parts.next()) |opt| {
                        const eq = std.mem.indexOfScalar(u8, opt, '=') orelse continue;
                        const v = try b.gpa.dupe(u8, opt[eq + 1 ..]);
                        if (std.mem.eql(u8, opt[0..eq], "colback")) co.back = v;
                        if (std.mem.eql(u8, opt[0..eq], "colframe")) co.frame = v;
                    }
                }
                try b.doc.callouts.append(b.gpa, co);
                const id: u16 = @intCast(b.doc.callouts.items.len);
                if (b.quote < b.quote_callout.len) b.quote_callout[b.quote] = id;
            },
            .callout_title => {
                if (b.textLen() > 0) try b.doc.text.append(b.gpa, 0);
                b.in_callout_title = true;
                b.title_callout = b.innermostCallout();
                b.title_text = b.textLen();
                b.run_floor = @intCast(b.doc.runs.items.len);
            },
            .list => |l| {
                b.pushContainer(.list);
                if (b.nlists < b.lists.len) {
                    b.lists[b.nlists] = .{
                        .ordered = l.kind == .ordered,
                        .next = l.start,
                        .tight = l.tight,
                    };
                }
                b.nlists +|= 1;
            },
            .list_item => |li| {
                b.pushContainer(.list_item);
                b.item_start = true;
                if (li.is_task) {
                    b.pending = .{ .task = .{ .checked = li.checked, .mark_offset = li.task_mark_offset } };
                } else if (b.nlists > 0 and b.nlists <= b.lists.len) {
                    const l = &b.lists[b.nlists - 1];
                    if (l.ordered) {
                        b.pending = .{ .number = l.next };
                        l.next += 1;
                    } else b.pending = .{ .bullet = b.nlists - 1 };
                }
            },
            .thematic_break => {
                b.open = .{ .kind = .hr, .sep_pos = b.textLen(), .text_start = b.textLen(), .run_start = @intCast(b.doc.runs.items.len), .src_start = span.start, .src_end = span.end };
                try b.finish();
            },
            .heading => |h| {
                try b.begin(.heading, @intCast(@min(h.level, 6)), span);
                if (h.id.len > 0) try b.registerAnchor(h.id, @intCast(b.doc.blocks.items.len));
            },
            .code_block => |cb| {
                const kind: Kind = if (std.ascii.eqlIgnoreCase(cb.lang, "math"))
                    .math
                else if (std.mem.eql(u8, cb.lang, "{=latex}"))
                    .raw
                else
                    .code;
                try b.begin(kind, 0, span);
            },
            .math_block => try b.begin(.math, 0, span),
            .raw_latex => |rl| switch (rl.kind) {
                .page_break => b.ignore_block = true,
                .math_env => try b.begin(.math, 0, span),
                .tikz => {
                    try b.begin(.raw, 0, span);
                    b.open.?.raw = .tikz;
                },
                .tcolorbox, .other => {
                    try b.begin(.raw, 0, span);
                    b.open.?.raw = .other;
                },
            },
            .html_block => {
                try b.begin(.paragraph, 0, span);
                b.open.?.html = true;
                b.in_tag = false;
            },
            .paragraph => try b.begin(.paragraph, 0, span),
            .table => |t| {
                b.table_cells = @intCast(b.doc.cells.items.len);
                b.table_cols = @intCast(@min(t.alignments.len, 1024));
                b.table_src_start = span.start;
                b.row = 0;
            },
            .table_row => b.col = 0,
            .table_cell => |cell| {
                b.cell_sep = b.textLen();
                if (b.cell_sep > 0 or b.col > 0 or b.row > 0) try b.doc.text.append(b.gpa, 0);
                b.in_cell = true;
                b.cell_text = b.textLen();
                b.run_floor = @intCast(b.doc.runs.items.len);
                b.cell_src_start = span.start;
                b.cell_src_end = span.end;
                b.cell_align = switch (cell.alignment) {
                    .left => .left,
                    .center => .center,
                    .right => .right,
                    .default => .default,
                };
            },
            .footnote_def => |fd| {
                if (!b.footnotes_started) {
                    b.footnotes_started = true;
                    b.quote = 0;
                    b.nlists = 0;
                    b.pending = .none;
                    b.open = .{ .kind = .hr, .sep_pos = b.textLen(), .text_start = b.textLen(), .run_start = @intCast(b.doc.runs.items.len) };
                    try b.finish();
                }
                b.pushContainer(.footnote);
                const slot = try b.ensureFootnote(fd.index, fd.label);
                slot.block = @intCast(b.doc.blocks.items.len);
                b.fn_start_block = b.doc.blocks.items.len;
                b.lists[0] = .{ .ordered = true, .next = fd.index + 1, .tight = false };
                b.nlists = 1;
                b.pending = .{ .number = fd.index };
                b.item_start = true;
            },
            .anchor => |an| {
                const target_idx: u32 = if (an.attach_prev and b.doc.blocks.items.len > 0)
                    @intCast(b.doc.blocks.items.len - 1)
                else
                    @intCast(b.doc.blocks.items.len);
                try b.registerAnchor(an.id, target_idx);
            },
        }
    }

    pub fn leaveBlock(b: *Builder, block: vellum.Block, span: vellum.SourceSpan) !void {
        switch (block) {
            .document, .front_matter, .thematic_break, .table_head, .table_body, .anchor => {},
            .block_quote, .callout => {
                try b.closeImplicit();
                if (b.quote < b.quote_callout.len) b.quote_callout[b.quote] = 0;
                b.quote -|= 1;
                try b.popContainer(if (block == .callout) .callout else .blockquote);
            },
            .callout_title => {
                if (b.title_callout != 0) {
                    const co = &b.doc.callouts.items[b.title_callout - 1];
                    co.title = .{ .start = b.title_text, .len = b.textLen() - b.title_text };
                    co.title_runs = .{ .start = b.run_floor, .len = @as(u32, @intCast(b.doc.runs.items.len)) - b.run_floor };
                }
                b.in_callout_title = false;
                b.title_callout = 0;
            },
            .list => {
                try b.closeImplicit();
                b.nlists -|= 1;
                try b.popContainer(.list);
            },
            .list_item => {
                try b.closeImplicit();
                if (b.pending != .none) { // empty item: still show its marker
                    try b.begin(.paragraph, 0, span);
                    try b.finish();
                }
                try b.popContainer(.list_item);
            },
            .heading, .code_block, .math_block, .html_block, .paragraph => {
                if (b.open) |*o| o.extendSource(span);
                try b.finish();
            },
            .raw_latex => {
                if (b.ignore_block) {
                    b.ignore_block = false;
                } else {
                    if (b.open) |*o| o.extendSource(span);
                    try b.finish();
                }
            },
            .table_cell => |cell| {
                const runs_start = b.run_floor;
                try b.doc.cells.append(b.gpa, .{
                    .text = .{ .start = b.cell_text, .len = b.textLen() - b.cell_text },
                    .runs = .{ .start = runs_start, .len = @as(u32, @intCast(b.doc.runs.items.len)) - runs_start },
                    .row = b.row,
                    .col = b.col,
                    .header = cell.header,
                    .alignment = b.cell_align,
                    .src_start = b.cell_src_start,
                    .src_end = @max(b.cell_src_end, span.end),
                });
                b.in_cell = false;
                b.col += 1;
            },
            .table_row => b.row += 1,
            .table => {
                const n: u32 = @as(u32, @intCast(b.doc.cells.items.len)) - b.table_cells;
                var blk = b.newBlock(.table);
                blk.cells = .{ .start = b.table_cells, .len = n };
                blk.cols = b.table_cols;
                blk.src_start = b.table_src_start;
                blk.src_end = span.end;
                try b.doc.blocks.append(b.gpa, blk);
            },
            .footnote_def => |fd| {
                try b.closeImplicit();
                // Append clickable backref arrow (`↩` -> `#fnref-label`) to the last paragraph of the note.
                const target = try std.fmt.allocPrint(b.gpa, "#fnref-{s}", .{fd.label});
                const blocks = b.doc.blocks.items;
                if (blocks.len > b.fn_start_block and blocks[blocks.len - 1].kind == .paragraph and
                    blocks[blocks.len - 1].text.start + blocks[blocks.len - 1].text.len == b.textLen() and
                    blocks[blocks.len - 1].runs.start + blocks[blocks.len - 1].runs.len == b.doc.runs.items.len)
                {
                    const last = &b.doc.blocks.items[blocks.len - 1];
                    b.run_floor = last.runs.start;
                    try b.appendUnits(&.{' '});
                    try b.pushLink(target, false, false);
                    try b.appendUnits(&.{0x21A9});
                    b.popLink();
                    last.text.len = b.textLen() - last.text.start;
                    last.runs.len = @as(u32, @intCast(b.doc.runs.items.len)) - last.runs.start;
                } else {
                    try b.begin(.paragraph, 0, span);
                    try b.pushLink(target, false, false);
                    try b.appendUnits(&.{0x21A9});
                    b.popLink();
                    try b.finish();
                }
                b.nlists = 0;
                try b.popContainer(.footnote);
            },
        }
    }

    fn ensureFootnote(b: *Builder, index: u32, label: []const u8) !*Footnote {
        while (b.doc.footnotes.items.len < index) {
            try b.doc.footnotes.append(b.gpa, .{ .label = "" });
        }
        const f = &b.doc.footnotes.items[index - 1];
        if (f.label.len == 0) f.label = try b.gpa.dupe(u8, label);
        return f;
    }

    /// Ends the open paragraph before a display formula: kept if it has visible text,
    /// otherwise dropped (its list marker, if any, moves on to the formula).
    fn endParagraphPart(b: *Builder) !void {
        const o = b.open orelse return;
        for (b.doc.text.items[o.text_start..]) |c| if (!isBlank(c)) return b.finish();
        b.doc.text.items.len = o.sep_pos;
        b.doc.runs.items.len = o.run_start;
        b.open = null;
    }

    fn begin(b: *Builder, kind: Kind, level: u8, span: vellum.SourceSpan) !void {
        const sep = b.textLen();
        if (sep > 0) try b.doc.text.append(b.gpa, 0);
        const ml_start: u32 = @intCast(b.doc.math_lines.items.len);
        b.open = .{
            .kind = kind,
            .level = level,
            .sep_pos = sep,
            .text_start = b.textLen(),
            .run_start = @intCast(b.doc.runs.items.len),
            .img_start = @intCast(b.doc.images.items.len),
            .src_start = span.start,
            .src_end = span.end,
            .math_lines_start = ml_start,
            .math_lines_end = ml_start,
            .math_at_line_start = true,
        };
        b.run_floor = b.open.?.run_start;
    }

    fn closeImplicit(b: *Builder) !void {
        if (b.open) |o| if (o.implicit) try b.finish();
    }

    fn newBlock(b: *Builder, kind: Kind) Block {
        const tight = b.nlists > 0 and b.nlists <= b.lists.len and b.lists[b.nlists - 1].tight;
        const blk: Block = .{
            .kind = kind,
            .depth = @intCast(@min(b.nlists, 255)),
            .quote = b.quote,
            .tight = tight,
            .first_in_item = b.item_start,
            .marker = b.pending,
            .callout = b.innermostCallout(),
        };
        b.pending = .none;
        b.item_start = false;
        return blk;
    }

    fn finish(b: *Builder) !void {
        const o = b.open orelse return;
        b.open = null;
        const doc_text = &b.doc.text;
        if (o.kind == .code or o.kind == .math or o.kind == .raw) {
            while (doc_text.items.len > o.text_start and doc_text.items[doc_text.items.len - 1] == '\n') doc_text.items.len -= 1;
        }
        var text_start = o.text_start;
        if (o.kind == .paragraph and !o.html) {
            // Trim surrounding whitespace (left over when display math was split out).
            while (doc_text.items.len > text_start and isBlank(doc_text.items[doc_text.items.len - 1])) doc_text.items.len -= 1;
            if (doc_text.items.len == text_start and b.pending == .none) {
                doc_text.items.len = o.sep_pos;
                b.doc.runs.items.len = o.run_start; // nothing left: no block
                return;
            }
            while (text_start < doc_text.items.len and isBlank(doc_text.items[text_start])) text_start += 1;
            for (b.doc.runs.items[o.run_start..]) |*r| {
                if (r.start + r.len <= text_start) {
                    r.len = 0;
                } else if (r.start < text_start) {
                    r.len -= text_start - r.start;
                    r.start = text_start;
                }
            }
        }
        if (o.html) {
            var visible = false;
            for (doc_text.items[o.text_start..]) |c| {
                if (c != ' ' and c != 0x2028 and c != '\n') visible = true;
            }
            if (!visible) {
                doc_text.items.len = o.sep_pos;
                b.doc.runs.items.len = o.run_start;
                return;
            }
        }
        // Runs may extend past trimmed text; clamp them.
        const end: u32 = @intCast(doc_text.items.len);
        for (b.doc.runs.items[o.run_start..]) |*r| {
            if (r.start >= end) r.len = 0 else if (r.start + r.len > end) r.len = end - r.start;
        }
        const nimg: u32 = @as(u32, @intCast(b.doc.images.items.len)) - o.img_start;
        const images_only = o.kind == .paragraph and !o.html and nimg > 0 and o.img_only;
        var blk = b.newBlock(if (images_only) .images else o.kind);
        if (images_only) blk.images = .{ .start = o.img_start, .len = nimg };
        blk.raw = o.raw;
        blk.level = o.level;
        blk.src_start = o.src_start;
        blk.src_end = o.src_end;
        blk.text = .{ .start = text_start, .len = end - text_start };
        blk.runs = .{ .start = o.run_start, .len = @as(u32, @intCast(b.doc.runs.items.len)) - o.run_start };
        if (o.kind == .math and o.math_lines_end > o.math_lines_start) {
            try b.doc.math_origins.append(b.gpa, .{
                .text_start = text_start,
                .text_len = end - text_start,
                .lines = .{ .start = o.math_lines_start, .len = o.math_lines_end - o.math_lines_start },
            });
        }
        try b.doc.blocks.append(b.gpa, blk);
    }

    // --- span events

    fn pushLink(b: *Builder, target: []const u8, wiki: bool, autolink: bool) !void {
        if (b.nlink < b.link_stack.len) b.link_stack[b.nlink] = b.link;
        b.nlink +|= 1;
        b.link = @intCast(b.doc.links.items.len);
        var kind = classifyLink(target, wiki);
        if (!wiki and (kind == .file or kind == .markdown)) {
            if (b.is_folder) |check| if (check.isFolder(check.ctx, target)) {
                kind = .folder;
            };
        }
        try b.doc.links.append(b.gpa, .{
            .target = try b.gpa.dupe(u8, target),
            .wiki = wiki,
            .autolink = autolink,
            .kind = kind,
        });
    }
    fn popLink(b: *Builder) void {
        b.nlink -|= 1;
        b.link = if (b.nlink < b.link_stack.len) b.link_stack[b.nlink] else no_link;
    }

    pub fn enterSpan(b: *Builder, span: vellum.Span, src_span: vellum.SourceSpan) !void {
        if (b.ignore_block) return;
        switch (span) {
            .emphasis => b.italic += 1,
            .strong => b.bold += 1,
            .code => b.code += 1,
            .strikethrough => b.strike += 1,
            .math_inline => {
                b.math += 1;
                b.math_new_run = true;
                b.inline_math_span = src_span;
                b.inline_math_delim = 1;
            },
            .math_display => {
                // Like Pandoc/GitHub: $$...$$ is a display formula on its own line, even when
                // it shares a paragraph with text. Split the paragraph around it.
                if (b.open) |o| if (o.kind == .paragraph and !o.html) {
                    try b.endParagraphPart();
                    try b.begin(.math, 0, src_span);
                    b.split_display = true;
                };
                b.math += 1;
                b.display += 1;
                b.math_new_run = true;
                b.inline_math_span = src_span;
                b.inline_math_delim = 2;
            },
            .link => |l| try b.pushLink(l.href, false, l.autolink),
            .wikilink => |wl| try b.pushLink(wl.target, true, false),
            .anchor => |an| try b.registerAnchor(an.id, @intCast(b.doc.blocks.items.len)),
            .footnote_ref => |fr| {
                if (b.open == null and !b.in_cell and !b.in_callout_title) {
                    try b.begin(.paragraph, 0, src_span);
                    b.open.?.implicit = true;
                }
                const slot = try b.ensureFootnote(fr.index, fr.label);
                if (slot.ref_pos == no_link) slot.ref_pos = b.textLen();
                const target = try std.fmt.allocPrint(b.gpa, "#fn-{s}", .{fr.label});
                try b.pushLink(target, false, false);
                var sup_units: std.ArrayList(u16) = .empty;
                defer sup_units.deinit(b.gpa);
                try appendSuperscript(b.gpa, &sup_units, fr.index);
                try b.appendUnits(sup_units.items);
                b.popLink();
            },
            .image => |im| {
                if (b.open == null and !b.in_cell and !b.in_callout_title) {
                    try b.begin(.paragraph, 0, src_span);
                    b.open.?.implicit = true;
                }
                const outer = b.link;
                try b.pushLink(im.src, false, false);
                const src_link = b.link;
                // In a link ([![badge](b.svg)](url)), the picture's text belongs to that link.
                if (outer != no_link) b.link = outer;
                b.image += 1;
                const start = b.textLen();
                try b.appendStyled("[");
                b.cur_img = @intCast(b.doc.images.items.len);
                try b.doc.images.append(b.gpa, .{
                    .src = b.doc.links.items[src_link].target,
                    .link = outer,
                    .src_link = src_link,
                    .alt = .{ .start = b.textLen() },
                    .text = .{ .start = start },
                });
            },
        }
        if (b.open) |*o| o.extendSource(src_span);
    }

    pub fn leaveSpan(b: *Builder, span: vellum.Span, src_span: vellum.SourceSpan) !void {
        if (b.ignore_block) return;
        switch (span) {
            .emphasis => b.italic -|= 1,
            .strong => b.bold -|= 1,
            .code => b.code -|= 1,
            .strikethrough => b.strike -|= 1,
            .math_inline => b.math -|= 1,
            .math_display => {
                b.math -|= 1;
                b.display -|= 1;
                if (b.split_display) {
                    b.split_display = false;
                    if (b.open) |*o| o.extendSource(src_span);
                    try b.finish();
                }
            },
            .link, .wikilink => {
                if (b.link != no_link) {
                    const l = b.doc.links.items[b.link];
                    if (l.kind.leaves() and !l.autolink) {
                        b.icon += 1;
                        try b.appendUnits(&.{ 0x202F, 0x2197 }); // narrow no-break space, NE arrow
                        b.icon -= 1;
                    }
                }
                b.popLink();
            },
            .footnote_ref, .anchor => {},
            .image => {
                const cur = b.cur_img;
                if (cur != no_link) {
                    const img = &b.doc.images.items[cur];
                    img.alt.len = b.textLen() - img.alt.start;
                    b.cur_img = no_link;
                }
                try b.appendStyled("]");
                if (cur != no_link) {
                    const img = &b.doc.images.items[cur];
                    img.text.len = b.textLen() - img.text.start;
                }
                b.image -|= 1;
                b.popLink();
            },
        }
    }

    // --- text events

    pub fn text(b: *Builder, kind: vellum.TextKind, s: []const u8, span: vellum.SourceSpan) !void {
        if (b.ignore_block) return;
        if (b.open == null and !b.in_cell and !b.in_callout_title) {
            try b.begin(.paragraph, 0, span);
            b.open.?.implicit = true;
        }
        if (b.open) |*o| {
            o.extendSource(span);
            // Record exact Markdown (line, col) for each verbatim line of block math
            // ($$...$$ blocks, ```math fences, \begin{align}...\end{align}).
            if (o.kind == .math and !b.split_display) {
                if (o.math_at_line_start) {
                    var pos = b.posAt(span.start);
                    // Synthetic prefix spaces from tab expansion precede `span.start`.
                    if (span.start == span.end and s.len > 0 and s[0] == ' ') {
                        pos.column = @max(1, pos.column -| @as(u32, @intCast(s.len)));
                    }
                    try b.doc.math_lines.append(b.gpa, pos);
                    o.math_lines_end = @intCast(b.doc.math_lines.items.len);
                    o.math_at_line_start = false;
                }
                if (s.len > 0 and s[s.len - 1] == '\n') o.math_at_line_start = true;
            }
        }
        if (b.in_cell and span.end > 0) {
            if (b.cell_src_start == 0 and b.cell_src_end == 0) {
                b.cell_src_start = span.start;
                b.cell_src_end = span.end;
            } else {
                b.cell_src_start = @min(b.cell_src_start, span.start);
                b.cell_src_end = @max(b.cell_src_end, span.end);
            }
        }
        const in_code_block = if (b.open) |o| o.kind == .code or o.kind == .math or o.kind == .raw else false;
        switch (kind) {
            .normal, .code, .entity => try b.appendStyled(s),
            .math => {
                const start = b.textLen();
                try b.appendStyled(s);
                if (b.math > 0 and b.inline_math_span.end > b.inline_math_span.start + 2 * b.inline_math_delim) {
                    const c_start = b.inline_math_span.start + b.inline_math_delim;
                    const c_end = b.inline_math_span.end - b.inline_math_delim;
                    const lines = try b.recordSourceLines(c_start, c_end);
                    try b.doc.math_origins.append(b.gpa, .{
                        .text_start = start,
                        .text_len = b.textLen() - start,
                        .lines = lines,
                    });
                    b.inline_math_span = .{};
                }
            },
            .hard_break => try b.appendUnits(&.{if (in_code_block) '\n' else 0x2028}),
            .soft_break => try b.appendUnits(&.{' '}),
            .html => if (b.open != null and b.open.?.html) try b.appendHtmlBlock(s) else try b.appendInlineHtml(s),
        }
    }

    fn appendStyled(b: *Builder, s: []const u8) !void {
        const start = b.textLen();
        try b.doc.text.ensureUnusedCapacity(b.gpa, s.len);
        appendUtf8AssumeCapacity(&b.doc.text, s);
        try b.addRun(start, b.textLen() - start);
    }

    fn appendUnits(b: *Builder, units: []const u16) !void {
        const start = b.textLen();
        try b.doc.text.appendSlice(b.gpa, units);
        try b.addRun(start, @intCast(units.len));
    }

    fn addRun(b: *Builder, start: u32, len: u32) !void {
        if (len == 0) return;
        if (b.image == 0 and b.icon == 0) if (b.open) |*o| if (o.img_only) {
            for (b.doc.text.items[start..][0..len]) |c| {
                if (!isBlank(c)) {
                    o.img_only = false;
                    break;
                }
            }
        };
        const st = b.style();
        const runs = &b.doc.runs;
        const merge_ok = !(st.math and b.math_new_run);
        b.math_new_run = false;
        if (merge_ok and runs.items.len > b.run_floor) {
            const last = &runs.items[runs.items.len - 1];
            if (last.style.eql(st) and last.link == b.link and last.start + last.len == start) {
                last.len += len;
                return;
            }
        }
        try runs.append(b.gpa, .{ .start = start, .len = len, .style = st, .link = b.link });
    }

    fn appendEntity(b: *Builder, s: []const u8) !void {
        var ebuf: [8]u8 = undefined;
        if (vellum.entities.decode(s, &ebuf)) |dec| {
            try b.appendStyled(dec.text);
        } else {
            try b.appendStyled(s);
        }
    }

    fn appendInlineHtml(b: *Builder, s: []const u8) !void {
        try b.registerHtmlTagAnchor(s);
        if (isTag(s, "br")) try b.appendUnits(&.{0x2028});
    }

    /// Registers an explicit anchor ID pointing at `block_idx` (case-insensitive lookup;
    /// first explicit definition wins and takes priority over auto-generated heading slugs).
    fn registerAnchor(b: *Builder, id: []const u8, block_idx: u32) !void {
        if (id.len == 0 or id.len > 512) return;
        const key = try b.gpa.alloc(u8, id.len);
        _ = std.ascii.lowerString(key, id);
        const e = try b.doc.anchors.getOrPut(b.gpa, key);
        if (!e.found_existing) e.value_ptr.* = block_idx;
    }

    /// Registers an explicit HTML anchor (`id="..."`, or `name="..."` on `<a>`) pointing at
    /// the current/upcoming block index.
    fn registerHtmlTagAnchor(b: *Builder, tag: []const u8) !void {
        if (tag.len < 6 or tag[0] != '<' or tag[1] == '/' or tag[1] == '!' or tag[1] == '?') return;
        const is_a = isTag(tag, "a");
        const val = extractHtmlAttr(tag, "id") orelse (if (is_a) extractHtmlAttr(tag, "name") else null) orelse return;
        try b.registerAnchor(val, @intCast(b.doc.blocks.items.len));
    }

    /// Strips tags from raw HTML blocks, keeping visible text and turning
    /// <br> and closing block tags into line breaks.
    fn appendHtmlBlock(b: *Builder, s: []const u8) !void {
        var i: usize = 0;
        while (i < s.len) {
            const c = s[i];
            if (b.in_tag) {
                if (c == '>') b.in_tag = false;
                i += 1;
                continue;
            }
            if (c == '<') {
                const rest = s[i..];
                const tag_end = std.mem.indexOfScalar(u8, rest, '>') orelse rest.len;
                try b.registerHtmlTagAnchor(rest[0..@min(tag_end + 1, rest.len)]);
                if (isTag(rest, "br") or isTag(rest, "/p") or isTag(rest, "/div") or isTag(rest, "/li") or
                    isTag(rest, "/tr") or isTag(rest, "/summary") or (rest.len > 3 and rest[1] == '/' and (rest[2] == 'h' or rest[2] == 'H') and std.ascii.isDigit(rest[3])))
                {
                    try b.lineBreak();
                }
                b.in_tag = true;
                i += 1;
                continue;
            }
            const end = std.mem.indexOfScalarPos(u8, s, i, '<') orelse s.len;
            var j = i;
            while (j < end) : (j += 1) {
                const ch = s[j];
                if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r') {
                    const items = b.doc.text.items;
                    const block_start = b.open.?.text_start;
                    if (items.len > block_start and items[items.len - 1] != ' ' and items[items.len - 1] != 0x2028)
                        try b.appendUnits(&.{' '});
                } else if (ch == '&') {
                    const semi = std.mem.indexOfScalarPos(u8, s[0..end], j, ';') orelse {
                        try b.appendStyled(s[j .. j + 1]);
                        continue;
                    };
                    try b.appendEntity(s[j .. semi + 1]);
                    j = semi;
                } else {
                    var k = j;
                    while (k < end and s[k] != ' ' and s[k] != '\t' and s[k] != '\n' and s[k] != '\r' and s[k] != '&') k += 1;
                    try b.appendStyled(s[j..k]);
                    j = k - 1;
                }
            }
            i = end;
        }
    }

    fn lineBreak(b: *Builder) !void {
        const items = b.doc.text.items;
        const block_start = b.open.?.text_start;
        if (items.len > block_start and items[items.len - 1] != 0x2028) {
            if (items[items.len - 1] == ' ') b.doc.text.items.len -= 1;
            try b.appendUnits(&.{0x2028});
        }
    }
};

fn isTag(s: []const u8, name: []const u8) bool {
    if (s.len < name.len + 2 or s[0] != '<') return false;
    if (!std.ascii.eqlIgnoreCase(s[1 .. 1 + name.len], name)) return false;
    const next = s[1 + name.len];
    return !std.ascii.isAlphanumeric(next);
}

/// Extracts an HTML attribute value (`attr="val"`, `attr='val'`, or `attr=val`) from an opening tag.
fn extractHtmlAttr(tag: []const u8, attr: []const u8) ?[]const u8 {
    if (tag.len < 3 or tag[0] != '<') return null;
    // Skip tag name.
    var i: usize = 1;
    while (i < tag.len and (std.ascii.isAlphanumeric(tag[i]) or tag[i] == '-')) i += 1;
    while (i < tag.len) {
        while (i < tag.len and (tag[i] == ' ' or tag[i] == '\t' or tag[i] == '\n' or tag[i] == '\r')) i += 1;
        if (i >= tag.len or tag[i] == '>' or tag[i] == '/') return null;
        const name_start = i;
        while (i < tag.len and (std.ascii.isAlphanumeric(tag[i]) or tag[i] == '-' or tag[i] == '_' or tag[i] == ':')) i += 1;
        const name = tag[name_start..i];
        while (i < tag.len and (tag[i] == ' ' or tag[i] == '\t')) i += 1;
        if (i < tag.len and tag[i] == '=') {
            i += 1;
            while (i < tag.len and (tag[i] == ' ' or tag[i] == '\t')) i += 1;
            if (i >= tag.len) return null;
            var val: []const u8 = "";
            if (tag[i] == '"' or tag[i] == '\'') {
                const q = tag[i];
                i += 1;
                const vstart = i;
                while (i < tag.len and tag[i] != q) i += 1;
                val = tag[vstart..i];
                if (i < tag.len) i += 1;
            } else {
                const vstart = i;
                while (i < tag.len and tag[i] != ' ' and tag[i] != '\t' and tag[i] != '\n' and tag[i] != '\r' and tag[i] != '>' and tag[i] != '/') i += 1;
                val = tag[vstart..i];
            }
            if (std.ascii.eqlIgnoreCase(name, attr)) return val;
        } else if (i == name_start) {
            i += 1;
        }
    }
    return null;
}

fn encodeUtf16(cp: u21, buf: *[2]u16) []const u16 {
    if (cp < 0x10000) {
        buf[0] = @intCast(cp);
        return buf[0..1];
    }
    const v = cp - 0x10000;
    buf[0] = @intCast(0xD800 + (v >> 10));
    buf[1] = @intCast(0xDC00 + (v & 0x3FF));
    return buf[0..2];
}

/// Lenient UTF-8 -> UTF-16; invalid sequences become U+FFFD. Needs `s.len` spare capacity.
fn appendUtf8AssumeCapacity(out: *std.ArrayList(u16), s: []const u8) void {
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c < 0x80) {
            out.appendAssumeCapacity(c);
            i += 1;
            continue;
        }
        var cp: u21 = 0xFFFD;
        var n: usize = 1;
        const cont = struct {
            fn f(x: u8) bool {
                return x & 0xC0 == 0x80;
            }
        }.f;
        if (c >= 0xC2 and c < 0xE0 and i + 1 < s.len and cont(s[i + 1])) {
            cp = (@as(u21, c & 0x1F) << 6) | (s[i + 1] & 0x3F);
            n = 2;
        } else if (c >= 0xE0 and c < 0xF0 and i + 2 < s.len and cont(s[i + 1]) and cont(s[i + 2])) {
            const v = (@as(u21, c & 0x0F) << 12) | (@as(u21, s[i + 1] & 0x3F) << 6) | (s[i + 2] & 0x3F);
            if (v >= 0x800 and !(v >= 0xD800 and v <= 0xDFFF)) cp = v;
            n = 3;
        } else if (c >= 0xF0 and c < 0xF5 and i + 3 < s.len and cont(s[i + 1]) and cont(s[i + 2]) and cont(s[i + 3])) {
            const v = (@as(u21, c & 0x07) << 18) | (@as(u21, s[i + 1] & 0x3F) << 12) | (@as(u21, s[i + 2] & 0x3F) << 6) | (s[i + 3] & 0x3F);
            if (v >= 0x10000 and v <= 0x10FFFF) cp = v;
            n = 4;
        }
        var buf: [2]u16 = undefined;
        out.appendSliceAssumeCapacity(encodeUtf16(cp, &buf));
        i += n;
    }
}

// ---------------------------------------------------------------- tests

fn expectText(d: *const Doc, i: usize, want: []const u8) !void {
    const got = d.slice(d.blocks.items[i].text);
    var buf: [256]u8 = undefined;
    var n: usize = 0;
    for (got) |u| {
        buf[n] = if (u < 0x80) @intCast(u) else '?';
        n += 1;
    }
    try std.testing.expectEqualStrings(want, buf[0..n]);
}

test "blocks, lists and styles" {
    const src =
        \\---
        \\title: x
        \\---
        \\# Hello *world*
        \\
        \\Some **bold** and `code` &amp; [link](other.md#sec).
        \\
        \\- one
        \\- two
        \\  1. nested
        \\
        \\```zig
        \\const x = 1;
        \\```
        \\
        \\| a | b |
        \\|---|:-:|
        \\| 1 | 2 |
    ;
    const d = try parse(std.testing.allocator, src, .github);
    defer d.deinit();
    const blocks = d.blocks.items;
    try std.testing.expectEqual(@as(usize, 7), blocks.len);
    try std.testing.expectEqual(Kind.heading, blocks[0].kind);
    try expectText(d, 0, "Hello world");
    try expectText(d, 1, "Some bold and code & link.");
    try std.testing.expectEqual(@as(usize, 1), d.links.items.len);
    try std.testing.expectEqualStrings("other.md#sec", d.links.items[0].target);
    try std.testing.expect(blocks[2].marker == .bullet);
    try expectText(d, 2, "one");
    try std.testing.expect(blocks[4].marker == .number);
    try std.testing.expectEqual(@as(u8, 2), blocks[4].depth);
    try std.testing.expectEqual(Kind.code, blocks[5].kind);
    try expectText(d, 5, "const x = 1;");
    try std.testing.expectEqual(Kind.table, blocks[6].kind);
    try std.testing.expectEqual(@as(u32, 4), blocks[6].cells.len);
    try std.testing.expectEqual(Align.center, d.cells.items[1].alignment);
}

test "heading slugs" {
    const d = try parse(std.testing.allocator, "# Getting Started!\n\n## Getting Started\n", .github);
    defer d.deinit();
    try std.testing.expectEqual(@as(?usize, 0), d.findHeading("getting-started"));
    try std.testing.expectEqual(@as(?usize, 1), d.findHeading("getting-started-1"));
}

test "HTML anchors (<a id>, <a name>, and inline in tables)" {
    const src =
        \\<a id="perpendicular"></a>
        \\> **Definition — perpendicular lines.**
        \\
        \\<a id="plane"></a>
        \\We work in a plane.
        \\
        \\<a name="angle-types"></a>
        \\
        \\| Name | Symbol |
        \\| --- | --- |
        \\| <a id="alpha"></a>Alpha | α |
        \\
        \\See [perpendicular](#perpendicular) and [alpha](#alpha).
        \\
    ;
    const d = try parse(std.testing.allocator, src, .github);
    defer d.deinit();
    try std.testing.expectEqual(@as(?usize, 0), d.findHeading("perpendicular"));
    try std.testing.expectEqual(@as(?usize, 1), d.findHeading("plane"));
    try std.testing.expectEqual(@as(?usize, 2), d.findHeading("angle-types"));
    try std.testing.expectEqual(@as(?usize, 2), d.findHeading("alpha"));
    try std.testing.expectEqual(Kind.table, d.blocks.items[2].kind);
}

test "native {#id} anchors: all 4 forms, priority, tables, callouts, exclusions, and dialects" {
    try std.testing.expect(!Dialect.commonmark.extensions().anchor_attributes);
    try std.testing.expect(Dialect.github.extensions().anchor_attributes);
    try std.testing.expect(Dialect.obsidian.extensions().anchor_attributes);

    const src =
        \\## Intro {#custom}
        \\
        \\## Custom
        \\
        \\## Perpendicular lines {#perpendicular}
        \\
        \\**Definition.** {#def-inline} Two lines are [Perpendicular lines]{#span-perp} with **[bold]{#span-bold}** and [**inner**]{#span-inner}.
        \\
        \\{#above-quote}
        \\> Quoted {#in-quote}
        \\
        \\> [!NOTE] Callout {#co-title}
        \\> {#co-body} Inside callout
        \\
        \\- {#li-a} First item
        \\- Second item {#li-b}
        \\
        \\| Name | Symbol |
        \\| --- | --- |
        \\| {#tbl-a} Alpha | Beta {#tbl-b} |
        \\{#below-table}
        \\
        \\Code `{#in-code}` and math $x {#in-math}$ and $$y {#in-dmath}$$ and escaped \{#escaped}.
        \\
        \\```
        \\{#in-fence}
        \\```
        \\
        \\See [custom](#custom), [perp](#PERPENDICULAR), [span](#span-perp), [def](#def-inline), [quote](#above-quote), [callout](#co-body), [li](#li-b), [tbl](#below-table).
        \\
    ;

    for ([_]Dialect{ .github, .obsidian }) |dialect| {
        const d = try parse(std.testing.allocator, src, dialect);
        defer d.deinit();

        // Block order:
        // 0: Intro (heading)
        // 1: Custom (heading)
        // 2: Perpendicular lines (heading)
        // 3: Definition... (paragraph)
        // 4: Quoted (blockquote paragraph)
        // 5: Inside callout (callout body paragraph)
        // 6: First item (list paragraph)
        // 7: Second item (list paragraph)
        // 8: Table
        // 9: Code/inline-math prefix (paragraph)
        // 10: Split display math $$y {#in-dmath}$$ (math)
        // 11: and escaped {#escaped}. (paragraph)
        // 12: Fenced code block
        // 13: See ... (paragraph)
        try std.testing.expectEqual(@as(usize, 14), d.blocks.items.len);
        try expectText(d, 0, "Intro");
        try expectText(d, 2, "Perpendicular lines");
        try expectText(d, 3, "Definition. Two lines are Perpendicular lines with bold and inner.");
        try expectText(d, 4, "Quoted");
        try expectText(d, 5, "Inside callout");
        try expectText(d, 6, "First item");
        try expectText(d, 7, "Second item");
        try std.testing.expectEqual(Kind.table, d.blocks.items[8].kind);
        try expectText(d, 9, "Code {#in-code} and math x {#in-math} and");
        try std.testing.expectEqual(Kind.math, d.blocks.items[10].kind);
        try expectText(d, 10, "y {#in-dmath}");
        try expectText(d, 11, "and escaped {#escaped}.");

        // Explicit {#custom} on heading 0 takes priority over heading 1's auto-slug "custom".
        try std.testing.expectEqual(@as(?usize, 0), d.findHeading("custom"));
        try std.testing.expectEqual(@as(?usize, 0), d.findHeading("intro"));
        try std.testing.expectEqual(@as(?usize, 2), d.findHeading("perpendicular"));
        try std.testing.expectEqual(@as(?usize, 2), d.findHeading("PERPENDICULAR"));
        try std.testing.expectEqual(@as(?usize, 2), d.findHeading("perpendicular-lines"));

        // Bracketed spans and inline standalone anchors:
        try std.testing.expectEqual(@as(?usize, 3), d.findHeading("def-inline"));
        try std.testing.expectEqual(@as(?usize, 3), d.findHeading("span-perp"));
        try std.testing.expectEqual(@as(?usize, 3), d.findHeading("span-bold"));
        try std.testing.expectEqual(@as(?usize, 3), d.findHeading("span-inner"));

        // Standalone block-level above/below + containers + tables:
        try std.testing.expectEqual(@as(?usize, 4), d.findHeading("above-quote"));
        try std.testing.expectEqual(@as(?usize, 4), d.findHeading("in-quote"));
        try std.testing.expectEqual(@as(?usize, 5), d.findHeading("co-title"));
        try std.testing.expectEqual(@as(?usize, 5), d.findHeading("co-body"));
        try std.testing.expectEqual(@as(?usize, 6), d.findHeading("li-a"));
        try std.testing.expectEqual(@as(?usize, 7), d.findHeading("li-b"));
        try std.testing.expectEqual(@as(?usize, 8), d.findHeading("tbl-a"));
        try std.testing.expectEqual(@as(?usize, 8), d.findHeading("tbl-b"));
        try std.testing.expectEqual(@as(?usize, 8), d.findHeading("below-table"));

        // Exclusions never register:
        try std.testing.expectEqual(@as(?usize, null), d.findHeading("in-code"));
        try std.testing.expectEqual(@as(?usize, null), d.findHeading("in-math"));
        try std.testing.expectEqual(@as(?usize, null), d.findHeading("in-dmath"));
        try std.testing.expectEqual(@as(?usize, null), d.findHeading("escaped"));
        try std.testing.expectEqual(@as(?usize, null), d.findHeading("in-fence"));

        // Every #anchor link in the document resolves cleanly (none broken):
        var checked_links: usize = 0;
        for (d.links.items) |l| {
            if (l.kind == .anchor and l.target.len > 1) {
                checked_links += 1;
                try std.testing.expect(d.findHeading(l.target[1..]) != null);
            }
        }
        try std.testing.expectEqual(@as(usize, 8), checked_links);
    }

    // Strict CommonMark mode (Ctrl+1) leaves {#id} literal and does not register anchors.
    const cm_src = "## Title {#cm-h}\n\n[Span]{#cm-s} and {#cm-i}\n\n{#cm-b}\n";
    const cm = try parse(std.testing.allocator, cm_src, .commonmark);
    defer cm.deinit();
    try expectText(cm, 0, "Title {#cm-h}");
    try expectText(cm, 1, "[Span]{#cm-s} and {#cm-i}");
    try expectText(cm, 2, "{#cm-b}");
    try std.testing.expectEqual(@as(?usize, null), cm.findHeading("cm-h"));
    try std.testing.expectEqual(@as(?usize, null), cm.findHeading("cm-s"));
    try std.testing.expectEqual(@as(?usize, null), cm.findHeading("cm-i"));
    try std.testing.expectEqual(@as(?usize, null), cm.findHeading("cm-b"));
}

test "html blocks keep visible text" {
    const d = try parse(std.testing.allocator, "<p align=\"center\">\n  <b>Hi</b> there<br>\n</p>\n\n<!-- hidden -->\n", .github);
    defer d.deinit();
    try std.testing.expectEqual(@as(usize, 1), d.blocks.items.len);
}

// ---------------------------------------------------------------- encoding check

/// Where a file stops being valid UTF-8, for the "not UTF-8" warning.
pub const Utf8Error = struct { offset: usize, line: usize };

/// Returns the first invalid UTF-8 position (with its 1-based line), or null if valid.
pub fn checkUtf8(s: []const u8) ?Utf8Error {
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] < 0x80) {
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch break;
        if (i + n > s.len) break;
        _ = std.unicode.utf8Decode(s[i..][0..n]) catch break;
        i += n;
    } else return null;
    return .{ .offset = i, .line = std.mem.count(u8, s[0..i], "\n") + 1 };
}

test "non-ASCII text survives in list items and paragraphs" {
    const src = "Meanwhile, preheat the oven to 180\u{00B0}C\n\n7. Bake at 180\u{00B0}C for 10-12 minutes\n";
    const d = try parse(std.testing.allocator, src, .github);
    defer d.deinit();
    try std.testing.expectEqual(@as(usize, 2), d.blocks.items.len);
    for (d.blocks.items) |b| {
        try std.testing.expect(std.mem.indexOfScalar(u16, d.slice(b.text), 0xB0) != null);
    }
}

test "utf-8 check finds the first bad byte" {
    try std.testing.expectEqual(@as(?Utf8Error, null), checkUtf8("plain\n180\u{00B0}C \u{1F600}\n"));
    // Windows-1252 degree sign (single byte 0xB0) on line 3.
    const bad = checkUtf8("# Title\n\n7. Bake at 180\xB0C\n").?;
    try std.testing.expectEqual(@as(usize, 3), bad.line);
    try std.testing.expectEqual(@as(usize, 23), bad.offset);
    // Truncated sequence at end of file.
    try std.testing.expectEqual(@as(usize, 1), checkUtf8("ab\xC2").?.line);
}

test "link classification" {
    try std.testing.expectEqual(LinkKind.anchor, classifyLink("#tables", false));
    try std.testing.expectEqual(LinkKind.markdown, classifyLink("other.md#sec", false));
    try std.testing.expectEqual(LinkKind.markdown, classifyLink("../Notes/Plan.MARKDOWN", false));
    try std.testing.expectEqual(LinkKind.markdown, classifyLink("Some Page", true));
    try std.testing.expectEqual(LinkKind.file, classifyLink("photo.jpg", false));
    try std.testing.expectEqual(LinkKind.file, classifyLink("LICENSE", false));
    try std.testing.expectEqual(LinkKind.file, classifyLink("v1.2/readme", false));
    try std.testing.expectEqual(LinkKind.external, classifyLink("https://example.com/a.md", false));
    try std.testing.expectEqual(LinkKind.external, classifyLink("mailto:me@example.com", false));
    try std.testing.expectEqual(LinkKind.file, classifyLink("C:\\docs\\x.pdf", false));
    try std.testing.expectEqual(LinkKind.folder, classifyLink("docs/", false));
    try std.testing.expectEqual(LinkKind.folder, classifyLink("../lattice/#build", false));
    try std.testing.expectEqual(LinkKind.folder, classifyLink("C:\\notes\\", false));
    try std.testing.expectEqual(LinkKind.folder, classifyLink(".", false));
    try std.testing.expectEqual(LinkKind.folder, classifyLink("..", false));
    try std.testing.expectEqual(LinkKind.folder, classifyLink("../..", false));
    try std.testing.expect(!LinkKind.folder.leaves());
}

test "folder links stay in rubrikator and get no trailing arrow" {
    const Checker = struct {
        fn isFolder(_: *const anyopaque, target: []const u8) bool {
            return std.mem.eql(u8, target, "../lattice");
        }
    };
    var dummy: u8 = 0;
    const d = try parseWith(std.testing.allocator, "[lattice](../lattice) [docs](docs/) [license](LICENSE)\n", .github, .{
        .is_folder = .{ .ctx = &dummy, .isFolder = Checker.isFolder },
    });
    defer d.deinit();
    try std.testing.expectEqual(@as(usize, 3), d.links.items.len);
    try std.testing.expectEqual(LinkKind.folder, d.links.items[0].kind);
    try std.testing.expectEqual(LinkKind.folder, d.links.items[1].kind);
    try std.testing.expectEqual(LinkKind.file, d.links.items[2].kind);
    // Only LICENSE leaves rubrikator and gets the external-link arrow.
    const t = d.slice(d.blocks.items[0].text);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u16, t, &.{0x2197}));
}

test "links that leave rubrikator get a trailing arrow, bare URLs don't" {
    const d = try parse(std.testing.allocator, "[web](https://x.org) [doc](a.md) [pdf](b.pdf) https://y.org\n", .github);
    defer d.deinit();
    const t = d.slice(d.blocks.items[0].text);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u16, t, &.{0x2197}));
    // The arrow is part of the link and flagged as decoration.
    var icons: usize = 0;
    for (d.runsOf(d.blocks.items[0].runs)) |r| {
        if (r.style.icon) {
            icons += 1;
            try std.testing.expect(r.link != no_link);
            try std.testing.expect(d.links.items[r.link].kind.leaves());
        }
    }
    try std.testing.expectEqual(@as(usize, 2), icons);
}

test "heading slugs ignore the arrow after links that leave rubrikator" {
    const d = try parse(std.testing.allocator, "## P\u{00E3}o de queijo ([about](https://example.org))\n\n## Method\n\n## Method\n", .github);
    defer d.deinit();
    try std.testing.expectEqual(@as(?usize, 0), d.findHeading("p\u{00E3}o-de-queijo-about"));
    try std.testing.expectEqual(@as(?usize, 0), d.findHeading("p%C3%A3o-de-queijo-about"));
    try std.testing.expectEqual(@as(?usize, 2), d.findHeading("method-1"));
}

test "handbook sample: 140 headings, every anchor resolves except the deliberate one" {
    const d = try parse(std.testing.allocator, @embedFile("handbook.md"), .github);
    defer d.deinit();
    var headings: usize = 0;
    for (d.blocks.items) |b| headings += @intFromBool(b.kind == .heading);
    try std.testing.expectEqual(@as(usize, 140), headings);
    var anchors: usize = 0;
    for (d.links.items) |l| {
        if (l.kind != .anchor) continue;
        anchors += 1;
        const found = d.findHeading(l.target[1..]) != null;
        try std.testing.expectEqual(!std.mem.eql(u8, l.target, "#no-such-recipe"), found);
    }
    try std.testing.expectEqual(@as(usize, 9), anchors);
}

test "image-only paragraphs become image blocks" {
    const src =
        \\![cake](pictures/cake.jpg)
        \\
        \\![one](a.png) ![two](b.png)
        \\
        \\[![thumb](t.png)](https://example.org/full)
        \\
        \\Text with ![inline](i.png) image.
        \\
    ;
    const d = try parse(std.testing.allocator, src, .github);
    defer d.deinit();
    const blocks = d.blocks.items;
    try std.testing.expectEqual(@as(usize, 4), blocks.len);
    try std.testing.expectEqual(Kind.images, blocks[0].kind);
    try std.testing.expectEqual(@as(u32, 1), blocks[0].images.len);
    const cake = d.imagesOf(blocks[0].images)[0];
    try std.testing.expectEqualStrings("pictures/cake.jpg", cake.src);
    try std.testing.expectEqual(no_link, cake.link);
    try std.testing.expectEqual(@as(usize, 4), d.slice(cake.alt).len); // "cake"
    try std.testing.expectEqual(Kind.images, blocks[1].kind);
    try std.testing.expectEqual(@as(u32, 2), blocks[1].images.len);
    // Clickable image: still an image block (the link's arrow doesn't count as text).
    try std.testing.expectEqual(Kind.images, blocks[2].kind);
    const thumb = d.imagesOf(blocks[2].images)[0];
    try std.testing.expectEqualStrings("https://example.org/full", d.links.items[thumb.link].target);
    // Inline image among text stays a paragraph.
    try std.testing.expectEqual(Kind.paragraph, blocks[3].kind);
}

test "math: inline spans stay in the text, display spans and fences become blocks" {
    const src = "Euler: $e^{i\\pi}+1=0$ and $$x^2$$ inline.\n\n$$\\int_0^1 x\\,dx$$\n\n```math\n\\sum_k k\n```\n";
    const d = try parse(std.testing.allocator, src, .github);
    defer d.deinit();
    const blocks = d.blocks.items;
    // "Euler: ... and" / x^2 / "inline." / integral / sum
    try std.testing.expectEqual(@as(usize, 5), blocks.len);
    try std.testing.expectEqual(Kind.paragraph, blocks[0].kind);
    var inline_math: usize = 0;
    for (d.runsOf(blocks[0].runs)) |r| {
        if (r.style.math and !r.style.display) inline_math += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), inline_math);
    try std.testing.expectEqual(Kind.math, blocks[1].kind);
    try expectText(d, 2, "inline.");
    try std.testing.expectEqual(Kind.math, blocks[3].kind);
    try std.testing.expectEqual(Kind.math, blocks[4].kind);
}


test "display math gets its own block, also inside list items" {
    const src =
        \\**Law:**
        \\$$a + b = b + a$$
        \\Example: $5 + 3 = 3 + 5$
        \\
        \\1. First
        \\   $$
        \\   x = 1
        \\   $$
        \\   More text.
        \\
        \\$$\int_0^1 x\,dx$$
        \\
    ;
    const d = try parse(std.testing.allocator, src, .github);
    defer d.deinit();
    const b = d.blocks.items;
    try std.testing.expectEqual(@as(usize, 7), b.len);
    try std.testing.expectEqual(Kind.paragraph, b[0].kind);
    try expectText(d, 0, "Law:");
    try std.testing.expectEqual(Kind.math, b[1].kind);
    try std.testing.expectEqual(Kind.paragraph, b[2].kind);
    try std.testing.expect(std.mem.startsWith(u16, d.slice(b[2].text), &.{ 'E', 'x' }));
    try std.testing.expect(b[3].marker == .number);
    try expectText(d, 3, "First");
    try std.testing.expectEqual(Kind.math, b[4].kind);
    try std.testing.expectEqual(@as(u8, 1), b[4].depth);
    try std.testing.expectEqual(Kind.paragraph, b[5].kind);
    try expectText(d, 5, "More text.");
    try std.testing.expectEqual(Kind.math, b[6].kind);
}

test "raw LaTeX: page commands vanish, environments become raw blocks" {
    const src =
        \\Before
        \\
        \\\newpage
        \\
        \\\begin{tcolorbox}[title=Note, colback=lightgray!25]
        \\Keep decimals.
        \\\begin{tikzpicture}
        \\  \node at (0,0) {$1.20$};
        \\\end{tikzpicture}
        \\\end{tcolorbox}
        \\
        \\\begin{tikzpicture}
        \\  \draw (0,0) -- (1,1);
        \\\end{tikzpicture}
        \\
        \\$$
        \\\begin{array}{r}
        \\1.25 \\
        \\\end{array}
        \\$$
        \\
        \\```
        \\\begin{verbatim}
        \\\end{verbatim}
        \\```
        \\
        \\\begin{align}
        \\a &= b
        \\\end{align}
        \\
    ;
    const d = try parse(std.testing.allocator, src, .github);
    defer d.deinit();
    const b = d.blocks.items;
    try std.testing.expectEqual(@as(usize, 7), b.len);
    try std.testing.expectEqual(Kind.paragraph, b[0].kind); // "Before"; \newpage dropped
    // The tcolorbox is a callout box; its TikZ picture (and the $...$ in it) a placeholder.
    try std.testing.expectEqual(@as(usize, 1), d.callouts.items.len);
    try expectText(d, 1, "Keep decimals.");
    try std.testing.expectEqual(@as(u16, 1), b[1].callout);
    try std.testing.expectEqual(Kind.raw, b[2].kind);
    try std.testing.expectEqual(RawKind.tikz, b[2].raw);
    try std.testing.expectEqual(@as(u16, 1), b[2].callout);
    try std.testing.expectEqual(Kind.raw, b[3].kind); // a top-level TikZ picture
    try std.testing.expectEqual(RawKind.tikz, b[3].raw);
    try std.testing.expectEqual(@as(u16, 0), b[3].callout);
    try std.testing.expectEqual(Kind.math, b[4].kind); // \begin{array} inside $$ untouched
    try std.testing.expectEqual(Kind.code, b[5].kind); // code fences untouched
    try std.testing.expectEqual(Kind.math, b[6].kind); // math environment -> display math
}

test "callouts: GitHub alerts, Obsidian callouts, tcolorbox" {
    const src =
        \\> [!NOTE]
        \\> Useful information.
        \\
        \\> [!tip]- Custom *title*
        \\> Body text.
        \\>
        \\> - a list item
        \\
        \\> Just a quote.
        \\
        \\\begin{tcolorbox}[title=shift decimal to the right,colback=lightgray!25, colframe=darkgray, width=\textwidth]
        \\Upper part.
        \\\tcblower
        \\Lower part.
        \\\end{tcolorbox}
        \\After.
        \\
    ;
    const d = try parse(std.testing.allocator, src, .github);
    defer d.deinit();
    const b = d.blocks.items;
    const c = d.callouts.items;
    try std.testing.expectEqual(@as(usize, 3), c.len);
    try std.testing.expectEqual(CalloutKind.note, c[0].kind);
    try std.testing.expectEqual(@as(u32, 0), c[0].title.len);
    try std.testing.expectEqual(CalloutKind.tip, c[1].kind);
    try std.testing.expectEqual(@as(u32, 12), c[1].title.len); // "Custom title" (emphasis kept as text)
    try std.testing.expectEqual(CalloutKind.box, c[2].kind);
    try std.testing.expectEqualStrings("lightgray!25", c[2].back);
    try std.testing.expectEqualStrings("darkgray", c[2].frame);
    try std.testing.expectEqual(@as(u32, 26), c[2].title.len); // "shift decimal to the right"

    // NOTE body / tip body / list item / plain quote / upper / divider / lower / After
    try std.testing.expectEqual(@as(usize, 8), b.len);
    try expectText(d, 0, "Useful information.");
    try std.testing.expectEqual(@as(u16, 1), b[0].callout);
    try expectText(d, 1, "Body text.");
    try std.testing.expectEqual(@as(u16, 2), b[1].callout);
    try std.testing.expectEqual(@as(u16, 2), b[2].callout); // list inside the callout
    try std.testing.expectEqual(@as(u16, 0), b[3].callout); // an ordinary quote isn't a callout
    try std.testing.expectEqual(@as(u16, 3), b[4].callout);
    try std.testing.expectEqual(Kind.hr, b[5].kind); // \tcblower
    try std.testing.expectEqual(@as(u16, 3), b[6].callout);
    try expectText(d, 7, "After.");
    try std.testing.expectEqual(@as(u16, 0), b[7].callout);
}


test "multi-line $$ blocks are never read as Markdown (array rows starting with + or -)" {
    const src =
        \\**Example:**
        \\$$
        \\\begin{array}{r}
        \\  1.25 \\
        \\+ 2.50 \\
        \\\hline
        \\  3.75 \\
        \\\end{array}
        \\$$
        \\
        \\1. Divide:
        \\   $$
        \\   48 \times 18 = 864
        \\   $$
        \\2. Next
        \\
    ;
    const d = try parse(std.testing.allocator, src, .github);
    defer d.deinit();
    const b = d.blocks.items;
    try std.testing.expectEqual(@as(usize, 5), b.len);
    try expectText(d, 0, "Example:");
    try std.testing.expectEqual(Kind.math, b[1].kind);
    // The whole array is one formula, "+ 2.50" included.
    const f = d.slice(b[1].text);
    try std.testing.expect(std.mem.indexOf(u16, f, &.{ '+', ' ', '2', '.', '5', '0' }) != null);
    try std.testing.expect(std.mem.indexOf(u16, f, &.{ 'e', 'n', 'd', '{', 'a' }) != null);
    try std.testing.expect(b[2].marker == .number);
    try std.testing.expectEqual(Kind.math, b[3].kind);
    try std.testing.expectEqual(@as(u8, 1), b[3].depth); // stays inside the list item
    try std.testing.expect(b[4].marker == .number);
}


test "selection helpers: words, copy text, find" {
    const src =
        \\# Title
        \\
        \\Hello [web](https://x.org) world, and $x^2$ too.
        \\
        \\| a | b |
        \\|---|---|
        \\| 1 | 2 |
        \\
    ;
    const d = try parse(std.testing.allocator, src, .github);
    defer d.deinit();
    const para = d.blocks.items[1].text;

    // Double-click on "world" selects the word.
    const w = d.wordAt(para.start + 13);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("world"), d.text.items[w.start..][0..w.len]);

    // Copy everything: link arrow left out, blocks on separate lines, cells tab-separated.
    var out: std.ArrayList(u16) = .empty;
    defer out.deinit(std.testing.allocator);
    try d.copyText(std.testing.allocator, 0, @intCast(d.text.items.len), &out);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("Title\r\nHello web world, and x^2 too.\r\na\tb\r\n1\t2"), out.items);

    // Find is case-insensitive and stays inside blocks/cells.
    var hits: std.ArrayList(Span) = .empty;
    defer hits.deinit(std.testing.allocator);
    try d.findAll(std.testing.allocator, std.unicode.utf8ToUtf16LeStringLiteral("O"), &hits);
    try std.testing.expectEqual(@as(usize, 4), hits.items.len); // hellO, wOrld, tOO (two)
}


test "inline images: placeholder spans, clickable images use the outer link" {
    const d = try parse(std.testing.allocator, "Build ![ok](ok.svg) and [![badge](b.svg)](https://x.org) done.\n", .github);
    defer d.deinit();
    const imgs = d.images.items;
    try std.testing.expectEqual(@as(usize, 2), imgs.len);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("[ok]"), d.slice(imgs[0].text));
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("[badge]"), d.slice(imgs[1].text));
    // The badge's text links to the page, not to the picture file.
    const para = d.blocks.items[0];
    const link = d.linkAt(para.runs, imgs[1].text.start + 2).?;
    try std.testing.expectEqualStrings("https://x.org", d.links.items[link].target);
    try std.testing.expectEqualStrings("b.svg", d.links.items[imgs[1].src_link].target);
}


test "footnotes: numbered references, notes collected at the end" {
    const src =
        \\Euler[^e] and Gauss[^g], Euler again[^e], an inline note^[Just this.] and an unknown[^x].
        \\
        \\[^g]: Carl Friedrich Gauss.
        \\[^e]: Leonhard Euler,
        \\lazy continuation.
        \\
        \\    A second paragraph.
        \\
        \\After the definitions.
        \\
        \\```
        \\[^e] in code stays
        \\```
        \\
    ;
    const d = try parse(std.testing.allocator, src, .github);
    defer d.deinit();
    const fns = d.footnotes.items;
    try std.testing.expectEqual(@as(usize, 3), fns.len);
    try std.testing.expectEqualStrings("e", fns[0].label); // first used, so number 1
    try std.testing.expectEqualStrings("g", fns[1].label);
    try std.testing.expectEqualStrings("inline-1", fns[2].label);
    for (fns) |f| {
        try std.testing.expect(f.ref_pos != no_link);
        try std.testing.expect(f.block != no_link);
    }
    // Body: "Euler¹ and Gauss², Euler again¹, an inline note³ and an unknown[^x]."
    const body = d.slice(d.blocks.items[0].text);
    try std.testing.expect(std.mem.indexOf(u16, body, std.unicode.utf8ToUtf16LeStringLiteral("Euler\u{00B9} and Gauss\u{00B2}")) != null);
    try std.testing.expect(std.mem.indexOf(u16, body, std.unicode.utf8ToUtf16LeStringLiteral("note\u{00B3}")) != null);
    try std.testing.expect(std.mem.indexOf(u16, body, std.unicode.utf8ToUtf16LeStringLiteral("[^x]")) != null);
    try expectText(d, 1, "After the definitions.");
    try std.testing.expectEqual(Kind.code, d.blocks.items[2].kind);
    // Section: rule, then note 1 (two paragraphs), note 2, note 3; each numbered.
    try std.testing.expectEqual(Kind.hr, d.blocks.items[3].kind);
    const n1 = d.blocks.items[fns[0].block];
    try std.testing.expect(n1.marker == .number and n1.marker.number == 1);
    try std.testing.expect(std.mem.startsWith(u16, d.slice(n1.text), std.unicode.utf8ToUtf16LeStringLiteral("Leonhard Euler, lazy continuation.")));
    const n2 = d.blocks.items[fns[1].block];
    try std.testing.expect(n2.marker == .number and n2.marker.number == 2);
    try std.testing.expectEqual(fns[0].block + 2, fns[1].block); // note 1 has two paragraphs
    try std.testing.expectEqual(@as(usize, 8), d.blocks.items.len); // 3 body + hr + 2 + 1 + 1
    try expectText(d, fns[2].block, "Just this. ?"); // ? stands for the non-ASCII ↩
    const n3 = d.blocks.items[fns[2].block];
    const back = d.linkAt(n3.runs, n3.text.start + 11) orelse return error.TestExpectedLink;
    try std.testing.expectEqualStrings("#fnref-inline-1", d.links.items[back].target);
    try std.testing.expectEqual(LinkKind.footnote, d.links.items[back].kind);
}

test "footnotes: labels outlive the source buffer" {
    const gpa = std.testing.allocator;
    const src = try gpa.dupe(u8, "Text[^label].\n\n[^label]: Note.\n");
    const d = try parse(gpa, src, .github);
    defer d.deinit();
    @memset(src, 'x');
    gpa.free(src);
    try std.testing.expectEqualStrings("label", d.footnotes.items[0].label);
}

test "YAML front matter extracts math-font, css, macros, and header-includes" {
    const src =
        \\---
        \\title: Geometry Notes
        \\math-font: Latin Modern Math
        \\css: [../styles/textbook.css, "extra.css"]
        \\macros: [../macros.tex, "chapter.tex"]
        \\header-includes: |
        \\  \newcommand{\R}{\mathbb{R}}
        \\  \DeclareMathOperator{\Tr}{Tr}
        \\---
        \\# Heading
        \\
        \\Body $\R$.
    ;
    const d = try parse(std.testing.allocator, src, .github);
    defer d.deinit();
    try std.testing.expectEqualStrings("Latin Modern Math", d.meta.math_font.?);
    try std.testing.expectEqual(@as(usize, 2), d.meta.css.len);
    try std.testing.expectEqualStrings("../styles/textbook.css", d.meta.css[0]);
    try std.testing.expectEqualStrings("extra.css", d.meta.css[1]);
    try std.testing.expectEqual(@as(usize, 2), d.meta.macros.len);
    try std.testing.expectEqualStrings("../macros.tex", d.meta.macros[0]);
    try std.testing.expectEqualStrings("chapter.tex", d.meta.macros[1]);
    try std.testing.expectEqualStrings("\\newcommand{\\R}{\\mathbb{R}}\n\\DeclareMathOperator{\\Tr}{Tr}", d.meta.header_includes);
    try std.testing.expectEqual(@as(usize, 2), d.blocks.items.len);

    const src2 =
        \\---
        \\css:
        \\  - a.css
        \\  - 'b.css'
        \\macros: local-macros.tex
        \\header-includes:
        \\  - '\newcommand{\N}{\mathbb{N}}'
        \\  - '\newcommand{\Z}{\mathbb{Z}}'
        \\---
        \\Hello
    ;
    const d2 = try parse(std.testing.allocator, src2, .github);
    defer d2.deinit();
    try std.testing.expectEqual(@as(usize, 2), d2.meta.css.len);
    try std.testing.expectEqualStrings("a.css", d2.meta.css[0]);
    try std.testing.expectEqualStrings("b.css", d2.meta.css[1]);
    try std.testing.expectEqual(@as(usize, 1), d2.meta.macros.len);
    try std.testing.expectEqualStrings("local-macros.tex", d2.meta.macros[0]);
    try std.testing.expectEqualStrings("\\newcommand{\\N}{\\mathbb{N}}\n\\newcommand{\\Z}{\\mathbb{Z}}", d2.meta.header_includes);
}

fn copySliceUtf8(gpa: Allocator, d: *const Doc, sp: Span) ![]u8 {
    var units: std.ArrayList(u16) = .empty;
    defer units.deinit(gpa);
    try d.copyText(gpa, sp.start, sp.start + sp.len, &units);
    var out: std.ArrayList(u8) = .empty;
    for (units.items) |u| {
        if (u < 0x80) try out.append(gpa, @intCast(u)) else {
            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(@intCast(u), &buf) catch continue;
            try out.appendSlice(gpa, buf[0..len]);
        }
    }
    return out.toOwnedSlice(gpa);
}

test "caret navigation: graphemes, atomic math/icons, words, and blocks" {
    const src =
        \\Hi \u{1F600} [web](https://x.org) $x^2$!
        \\
        \\| c1 | c2 |
        \\|---|---|
        \\| a | b |
        \\
    ;
    _ = src;
    const real_src = "Hi \u{1F600} [web](https://x.org) $x^2$!\n\n| c1 | c2 |\n|---|---|\n| a | b |\n";
    const d = try parse(std.testing.allocator, real_src, .github);
    defer d.deinit();

    const p0 = d.firstNavPos().?;
    try std.testing.expectEqual(@as(u32, 0), p0);

    // "Hi " (0..3), emoji surrogate pair (3..5), " " (5..6), "web" (6..9), icon "\u{202F}\u{2197}" (9..11), " " (11..12), "x^2" (12..15), "!" (15..16)
    var p = p0;
    p = d.stepRight(p); // 'H' -> 'i' (1)
    p = d.stepRight(p); // 'i' -> ' ' (2)
    p = d.stepRight(p); // ' ' -> emoji (3)
    try std.testing.expectEqual(@as(u32, 3), p);
    p = d.stepRight(p); // emoji (2 UTF-16 units) -> ' ' (5)
    try std.testing.expectEqual(@as(u32, 5), p);
    p = d.stepRight(p); // -> 'w' (6)
    p = d.stepRight(p); // -> 'e' (7)
    p = d.stepRight(p); // -> 'b' (8)
    p = d.stepRight(p); // -> after "web", before icon (9)
    try std.testing.expectEqual(@as(u32, 9), p);
    p = d.stepRight(p); // skips 2-unit icon in 1 step -> ' ' (11)
    try std.testing.expectEqual(@as(u32, 11), p);
    p = d.stepRight(p); // -> start of inline math $x^2$ (12)
    try std.testing.expectEqual(@as(u32, 12), p);
    p = d.stepRight(p); // jumps over whole $x^2$ -> '!' (15)
    try std.testing.expectEqual(@as(u32, 15), p);
    p = d.stepRight(p); // -> end of block 0 (16)
    try std.testing.expectEqual(@as(u32, 16), p);
    p = d.stepRight(p); // -> start of table cell (0,0) "c1" (17)
    try std.testing.expectEqual(@as(u32, 17), p);

    // Step left reverses symmetrically.
    try std.testing.expectEqual(@as(u32, 16), d.stepLeft(17));
    try std.testing.expectEqual(@as(u32, 12), d.stepLeft(15));
    try std.testing.expectEqual(@as(u32, 9), d.stepLeft(11));
    try std.testing.expectEqual(@as(u32, 3), d.stepLeft(5));

    // Word navigation.
    try std.testing.expectEqual(@as(u32, 2), d.stepWordRight(0)); // end of "Hi"
    try std.testing.expectEqual(@as(u32, 5), d.stepWordRight(2)); // end of emoji
    try std.testing.expectEqual(@as(u32, 9), d.stepWordRight(5)); // end of "web"
    try std.testing.expectEqual(@as(u32, 15), d.stepWordRight(9)); // end of $x^2$
    try std.testing.expectEqual(@as(u32, 12), d.stepWordLeft(15)); // start of $x^2$
    try std.testing.expectEqual(@as(u32, 6), d.stepWordLeft(12)); // start of "web" (skips icon)
    try std.testing.expectEqual(@as(u32, 3), d.stepWordLeft(6)); // start of emoji
    try std.testing.expectEqual(@as(u32, 0), d.stepWordLeft(3)); // start of "Hi"

    // Block 1 (table) copy without leading CRLF.
    const row1_cell0 = d.cells.items[2].text;
    const row1_cell1 = d.cells.items[3].text;
    const row1 = try copySliceUtf8(std.testing.allocator, d, .{ .start = row1_cell0.start, .len = row1_cell1.start + row1_cell1.len - row1_cell0.start });
    defer std.testing.allocator.free(row1);
    try std.testing.expectEqualStrings("a\tb", row1);
}

test "structural expand and shrink selection: inline, sentences, lists, tables, callouts, sections" {
    const gpa = std.testing.allocator;
    const src =
        \\# Top Section
        \\
        \\Intro paragraph.
        \\
        \\## Subsection
        \\
        \\Run `zig build` at v1.2.3 (e.g. fast)! Visit [the **great** docs](https://ziglang.org) or say "hello world" to Dr. Smith.
        \\
        \\```zig
        \\const a = "alpha";
        \\const b = 2;
        \\```
        \\
        \\- item one
        \\- item two
        \\  - sub A
        \\  - sub B
        \\- item three
        \\
        \\| Col1 | Col2 |
        \\|---|---|
        \\| v1 | v2 |
        \\| v3 | v4 |
        \\
        \\> [!NOTE] Box
        \\> First line.
        \\>
        \\> Second line.
        \\
        \\## Next Section
        \\
        \\Tail.
        \\
    ;
    const d = try parse(gpa, src, .github);
    defer d.deinit();

    // 1. Inside inline bold inside link: "great" -> "the great docs" -> sentence -> paragraph -> section -> top section -> doc
    const p_sub = d.blocks.items[3].text;
    const great_off = std.mem.indexOf(u16, d.slice(p_sub), std.unicode.utf8ToUtf16LeStringLiteral("great")).?;
    var pos: u32 = p_sub.start + @as(u32, @intCast(great_off)) + 2;

    var stack: ExpandStack = .{};
    var cur: SelRange = .{ .a = pos, .b = pos, .caret = true };
    var labels: std.ArrayList([]u8) = .empty;
    defer {
        for (labels.items) |s| gpa.free(s);
        labels.deinit(gpa);
    }

    while (d.expandSelection(cur.lo(), cur.hi())) |next| {
        stack.push(cur);
        cur = .{ .a = next.start, .b = next.start + next.len, .caret = cur.caret };
        try labels.append(gpa, try copySliceUtf8(gpa, d, next));
    }

    const expected = [_][]const u8{
        "great",
        "the great docs",
        "Visit the great docs or say \"hello world\" to Dr. Smith.",
        "Run zig build at v1.2.3 (e.g. fast)! Visit the great docs or say \"hello world\" to Dr. Smith.",
        "Subsection\r\nRun zig build at v1.2.3 (e.g. fast)! Visit the great docs or say \"hello world\" to Dr. Smith.\r\nconst a = \"alpha\";\nconst b = 2;\r\nitem one\r\nitem two\r\nsub A\r\nsub B\r\nitem three\r\nCol1\tCol2\r\nv1\tv2\r\nv3\tv4\r\nFirst line.\r\nSecond line.",
        "Top Section\r\nIntro paragraph.\r\nSubsection\r\nRun zig build at v1.2.3 (e.g. fast)! Visit the great docs or say \"hello world\" to Dr. Smith.\r\nconst a = \"alpha\";\nconst b = 2;\r\nitem one\r\nitem two\r\nsub A\r\nsub B\r\nitem three\r\nCol1\tCol2\r\nv1\tv2\r\nv3\tv4\r\nFirst line.\r\nSecond line.\r\nNext Section\r\nTail.",
    };
    try std.testing.expectEqual(expected.len, labels.items.len);
    for (expected, labels.items) |want, got| {
        try std.testing.expectEqualStrings(want, got);
    }

    // Shrink back step-by-step all the way to original caret.
    var i: usize = expected.len;
    while (i > 0) {
        i -= 1;
        const popped = stack.pop().?;
        cur = popped;
        if (i > 0) {
            const txt = try copySliceUtf8(gpa, d, .{ .start = cur.lo(), .len = cur.hi() - cur.lo() });
            defer gpa.free(txt);
            try std.testing.expectEqualStrings(expected[i - 1], txt);
        }
    }
    try std.testing.expectEqual(pos, cur.a);
    try std.testing.expectEqual(pos, cur.b);
    try std.testing.expect(cur.caret);
    try std.testing.expect(stack.pop() == null);

    // 2. Quoted text inside prose: "hello world" -> `"hello world"` -> sentence
    const hello_off = std.mem.indexOf(u16, d.slice(p_sub), std.unicode.utf8ToUtf16LeStringLiteral("hello")).?;
    pos = p_sub.start + @as(u32, @intCast(hello_off)) + 1;
    const q1 = d.expandSelection(pos, pos).?;
    const q2 = d.expandSelection(q1.start, q1.start + q1.len).?;
    const q3 = d.expandSelection(q2.start, q2.start + q2.len).?;
    const q4 = d.expandSelection(q3.start, q3.start + q3.len).?;
    const s_q1 = try copySliceUtf8(gpa, d, q1);
    defer gpa.free(s_q1);
    const s_q2 = try copySliceUtf8(gpa, d, q2);
    defer gpa.free(s_q2);
    const s_q3 = try copySliceUtf8(gpa, d, q3);
    defer gpa.free(s_q3);
    const s_q4 = try copySliceUtf8(gpa, d, q4);
    defer gpa.free(s_q4);
    try std.testing.expectEqualStrings("hello", s_q1);
    try std.testing.expectEqualStrings("hello world", s_q2);
    try std.testing.expectEqualStrings("\"hello world\"", s_q3);
    try std.testing.expectEqualStrings("Visit the great docs or say \"hello world\" to Dr. Smith.", s_q4);

    // 3. Code block: word -> quoted string -> line -> code block
    const code_blk = d.blocks.items[4];
    const alpha_off = std.mem.indexOf(u16, d.slice(code_blk.text), std.unicode.utf8ToUtf16LeStringLiteral("alpha")).?;
    pos = code_blk.text.start + @as(u32, @intCast(alpha_off)) + 1;
    const c1 = d.expandSelection(pos, pos).?;
    const c2 = d.expandSelection(c1.start, c1.start + c1.len).?;
    const c3 = d.expandSelection(c2.start, c2.start + c2.len).?;
    const c4 = d.expandSelection(c3.start, c3.start + c3.len).?;
    const s_c1 = try copySliceUtf8(gpa, d, c1);
    defer gpa.free(s_c1);
    const s_c2 = try copySliceUtf8(gpa, d, c2);
    defer gpa.free(s_c2);
    const s_c3 = try copySliceUtf8(gpa, d, c3);
    defer gpa.free(s_c3);
    const s_c4 = try copySliceUtf8(gpa, d, c4);
    defer gpa.free(s_c4);
    try std.testing.expectEqualStrings("alpha", s_c1);
    try std.testing.expectEqualStrings("\"alpha\"", s_c2);
    try std.testing.expectEqualStrings("const a = \"alpha\";", s_c3);
    try std.testing.expectEqualStrings("const a = \"alpha\";\nconst b = 2;", s_c4);

    // 4. Nested list: "sub" -> "sub A" (block) -> sub-list ("sub A\r\nsub B") -> outer item ("item two\r\nsub A\r\nsub B") -> whole list
    const sub_blk = d.blocks.items[7];
    pos = sub_blk.text.start + 1;
    const l1 = d.expandSelection(pos, pos).?;
    const l2 = d.expandSelection(l1.start, l1.start + l1.len).?;
    const l3 = d.expandSelection(l2.start, l2.start + l2.len).?;
    const l4 = d.expandSelection(l3.start, l3.start + l3.len).?;
    const l5 = d.expandSelection(l4.start, l4.start + l4.len).?;
    const s_l2 = try copySliceUtf8(gpa, d, l2);
    defer gpa.free(s_l2);
    const s_l3 = try copySliceUtf8(gpa, d, l3);
    defer gpa.free(s_l3);
    const s_l4 = try copySliceUtf8(gpa, d, l4);
    defer gpa.free(s_l4);
    const s_l5 = try copySliceUtf8(gpa, d, l5);
    defer gpa.free(s_l5);
    try std.testing.expectEqualStrings("sub A", s_l2);
    try std.testing.expectEqualStrings("sub A\r\nsub B", s_l3);
    try std.testing.expectEqualStrings("item two\r\nsub A\r\nsub B", s_l4);
    try std.testing.expectEqualStrings("item one\r\nitem two\r\nsub A\r\nsub B\r\nitem three", s_l5);

    // 5. Table: cell "v1" -> row "v1\tv2" -> whole table
    const tbl_blk = d.blocks.items[10];
    const v1_cell = d.cellsOf(tbl_blk.cells)[2];
    pos = v1_cell.text.start + 1;
    const t1 = d.expandSelection(pos, pos).?; // "v1" (word == cell)
    const t2 = d.expandSelection(t1.start, t1.start + t1.len).?; // row "v1\tv2"
    const t3 = d.expandSelection(t2.start, t2.start + t2.len).?; // whole table
    const s_t1 = try copySliceUtf8(gpa, d, t1);
    defer gpa.free(s_t1);
    const s_t2 = try copySliceUtf8(gpa, d, t2);
    defer gpa.free(s_t2);
    const s_t3 = try copySliceUtf8(gpa, d, t3);
    defer gpa.free(s_t3);
    try std.testing.expectEqualStrings("v1", s_t1);
    try std.testing.expectEqualStrings("v1\tv2", s_t2);
    try std.testing.expectEqualStrings("Col1\tCol2\r\nv1\tv2\r\nv3\tv4", s_t3);

    // 6. Callout box container: "First" -> "First line." -> callout ("First line.\r\nSecond line.")
    const callout_p = d.blocks.items[11];
    pos = callout_p.text.start + 1;
    const b1 = d.expandSelection(pos, pos).?;
    const b2 = d.expandSelection(b1.start, b1.start + b1.len).?;
    const b3 = d.expandSelection(b2.start, b2.start + b2.len).?;
    const s_b2 = try copySliceUtf8(gpa, d, b2);
    defer gpa.free(s_b2);
    const s_b3 = try copySliceUtf8(gpa, d, b3);
    defer gpa.free(s_b3);
    try std.testing.expectEqualStrings("First line.", s_b2);
    try std.testing.expectEqualStrings("First line.\r\nSecond line.", s_b3);
}

test "sentence splitting ignores dots inside inline code, decimals, and ellipses" {
    const gpa = std.testing.allocator;
    const src = "Run `a. b` now. Wait... really? Value is 3.14 today.";
    const d = try parse(gpa, src, .github);
    defer d.deinit();
    const p = d.blocks.items[0].text;

    // Inside `a. b` -> "a" -> "a. b" -> "Run a. b now."
    const pos1 = p.start + 4; // 'a'
    const s1 = d.expandSelection(pos1, pos1).?;
    const s2 = d.expandSelection(s1.start, s1.start + s1.len).?;
    const s3 = d.expandSelection(s2.start, s2.start + s2.len).?;
    const t2 = try copySliceUtf8(gpa, d, s2);
    defer gpa.free(t2);
    const t3 = try copySliceUtf8(gpa, d, s3);
    defer gpa.free(t3);
    try std.testing.expectEqualStrings("a. b", t2);
    try std.testing.expectEqualStrings("Run a. b now.", t3);

    // Ellipsis followed by lowercase stays one sentence: "Wait... really?"
    const r_off = std.mem.indexOf(u16, d.slice(p), std.unicode.utf8ToUtf16LeStringLiteral("really")).?;
    const pos2 = p.start + @as(u32, @intCast(r_off)) + 1;
    const e1 = d.expandSelection(pos2, pos2).?;
    const e2 = d.expandSelection(e1.start, e1.start + e1.len).?;
    const te2 = try copySliceUtf8(gpa, d, e2);
    defer gpa.free(te2);
    try std.testing.expectEqualStrings("Wait... really?", te2);
}

test "section to whole-document expansion when document has preamble before first heading" {
    const gpa = std.testing.allocator;
    const src =
        \\Preamble text.
        \\
        \\# Heading One
        \\
        \\Body one.
        \\
        \\# Heading Two
        \\
        \\Body two.
        \\
    ;
    const d = try parse(gpa, src, .github);
    defer d.deinit();

    const b_body1 = d.blocks.items[2].text; // "Body one."
    const pos = b_body1.start + 1;
    const s1 = d.expandSelection(pos, pos).?; // "Body"
    const s2 = d.expandSelection(s1.start, s1.start + s1.len).?; // "Body one."
    const s3 = d.expandSelection(s2.start, s2.start + s2.len).?; // Heading One section
    const s4 = d.expandSelection(s3.start, s3.start + s3.len).?; // Whole document
    try std.testing.expect(d.expandSelection(s4.start, s4.start + s4.len) == null);

    const sec_txt = try copySliceUtf8(gpa, d, s3);
    defer gpa.free(sec_txt);
    const doc_txt = try copySliceUtf8(gpa, d, s4);
    defer gpa.free(doc_txt);
    try std.testing.expectEqualStrings("Heading One\r\nBody one.", sec_txt);
    try std.testing.expectEqualStrings("Preamble text.\r\nHeading One\r\nBody one.\r\nHeading Two\r\nBody two.", doc_txt);
}

test "task list markers store exact UTF-8 mark_offset and taskBlockAt resolves items" {
    const gpa = std.testing.allocator;
    const src =
        "Intro paragraph.\r\n\r\n" ++
        "- [ ] First task\r\n\r\n" ++
        "  Second paragraph in first task.\r\n\r\n" ++
        "  - Plain nested bullet\r\n\r\n" ++
        "  - [X] Nested task\r\n\r\n" ++
        "> - [x] Blockquoted task\r\n";

    const d = try parse(gpa, src, .github);
    defer d.deinit();

    // blocks: 0=Intro, 1=First task p1, 2=First task p2, 3=Plain nested bullet, 4=Nested task, 5=Blockquoted task
    try std.testing.expectEqual(@as(usize, 6), d.blocks.items.len);

    // Intro is not a task item.
    try std.testing.expect(d.blocks.items[0].marker == .none);
    try std.testing.expectEqual(@as(?usize, null), d.taskBlockAt(d.blocks.items[0].text.start));

    // Block 1: "- [ ] First task"
    const m1 = d.blocks.items[1].marker.task;
    try std.testing.expect(!m1.checked);
    try std.testing.expectEqualStrings("[ ]", src[m1.mark_offset - 1 .. m1.mark_offset + 2]);
    try std.testing.expectEqual(@as(?usize, 1), d.taskBlockAt(d.blocks.items[1].text.start));

    // Block 2: Second paragraph inside the first task item still resolves to block 1.
    try std.testing.expect(d.blocks.items[2].marker == .none);
    try std.testing.expectEqual(@as(?usize, 1), d.taskBlockAt(d.blocks.items[2].text.start + 3));

    // Block 3: Plain nested bullet inside the first task item does NOT toggle outer task.
    try std.testing.expect(d.blocks.items[3].marker == .bullet);
    try std.testing.expectEqual(@as(?usize, null), d.taskBlockAt(d.blocks.items[3].text.start));

    // Block 4: "- [X] Nested task"
    const m4 = d.blocks.items[4].marker.task;
    try std.testing.expect(m4.checked);
    try std.testing.expectEqualStrings("[X]", src[m4.mark_offset - 1 .. m4.mark_offset + 2]);
    try std.testing.expectEqual(@as(?usize, 4), d.taskBlockAt(d.blocks.items[4].text.start));

    // Block 5: "> - [x] Blockquoted task"
    const m5 = d.blocks.items[5].marker.task;
    try std.testing.expect(m5.checked);
    try std.testing.expectEqualStrings("[x]", src[m5.mark_offset - 1 .. m5.mark_offset + 2]);
    try std.testing.expectEqual(@as(?usize, 5), d.taskBlockAt(d.blocks.items[5].text.start));
}

test "resolveMatchAtSourceOffset jumps to the exact occurrence in repeated blocks" {
    const gpa = std.testing.allocator;
    const src =
        "# Title\n\n" ++
        "First **target** alpha.\n\n" ++
        "Second paragraph with **target** beta and another target gamma.\n\n" ++
        "| Col |\n|---|\n| cell target delta |\n";
    const d = try parse(gpa, src, .github);
    defer d.deinit();

    const q = std.unicode.utf8ToUtf16LeStringLiteral("target");
    const off_second_first = std.mem.indexOf(u8, src, "target** beta").?;
    const off_second_second = std.mem.indexOf(u8, src, "target gamma").?;
    const off_cell = std.mem.indexOf(u8, src, "target delta").?;

    const j1 = d.resolveMatchAtSourceOffset(gpa, @intCast(off_second_first), q, std.unicode.utf8ToUtf16LeStringLiteral("paragraph with **"), std.unicode.utf8ToUtf16LeStringLiteral("** beta"));
    try std.testing.expectEqual(@as(?usize, 2), j1.block);
    const s1 = d.slice(j1.span.?);
    try std.testing.expectEqual(@as(usize, 6), s1.len);

    const j2 = d.resolveMatchAtSourceOffset(gpa, @intCast(off_second_second), q, std.unicode.utf8ToUtf16LeStringLiteral("and another "), std.unicode.utf8ToUtf16LeStringLiteral(" gamma."));
    try std.testing.expectEqual(@as(?usize, 2), j2.block);
    try std.testing.expect(j2.span.?.start > j1.span.?.start);

    const j3 = d.resolveMatchAtSourceOffset(gpa, @intCast(off_cell), q, std.unicode.utf8ToUtf16LeStringLiteral("cell "), std.unicode.utf8ToUtf16LeStringLiteral(" delta"));
    try std.testing.expectEqual(@as(?usize, 3), j3.block);
    try std.testing.expect(j3.span.?.start > j2.span.?.start);
}

test "empty top-left table cell at document start separates cleanly from cell 1" {
    const gpa = std.testing.allocator;
    const d = try parse(gpa, "| | Metric A | Metric B |\n|---|---|---|\n| row1 | 1 | 2 |\n", .github);
    defer d.deinit();
    const cells = d.cellsOf(d.blocks.items[0].cells);
    try std.testing.expect(cells.len >= 3);
    try std.testing.expectEqual(@as(u32, 0), cells[0].text.len);
    try std.testing.expect(cells[1].text.start > cells[0].text.start);
    // Stepping right from offset 0 advances into cell 1 rather than staying trapped at 0.
    const next = d.stepRight(cells[0].text.start);
    try std.testing.expectEqual(cells[1].text.start, next);
}

test "math source origins, header-includes line map, and markdown diagnostic block jump" {
    const gpa = std.testing.allocator;
    const src =
        "---\n" ++ // line 1
        "title: Demo\n" ++ // line 2
        "header-includes: |\n" ++ // line 3
        "  \\newcommand{\\A}{a}\n" ++ // line 4
        "  \\newcommand{\\B}{b}\n" ++ // line 5
        "---\n" ++ // line 6
        "\n" ++ // line 7
        "Inline $\\frac{1}{$` and $a}b$ with [^missing].\n" ++ // line 8
        "\n" ++ // line 9
        "$$\\frac{1}{2}}$$\n" ++ // line 10
        "\n" ++ // line 11
        "> ```math\n" ++ // line 12
        "> a + b\n" ++ // line 13
        "> \\frac{1}{\n" ++ // line 14
        "> ```\n"; // line 15
    const d = try parse(gpa, src, .github);
    defer d.deinit();

    // Front-matter header-includes lines map to exact Markdown line numbers (4 and 5).
    try std.testing.expectEqual(@as(usize, 2), d.meta.header_includes_lines.len);
    try std.testing.expectEqual(@as(u32, 4), d.meta.header_includes_lines[0]);
    try std.testing.expectEqual(@as(u32, 5), d.meta.header_includes_lines[1]);

    // Undefined footnote diagnostic records line 8 and points to block 0 so Go to works.
    try std.testing.expectEqual(@as(usize, 1), d.diagnostics.items.len);
    try std.testing.expectEqual(@as(u32, 8), d.diagnostics.items[0].line);
    try std.testing.expectEqual(@as(?u32, 0), d.diagnostics.items[0].block);

    // Inline math runs on line 8 record exact content start columns (after '$').
    const p0_runs = d.runsOf(d.blocks.items[0].runs);
    var math_runs: [2]Run = undefined;
    var mr_n: usize = 0;
    for (p0_runs) |r| if (r.style.math) {
        math_runs[mr_n] = r;
        mr_n += 1;
    };
    try std.testing.expectEqual(@as(usize, 2), mr_n);
    const o0 = d.mathOriginAt(math_runs[0].start);
    try std.testing.expectEqual(@as(usize, 1), o0.len);
    try std.testing.expectEqual(@as(u32, 8), o0[0].line);
    try std.testing.expectEqual(@as(u32, 9), o0[0].column); // "Inline $" = 8 chars -> '\' at col 9
    const o1 = d.mathOriginAt(math_runs[1].start);
    try std.testing.expectEqual(@as(usize, 1), o1.len);
    try std.testing.expectEqual(@as(u32, 8), o1[0].line);
    try std.testing.expectEqual(@as(u32, 26), o1[0].column); // "Inline $\frac{1}{$` and $" = 25 chars -> 'a' at col 26

    // Split display math on line 10 records col 3 (after "$$").
    const b1 = d.blocks.items[1];
    try std.testing.expectEqual(Kind.math, b1.kind);
    const o_disp = d.mathOriginAt(b1.text.start);
    try std.testing.expectEqual(@as(usize, 1), o_disp.len);
    try std.testing.expectEqual(@as(u32, 10), o_disp[0].line);
    try std.testing.expectEqual(@as(u32, 3), o_disp[0].column);

    // Fenced math inside a blockquote records exact (line, col) for each content line (13:3 and 14:3).
    const b2 = d.blocks.items[2];
    try std.testing.expectEqual(Kind.math, b2.kind);
    const o_fence = d.mathOriginAt(b2.text.start);
    try std.testing.expectEqual(@as(usize, 2), o_fence.len);
    try std.testing.expectEqual(@as(u32, 13), o_fence[0].line);
    try std.testing.expectEqual(@as(u32, 3), o_fence[0].column);
    try std.testing.expectEqual(@as(u32, 14), o_fence[1].line);
    try std.testing.expectEqual(@as(u32, 3), o_fence[1].column);
}
