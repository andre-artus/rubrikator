//! Layout (block positions + DirectWrite text layouts) and painting.
//! All coordinates are DIPs; y is in document space (scroll applied at paint).

const std = @import("std");
const d2d = @import("d2d.zig");
const theme = @import("theme.zig");
const dm = @import("doc.zig");
const images = @import("images.zig");
const math = @import("math.zig");
const callout = @import("callout.zig");
const stylem = @import("style.zig");
const warnings = @import("warnings.zig");
const w32 = @import("win32.zig");
const L = std.unicode.utf8ToUtf16LeStringLiteral;

const TextLayout = d2d.TextLayout;
const TextFormat = d2d.TextFormat;
const Ink = theme.Ink;

/// Fonts (device-independent) and brushes (bound to the render target).
pub const Res = struct {
    dw: *d2d.DWriteFactory,
    mono: [*:0]const u16,
    zoom: f32 = 1,
    style: stylem.Computed = .{},
    body_font_buf: [128]u16 = undefined,
    body_font: [*:0]const u16 = theme.body_font,
    head_font_buf: [128]u16 = undefined,
    head_font: [*:0]const u16 = theme.body_font,
    code_font_buf: [128]u16 = undefined,
    code_font_custom: bool = false,
    missing_fonts: [3]?[]const u8 = @splat(null),
    body: ?*TextFormat = null,
    marker: ?*TextFormat = null,
    code: ?*TextFormat = null,
    math: ?*TextFormat = null,
    heads: [6]?*TextFormat = @splat(null),
    /// Like `body`, but proportional line spacing so lines with tall inline formulas grow.
    body_math: ?*TextFormat = null,
    brushes: [std.enums.values(Ink).len]?*d2d.SolidColorBrush = @splat(null),
    scratch: ?*d2d.SolidColorBrush = null, // recoloured freely (formulas, checkbox hover halo)
    check_stroke: ?*d2d.StrokeStyle = null,
    check_path: ?*d2d.PathGeometry = null,
    palette: *const theme.Palette = &theme.light,

    pub fn size(r: *const Res) f32 {
        return r.style.body_size * r.zoom;
    }
    pub fn codeSize(r: *const Res) f32 {
        return r.size() * r.style.code_scale;
    }
    pub fn monoFont(r: *const Res) [*:0]const u16 {
        return if (r.code_font_custom) @ptrCast(&r.code_font_buf) else r.mono;
    }
    pub fn brush(r: *const Res, ink: Ink) *d2d.SolidColorBrush {
        return r.brushes[@intFromEnum(ink)].?;
    }

    /// Applies document CSS styling: resolves requested font families against installed
    /// Windows fonts (recording any missing-font fallbacks) and rebuilds text formats.
    pub fn setStyle(r: *Res, st: stylem.Computed) void {
        r.style = st;
        r.missing_fonts = @splat(null);
        r.body_font = r.resolveFontList(st.body_fonts, &r.body_font_buf, theme.body_font, &r.missing_fonts[0]);
        r.head_font = if (st.heading_fonts.len > 0)
            r.resolveFontList(st.heading_fonts, &r.head_font_buf, r.body_font, &r.missing_fonts[1])
        else
            r.body_font;
        if (st.code_fonts.len > 0) {
            const picked = r.resolveFontList(st.code_fonts, &r.code_font_buf, r.mono, &r.missing_fonts[2]);
            r.code_font_custom = picked == @as([*:0]const u16, @ptrCast(&r.code_font_buf));
        } else {
            r.code_font_custom = false;
        }
        r.buildFormats();
    }

    pub fn collectWarnings(r: *const Res, out: *warnings.List) void {
        const roles = [_][]const u8{ "body", "heading", "code" };
        for (r.missing_fonts, roles) |mf, role| {
            const name = mf orelse continue;
            var msg: [192]u8 = undefined;
            const s = std.fmt.bufPrint(&msg, "CSS {s} font '{s}' is not installed", .{ role, name }) catch continue;
            out.add(.{
                .source = .css,
                .kind = .missing_font,
                .origin = "stylesheet",
                .message = s,
                .fallback = "using default font",
            });
        }
    }

    fn resolveFontList(r: *const Res, families: []const []const u8, buf: *[128]u16, fallback: [*:0]const u16, missing_out: *?[]const u8) [*:0]const u16 {
        if (families.len == 0) return fallback;
        var first_non_generic: ?[]const u8 = null;
        for (families) |raw| {
            const mapped = mapGenericFont(raw);
            if (mapped == null and first_non_generic == null) first_non_generic = raw;
            const candidate = mapped orelse raw;
            if (utf8ToBuf16(candidate, buf)) |wname| {
                if (r.dw.hasFamily(wname)) return wname;
            }
        }
        if (first_non_generic) |name| missing_out.* = name;
        return fallback;
    }

    fn format(r: *Res, family: [*:0]const u16, weight: u32, sz: f32, line: f32) ?*TextFormat {
        const f = r.dw.createTextFormat(family, weight, d2d.FONT_STYLE_NORMAL, sz) orelse return null;
        f.setLineSpacing(sz * line, sz * line * 0.8);
        return f;
    }

    pub fn buildFormats(r: *Res) void {
        r.releaseFormats();
        const s = r.size();
        const lh = r.style.line_height;
        r.body = r.format(r.body_font, d2d.FONT_WEIGHT_NORMAL, s, lh);
        r.marker = r.format(r.body_font, d2d.FONT_WEIGHT_NORMAL, s, lh);
        if (r.marker) |m| m.setAlignment(d2d.TEXT_ALIGNMENT_TRAILING);
        const cs = r.codeSize();
        r.code = r.format(r.monoFont(), d2d.FONT_WEIGHT_NORMAL, cs, 1.45);
        if (r.code) |c| c.setTabStop(cs * 0.6 * 4);
        r.math = r.format(theme.math_font, d2d.FONT_WEIGHT_NORMAL, s * 1.15, 1.45);
        if (r.math) |m| m.setAlignment(d2d.TEXT_ALIGNMENT_CENTER);
        r.body_math = r.dw.createTextFormat(r.body_font, d2d.FONT_WEIGHT_NORMAL, d2d.FONT_STYLE_NORMAL, s);
        if (r.body_math) |bm| {
            // Same line height as `body` for ordinary lines (Segoe UI's natural line is 1.33 em).
            if (!bm.setProportionalSpacing(lh / 1.3301)) bm.setLineSpacing(s * lh, s * lh * 0.8);
        }
        for (&r.heads, r.style.heading_scale, r.style.heading_weight) |*h, scale, weight| {
            h.* = r.format(r.head_font, weight, s * scale, 1.25);
        }
    }
    pub fn releaseFormats(r: *Res) void {
        for ([_]*?*TextFormat{ &r.body, &r.marker, &r.code, &r.math, &r.body_math }) |p| {
            if (p.*) |f| d2d.release(f);
            p.* = null;
        }
        for (&r.heads) |*h| {
            if (h.*) |f| d2d.release(f);
            h.* = null;
        }
    }

    pub fn createBrushes(r: *Res, rt: *d2d.RenderTarget, pal: *const theme.Palette) void {
        r.releaseBrushes();
        for (std.enums.values(Ink), 0..) |ink, i| r.brushes[i] = rt.createBrush(pal.get(ink));
        r.scratch = rt.createBrush(pal.get(.text));
        if (rt.getFactory()) |fac| {
            defer d2d.release(fac);
            r.check_stroke = fac.createRoundStrokeStyle();
            r.check_path = createCheckPath(fac);
        }
        r.palette = pal;
    }
    /// Theme switch: recolour in place, so existing layouts stay valid.
    pub fn setPalette(r: *Res, pal: *const theme.Palette) void {
        for (std.enums.values(Ink), 0..) |ink, i| if (r.brushes[i]) |b| b.setColor(pal.get(ink));
        r.palette = pal;
    }
    pub fn releaseBrushes(r: *Res) void {
        if (r.check_path) |p| d2d.release(p);
        if (r.check_stroke) |s| d2d.release(s);
        r.check_path = null;
        r.check_stroke = null;
        if (r.scratch) |b| d2d.release(b);
        r.scratch = null;
        for (&r.brushes) |*b| {
            if (b.*) |x| d2d.release(x);
            b.* = null;
        }
    }
};

fn mapGenericFont(name: []const u8) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(name, "serif") or std.ascii.eqlIgnoreCase(name, "ui-serif")) return "Georgia";
    if (std.ascii.eqlIgnoreCase(name, "sans-serif") or std.ascii.eqlIgnoreCase(name, "ui-sans-serif") or std.ascii.eqlIgnoreCase(name, "system-ui")) return "Segoe UI";
    if (std.ascii.eqlIgnoreCase(name, "monospace") or std.ascii.eqlIgnoreCase(name, "ui-monospace")) return "Consolas";
    return null;
}

fn utf8ToBuf16(s: []const u8, buf: *[128]u16) ?[*:0]const u16 {
    var out_len: usize = 0;
    var it = std.unicode.Utf8View.init(s) catch return null;
    var cps = it.iterator();
    while (cps.nextCodepoint()) |cp| {
        if (cp >= 0x10000 or out_len + 1 >= buf.len) return null;
        buf[out_len] = @intCast(cp);
        out_len += 1;
    }
    if (out_len == 0) return null;
    buf[out_len] = 0;
    return @ptrCast(buf);
}

const Table = struct {
    col_x: []f32, // ncols + 1 offsets
    row_y: []f32, // nrows + 1 offsets
    cells: []?*TextLayout, // parallel to the doc's cells
};

/// One image in an image block, positioned relative to its block.
const ImgBox = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    img: u32, // index into doc.images
    alt: ?*TextLayout = null, // fallback text when the image can't be shown
};

const Item = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
    tx: f32 = 0, // text origin
    ty: f32 = 0,
    text: ?*TextLayout = null,
    marker: ?*TextLayout = null,
    table: ?*Table = null,
    boxes: []ImgBox = &.{},
    formula: ?*math.Formula = null, // display math block
    marker_dy: f32 = 0, // list marker offset (see markerShift)
    marker_dx: f32 = 0, // markers wider than the indent ("10.") start further left
    fx: f32 = 0, // formula top-left
    fy: f32 = 0,
    live: bool = false, // holds its layouts (text, marker, table, image boxes)
    measured: bool = false, // `h` is exact, not an estimate (or will be once `pending_h` is committed)
    pending_h: f32 = 0, // measured in the background, applied at the next `realize`
    // Horizontal scrolling, for code, tables and formulas wider than the column:
    sw: f32 = 0, // how far the content can scroll (0: it fits)
    sx: f32 = 0, // how far it is scrolled
};

/// Horizontal scrollbar of a wide block: drawn along its bottom edge.
const bar_h: f32 = 4;
const bar_room: f32 = 12; // extra space under a scrolling table or formula for the bar

pub const HBar = struct {
    track: d2d.RectF,
    thumb: d2d.RectF,
    floating: bool = false, // pinned to the bottom of the view: the block's bottom is below it
};

/// The scrollbar of a block that scrolls sideways. While the block's bottom edge is below the
/// view (`view_bottom`, document coordinates) the bar floats at the bottom of the view instead,
/// so a tall wide block can be scrolled without first going to its end.
pub fn hbar(it: Item, view_bottom: f32) ?HBar {
    if (it.sw <= 0) return null;
    const left = it.x + 6;
    const right = it.x + it.w - 6;
    const home = it.y + it.h - 4 - bar_h;
    const pinned = view_bottom - 6 - bar_h;
    // Float only once enough of the block shows for the bar not to hang below its top.
    const floating = pinned < home and pinned > it.y + 2 * bar_room;
    const y = if (floating) pinned else home;
    const tw = right - left;
    const thumb_w = @max(24, tw * it.w / (it.w + it.sw));
    const tx = left + (tw - thumb_w) * it.sx / it.sw;
    return .{
        .track = .{ .left = left, .top = y, .right = right, .bottom = y + bar_h },
        .thumb = .{ .left = tx, .top = y, .right = tx + thumb_w, .bottom = y + bar_h },
        .floating = floating,
    };
}

/// A place in the document: a block and how far its top is below the top of the view.
pub const Place = struct { block: usize, off: f32 };

/// A run of consecutive blocks inside one callout box.
const BoxRun = struct { first: u32, last: u32 };

/// Average character widths, measured once per build, for estimating block heights.
const Est = struct { cw: f32 = 7, mono_cw: f32 = 8 };

const no_dirty = std.math.maxInt(usize);
/// Documents with less text than this are measured in full when built (exact scrollbar
/// from the start); larger ones are measured around the viewport and in the background.
const eager_chars = 30_000;
/// Most blocks that keep their layouts in a lazy view; the farthest ones are released.
const live_cap = 1500;

/// Text to highlight while painting: the selection, active caret, and find matches (positions in doc.text).
pub const Highlights = struct {
    sel_a: u32 = 0, // selection [sel_a, sel_b)
    sel_b: u32 = 0,
    caret: ?u32 = null, // active caret position in doc.text
    dpi: f32 = 96,
    matches: []const dm.Span = &.{}, // sorted
    current: ?usize = null, // index into matches
};

pub const View = struct {
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    items: []Item = &.{},
    boxes: []callout.Box = &.{}, // callout boxes, in document order
    runs: []BoxRun = &.{}, // the blocks each box wraps (parallel to `boxes`)
    height: f32 = 0,
    left: f32 = 0,
    content_w: f32 = 0,
    top: f32 = 0,
    est: Est = .{},
    lazy: bool = false,
    live: std.ArrayList(u32) = .empty, // items holding layouts
    pending: std.ArrayList(u32) = .empty, // items measured in the background, not yet applied
    dirty_from: usize = no_dirty, // first item whose height changed since the last `position`
    idle_next: usize = 0, // next item for background measuring
    gc_pending: bool = false, // free unused formulas once the first screen is laid out
    bar_hover: ?usize = null, // block whose scrollbar is under the mouse (drawn brighter)
    checkbox_hover: ?usize = null, // block whose task checkbox is under the mouse
    // The visible part of the document (document coordinates), as of the last `realize`:
    // where sticky table headers and floating scrollbars go.
    view_top: f32 = 0,
    view_bottom: f32 = std.math.floatMax(f32),

    pub fn release(v: *View) void {
        for (v.live.items) |i| v.releaseItem(&v.items[i]);
        for (v.boxes) |bx| if (bx.title) |t| d2d.release(t);
        v.boxes = &.{};
        v.runs = &.{};
        v.items = &.{};
        v.live = .empty;
        v.pending = .empty;
        v.dirty_from = no_dirty;
        v.idle_next = 0;
        v.bar_hover = null;
        v.checkbox_hover = null;
        v.height = 0;
        _ = v.arena.reset(.retain_capacity);
    }

    fn releaseItem(v: *View, it: *Item) void {
        _ = v;
        if (it.text) |t| d2d.release(t);
        if (it.marker) |m| d2d.release(m);
        if (it.table) |t| for (t.cells) |c| if (c) |l| d2d.release(l);
        for (it.boxes) |bx| if (bx.alt) |l| d2d.release(l);
        it.text = null;
        it.marker = null;
        it.table = null;
        it.boxes = &.{};
        it.formula = null;
        it.live = false;
    }

    /// Sets up the layout for a width: block positions from estimated heights, exact ones for
    /// small documents. `realize` lays out what's on screen. `top`: space reserved above the
    /// document (e.g. for the warning bar).
    pub fn build(v: *View, res: *Res, doc: *const dm.Doc, imgs: *const images.Store, width: f32, top: f32) void {
        v.release();
        math.beginBuild();
        const a = v.arena.allocator();
        const blocks = doc.blocks.items;
        v.items = a.alloc(Item, blocks.len) catch return;
        @memset(v.items, .{});
        v.top = top;
        v.content_w = @max(200, @min(width - 2 * theme.margin, res.style.max_width * res.zoom));
        v.left = @max(theme.margin, (width - v.content_w) / 2);
        v.est = calibrate(res);
        v.lazy = doc.text.items.len > eager_chars;

        var runs: std.ArrayList(BoxRun) = .empty;
        var boxes: std.ArrayList(callout.Box) = .empty;
        for (blocks, v.items, 0..) |b, *it, i| {
            const off = @as(f32, @floatFromInt(b.depth)) * theme.indent * res.zoom +
                @as(f32, @floatFromInt(b.quote)) * theme.quote_indent * res.zoom;
            it.x = v.left + off;
            const right_pad: f32 = if (b.callout != 0) theme.quote_indent * res.zoom else 0; // inside a box
            it.w = @max(50, v.content_w - off - right_pad);
            it.h = v.estimate(res, doc, b, it.w);
            // Callout boxes wrap runs of blocks.
            if (b.callout != 0) {
                if (i > 0 and blocks[i - 1].callout == b.callout) {
                    runs.items[runs.items.len - 1].last = @intCast(i);
                } else {
                    runs.append(a, .{ .first = @intCast(i), .last = @intCast(i) }) catch return;
                    boxes.append(a, v.startBox(res, doc, b.callout, 0)) catch return;
                }
            }
        }
        v.runs = runs.items;
        v.boxes = boxes.items;

        if (!v.lazy) {
            for (0..v.items.len) |i| v.measure(res, doc, imgs, i);
            v.idle_next = v.items.len;
        }
        v.position(doc, res, 0);
        if (v.lazy) v.gc_pending = true else math.endBuild(); // frees formulas this layout no longer uses
    }

    /// Rough height of a block from its text length, before it's laid out.
    fn estimate(v: *const View, res: *const Res, doc: *const dm.Doc, b: dm.Block, width: f32) f32 {
        const s = res.size();
        const text = doc.slice(b.text);
        return switch (b.kind) {
            .hr => 2,
            .paragraph => estLines(text, width, v.est.cw) * s * res.style.line_height,
            .heading => blk: {
                const scale = res.style.heading_scale[b.level -| 1];
                const lines = estLines(text, width, v.est.cw * scale * 1.04);
                break :blk lines * s * scale * 1.25 + (if (b.level <= 2) 0.3 * s + 1 else 0);
            },
            .code, .raw => blk: {
                const pad = theme.code_pad * res.zoom;
                // Code doesn't wrap: one line per line.
                const lines = if (b.kind == .raw and b.raw == .tikz) 1 else estLines(text, no_wrap, v.est.mono_cw);
                break :blk lines * res.codeSize() * 1.45 + 2 * pad;
            },
            .math => 3.2 * s,
            .table => blk: {
                const cells = doc.cellsOf(b.cells);
                const rows: f32 = if (cells.len > 0) @floatFromInt(cells[cells.len - 1].row + 1) else 1;
                break :blk rows * (s * res.style.line_height + 2 * theme.cell_pad_y) + 1;
            },
            .images => 200 * res.zoom,
        };
    }

    /// Lays out one block (creating its text layouts) at its current position.
    fn measure(v: *View, res: *Res, doc: *const dm.Doc, imgs: *const images.Store, i: usize) void {
        const it = &v.items[i];
        if (it.live) return;
        const b = doc.blocks.items[i];
        const a = v.arena.allocator();
        layout_imgs = imgs;
        layout_arena = a;
        defer layout_imgs = null;
        math.setBlock(@intCast(i));
        defer math.setBlock(null);
        const s = res.size();
        const y = it.y;
        it.tx = it.x;
        it.ty = y;

        switch (b.kind) {
            .paragraph => {
                it.text = makeText(res, doc, b.text, b.runs, res.body, it.w, s);
            },
            .heading => {
                const fmt = res.heads[b.level -| 1];
                it.text = makeText(res, doc, b.text, b.runs, fmt, it.w, s * res.style.heading_scale[b.level -| 1]);
            },
            .math => if (math.getAt(doc.slice(b.text), s * res.style.math_scale, true, b.text.start)) |f| {
                // Display math: centred, with some air above and below.
                const pad = 0.4 * s;
                it.formula = f;
                it.h = f.height() + 2 * pad;
                it.fx = it.x + @max(0, (it.w - f.width) / 2);
                it.fy = y + pad;
            } else {
                // qwire couldn't typeset it: show the source, marked as an error.
                const pad = theme.code_pad * res.zoom;
                it.tx = it.x + pad;
                it.ty = y + pad;
                it.text = makeText(res, doc, b.text, .{}, res.code, no_wrap, s);
                if (it.text) |t| t.setBrush(res.brush(.link_broken), .{ .start = 0, .length = b.text.len });
            },
            .code => {
                const pad = theme.code_pad * res.zoom;
                it.tx = it.x + pad;
                it.ty = y + pad;
                it.text = makeText(res, doc, b.text, b.runs, res.code, no_wrap, s); // long lines scroll
            },
            .raw => {
                // Raw LaTeX rubrikator can't typeset: a note for TikZ, the source otherwise.
                const pad = theme.code_pad * res.zoom;
                it.tx = it.x + pad;
                it.ty = y + pad;
                if (b.raw == .tikz) {
                    if (res.body) |f| it.text = res.dw.createTextLayout(L("TikZ drawing (not shown)"), f, it.w - 2 * pad);
                } else {
                    it.text = makeText(res, doc, b.text, .{}, res.code, no_wrap, s);
                }
            },
            .hr => it.h = 2,
            .table => layoutTable(res, doc, b, it, a),
            .images => layoutImages(res, doc, imgs, b, it, a),
        }
        if (it.text) |t| {
            const m = t.metrics();
            it.h = m.height;
            if (b.kind == .code or b.kind == .math or b.kind == .raw) {
                const pad = theme.code_pad * res.zoom;
                it.h += 2 * pad;
                it.sw = @max(0, m.width + 2 * pad - it.w); // unwrapped: may be wider than the column
            }
            if (b.kind == .heading and b.level <= 2) it.h += 0.3 * s + 1;
        }
        if (it.formula) |f| {
            it.sw = @max(0, f.width - it.w);
            if (it.sw > 0) it.h += bar_room;
        }
        if (it.table) |t| {
            it.sw = @max(0, t.col_x[t.col_x.len - 1] + 1 - it.w);
            if (it.sw > 0) it.h += bar_room;
        }
        it.sx = @min(it.sx, it.sw);
        switch (b.marker) {
            .none => {},
            .task => it.marker_dy = firstLineBaseline(b, it.*, res) - it.y,
            else => {
                it.marker = makeMarker(res, b.marker, &it.marker_dx);
                it.marker_dy = markerShift(b, it.*, res);
            },
        }
        it.live = true;
        it.measured = true;
        v.live.append(a, @intCast(i)) catch {};
    }

    fn markDirty(v: *View, i: usize) void {
        v.dirty_from = @min(v.dirty_from, i);
    }

    /// Recomputes block positions (and callout boxes, and the total height) from item `from` on.
    fn position(v: *View, doc: *const dm.Doc, res: *const Res, from: usize) void {
        const blocks = doc.blocks.items;
        const s = res.size();
        if (v.items.len == 0) return;
        var y: f32 = v.top + theme.margin;
        if (from > 0) {
            const p = v.items[from - 1];
            y = p.y + p.h;
        }
        // The first box that opens at or after `from`.
        var k: usize = 0;
        {
            var hi: usize = v.runs.len;
            while (k < hi) {
                const mid = (k + hi) / 2;
                if (v.runs[mid].first < from) k = mid + 1 else hi = mid;
            }
        }
        for (v.items[from..], blocks[from..], from..) |*it, b, i| {
            const prev: u16 = if (i > 0) blocks[i - 1].callout else 0;
            if (prev != 0 and b.callout != prev) y += callout.pad; // the box above ends
            if (i > 0) y += gapBefore(b, s);
            if (b.callout != 0 and b.callout != prev and k < v.boxes.len) {
                y += callout.pad + v.boxes[k].title_h; // a box starts
                k += 1;
            }
            const d = y - it.y;
            it.y = y;
            it.ty += d;
            it.fy += d;
            y += it.h;
        }
        if (blocks[blocks.len - 1].callout != 0) y += callout.pad;
        v.height = y + theme.margin * 2;
        for (v.boxes, v.runs) |*bx, r| {
            bx.y0 = v.items[r.first].y - callout.pad - bx.title_h;
            const last = v.items[r.last];
            bx.y1 = last.y + last.h + callout.pad;
        }
    }

    /// First item whose bottom is at or below `y`.
    fn firstEndingAfter(v: *const View, y: f32) usize {
        var lo: usize = 0;
        var hi: usize = v.items.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (v.items[mid].y + v.items[mid].h < y) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// First item starting at or below `y`.
    fn firstStartingAt(v: *const View, y: f32) usize {
        var lo: usize = 0;
        var hi: usize = v.items.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (v.items[mid].y < y) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// Lays out the blocks in and around the visible part, `[scroll + view_top, scroll + view_h)`,
    /// applies heights measured in the background, and updates positions. Keeps the first
    /// visible block where it is on screen (or the bottom of the document, if scrolled to the
    /// end) by adjusting `scroll`. Returns true if the scroll position or height changed.
    pub fn realize(v: *View, res: *Res, doc: *const dm.Doc, imgs: *const images.Store, scroll: *f32, view_top: f32, view_h: f32) bool {
        if (v.items.len == 0) return false;
        const old_scroll = scroll.*;
        const old_height = v.height;
        const at_bottom = scroll.* > 0 and scroll.* >= v.height - view_h - 1;
        const anchor = @min(v.firstStartingAt(scroll.* + view_top), v.items.len - 1);
        const off = v.items[anchor].y - scroll.*;

        for (v.pending.items) |i| {
            const it = &v.items[i];
            if (it.pending_h != it.h) v.markDirty(i);
            it.h = it.pending_h;
        }
        v.pending.clearRetainingCapacity();

        const pad = view_h / 2; // lay out a bit beyond the screen, for smooth scrolling
        var lo: usize = 0;
        var hi: usize = 0;
        var round: usize = 0;
        while (round < 8) : (round += 1) {
            if (v.dirty_from != no_dirty) {
                v.position(doc, res, v.dirty_from);
                v.dirty_from = no_dirty;
                const max = @max(0, v.height - view_h);
                scroll.* = std.math.clamp(if (at_bottom) max else v.items[anchor].y - off, 0, max);
            }
            lo = v.firstEndingAfter(scroll.* - pad);
            hi = @max(lo, v.firstStartingAt(scroll.* + view_h + pad));
            for (lo..hi) |i| {
                const it = &v.items[i];
                if (it.live) continue;
                const old = it.h;
                v.measure(res, doc, imgs, i);
                if (it.h != old) v.markDirty(i);
            }
            if (v.dirty_from == no_dirty) break;
        }
        if (v.gc_pending) {
            math.endBuild();
            v.gc_pending = false;
        }
        if (v.lazy and v.live.items.len > live_cap) v.evict(lo -| 300, hi + 300);
        v.view_top = scroll.* + view_top;
        v.view_bottom = scroll.* + view_h;
        return scroll.* != old_scroll or v.height != old_height;
    }

    /// Releases the layouts of blocks outside items [keep_lo, keep_hi).
    fn evict(v: *View, keep_lo: usize, keep_hi: usize) void {
        var n: usize = 0;
        for (v.live.items) |i| {
            if (i >= keep_lo and i < keep_hi) {
                v.live.items[n] = i;
                n += 1;
            } else v.releaseItem(&v.items[i]);
        }
        v.live.items.len = n;
    }

    /// Lays out block `i` (which may be off screen), so its exact position and layouts exist.
    pub fn ensureItem(v: *View, res: *Res, doc: *const dm.Doc, imgs: *const images.Store, i: usize) void {
        if (i >= v.items.len) return;
        const it = &v.items[i];
        if (it.live) return;
        const old = it.h;
        v.measure(res, doc, imgs, i);
        if (it.h != old) v.markDirty(i);
        if (v.dirty_from != no_dirty) {
            v.position(doc, res, v.dirty_from);
            v.dirty_from = no_dirty;
        }
    }

    /// Lays out the block holding a text position (one that may be off screen), so its exact
    /// position is known: before scrolling to a find match or a footnote reference.
    pub fn ensurePos(v: *View, res: *Res, doc: *const dm.Doc, imgs: *const images.Store, pos: u32) void {
        const i = blockAt(doc, pos) orelse return;
        v.ensureItem(res, doc, imgs, i);
    }

    /// The first block starting at or below document position `y` (the top of the view).
    pub fn placeAt(v: *const View, y: f32) ?Place {
        if (v.items.len == 0) return null;
        const i = @min(v.firstStartingAt(y), v.items.len - 1);
        return .{ .block = i, .off = v.items[i].y - y };
    }

    /// True while some blocks have only estimated heights.
    pub fn idlePending(v: *const View) bool {
        return v.lazy and v.idle_next < v.items.len;
    }

    /// Background measuring: lays out (and releases again) not-yet-measured blocks, about
    /// `budget` characters' worth. The heights apply at the next `realize`.
    pub fn idle(v: *View, res: *Res, doc: *const dm.Doc, imgs: *const images.Store, budget: usize) void {
        var spent: usize = 0;
        while (v.idle_next < v.items.len and spent < budget) : (v.idle_next += 1) {
            const i = v.idle_next;
            const it = &v.items[i];
            if (it.measured) continue;
            const old = it.h;
            v.measure(res, doc, imgs, i);
            it.pending_h = it.h;
            it.h = old;
            v.releaseItem(it);
            if (v.live.items.len > 0 and v.live.items[v.live.items.len - 1] == i) v.live.items.len -= 1;
            v.pending.append(v.arena.allocator(), @intCast(i)) catch {};
            spent += doc.blocks.items[i].text.len + 40;
        }
    }

    fn startBox(v: *const View, res: *Res, doc: *const dm.Doc, id: u16, y: f32) callout.Box {
        const c = doc.callouts.items[id - 1];
        const x0 = v.left + @as(f32, @floatFromInt(c.depth)) * theme.indent * res.zoom +
            @as(f32, @floatFromInt(c.quote -| 1)) * theme.quote_indent * res.zoom;
        var box: callout.Box = .{ .callout = id, .x0 = x0, .y0 = y, .x1 = v.left + v.content_w };
        const title_w = @max(50, box.x1 - box.x0 - 2 * callout.pad);
        if (c.title.len > 0) {
            // The callout's own title, with its styling (emphasis, inline math, ...).
            box.title = makeText(res, doc, c.title, c.title_runs, res.body, title_w, res.size());
            if (box.title) |t| t.setWeight(d2d.FONT_WEIGHT_SEMIBOLD, .{ .start = 0, .length = c.title.len });
        } else {
            const text = callout.titleText(c, doc); // alerts: "Note", "Tip", ...
            if (text.len > 0) if (res.body) |f| {
                box.title = res.dw.createTextLayout(text, f, title_w);
                if (box.title) |t| t.setWeight(d2d.FONT_WEIGHT_SEMIBOLD, .{ .start = 0, .length = @intCast(text.len) });
            };
        }
        box.title_h = callout.titleHeight(c, box.title);
        return box;
    }

    /// Blockquote levels that are callout boxes don't get a bar or muted text.
    fn calloutQuote(doc: *const dm.Doc, b: dm.Block) u8 {
        return if (b.callout != 0) doc.callouts.items[b.callout - 1].quote else 0;
    }

    fn gapBefore(b: dm.Block, s: f32) f32 {
        return s * switch (b.kind) {
            .heading => theme.heading_gap,
            else => if (b.tight) theme.tight_gap else theme.para_gap,
        };
    }

    /// Index of the block at document y, if any.
    pub fn itemAt(v: *const View, y: f32) ?usize {
        var lo: usize = 0;
        var hi: usize = v.items.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (v.items[mid].y <= y) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return null;
        const it = v.items[lo - 1];
        return if (y < it.y + it.h) lo - 1 else null;
    }

    /// Block index of the task-list checkbox under a document-space point `(x, y)`, if any.
    pub fn checkboxAt(v: *const View, res: *const Res, doc: *const dm.Doc, x: f32, y: f32) ?usize {
        if (v.items.len == 0) return null;
        const pad = 4.0 * res.zoom;
        const search_pad = @max(12.0, res.size());
        var i = v.firstEndingAfter(y - search_pad);
        while (i < v.items.len) : (i += 1) {
            const it = v.items[i];
            if (it.y > y + search_pad) break;
            const b = doc.blocks.items[i];
            if (b.marker != .task) continue;
            const r = checkboxBox(res, it, 96);
            const hit_right = @min(r.right + pad, it.x - 2.0 * res.zoom);
            if (x >= r.left - pad and x < hit_right and y >= r.top - pad and y < r.bottom + pad) return i;
        }
        return null;
    }

    /// Link index under a document-space point.
    /// The text position (in doc.text) nearest to a document-space point, for selecting.
    pub fn posAt(v: *const View, doc: *const dm.Doc, x: f32, y: f32) u32 {
        if (v.items.len == 0) return 0;
        var lo: usize = 0;
        var hi: usize = v.items.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (v.items[mid].y <= y) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return startOf(doc, doc.blocks.items[0]); // above the first block
        const i = lo - 1;
        const it = v.items[i];
        const b = doc.blocks.items[i];
        if (y > it.y + it.h) return endOf(doc, b); // in the gap below this block
        switch (b.kind) {
            .table => if (it.table) |t| {
                const lx = std.math.clamp(x - it.x + it.sx, 0, t.col_x[t.col_x.len - 1] - 1);
                const ly = std.math.clamp(v.unstick(i, y) - it.y, 0, t.row_y[t.row_y.len - 1] - 1);
                for (doc.cellsOf(b.cells), t.cells) |c, lay| {
                    if (lx < t.col_x[c.col] or lx >= t.col_x[c.col + 1] or ly < t.row_y[c.row] or ly >= t.row_y[c.row + 1]) continue;
                    const l = lay orelse return c.text.start;
                    return c.text.start + l.positionAt(lx - t.col_x[c.col] - theme.cell_pad_x, ly - t.row_y[c.row] - theme.cell_pad_y);
                }
                return startOf(doc, b);
            },
            .images, .hr => return if (y < it.y + it.h / 2) b.text.start else b.text.start + b.text.len,
            else => {},
        }
        if (it.formula) |f| return if (x < it.fx - it.sx + f.width / 2) b.text.start else b.text.start + b.text.len;
        if (b.kind == .raw and b.raw == .tikz) return b.text.start;
        const t = it.text orelse return b.text.start;
        return b.text.start + t.positionAt(x - it.tx + it.sx, y - it.ty);
    }

    fn startOf(doc: *const dm.Doc, b: dm.Block) u32 {
        if (b.kind == .table) {
            const cells = doc.cellsOf(b.cells);
            if (cells.len > 0) return cells[0].text.start;
        }
        return b.text.start;
    }

    fn endOf(doc: *const dm.Doc, b: dm.Block) u32 {
        if (b.kind == .table) {
            const cells = doc.cellsOf(b.cells);
            if (cells.len > 0) return cells[cells.len - 1].text.start + cells[cells.len - 1].text.len;
        }
        return b.text.start + b.text.len;
    }

    /// Returns the `doc.text` position only when `(x, y)` is directly on text (not blank margin,
    /// gaps, images, or horizontal rules). Used for click-to-place caret and text hover detection.
    pub fn textPosAt(v: *const View, doc: *const dm.Doc, x: f32, y: f32) ?u32 {
        const i = v.itemAt(y) orelse return null;
        const it = v.items[i];
        const b = doc.blocks.items[i];
        if (b.kind == .table) {
            const t = it.table orelse return null;
            if (it.sw > 0 and (x < it.x or x >= it.x + it.w)) return null;
            const lx = x - it.x + it.sx;
            const ly = v.unstick(i, y) - it.y;
            if (lx < 0 or lx >= t.col_x[t.col_x.len - 1] or ly < 0 or ly >= t.row_y[t.row_y.len - 1]) return null;
            for (doc.cellsOf(b.cells), t.cells) |c, lay| {
                const cx = t.col_x[c.col];
                const cy = t.row_y[c.row];
                if (lx < cx or lx >= t.col_x[c.col + 1] or ly < cy or ly >= t.row_y[c.row + 1]) continue;
                const l = lay orelse return null;
                const rel = l.hitTestCaret(lx - cx - theme.cell_pad_x, ly - cy - theme.cell_pad_y) orelse return null;
                return snapCaretPos(doc, c.runs, c.text.start + rel);
            }
            return null;
        }
        if (!dm.Doc.isTextBlock(b) or it.formula != null) return null;
        if (it.sw > 0 and (x < it.x or x >= it.x + it.w)) return null;
        const t = it.text orelse return null;
        const rel = t.hitTestCaret(x - it.tx + it.sx, y - it.ty) orelse return null;
        return snapCaretPos(doc, b.runs, b.text.start + rel);
    }

    pub const CaretRect = struct { x: f32, y: f32, h: f32, block: usize };

    /// Caret rectangle in document space (incorporating horizontal scroll `it.sx`).
    pub fn caretRect(v: *const View, doc: *const dm.Doc, pos: u32) ?CaretRect {
        const i = blockAt(doc, pos) orelse return null;
        if (i >= v.items.len) return null;
        const it = v.items[i];
        const b = doc.blocks.items[i];
        if (!it.live) return .{ .x = it.x, .y = it.y, .h = it.h, .block = i };
        if (it.table) |t| {
            for (doc.cellsOf(b.cells), t.cells) |c, lay| {
                if (pos < c.text.start or pos > c.text.start + c.text.len) continue;
                const x0 = it.x - it.sx + t.col_x[c.col] + theme.cell_pad_x;
                const y0 = it.y + t.row_y[c.row] + theme.cell_pad_y;
                const l = lay orelse return .{ .x = x0, .y = y0, .h = t.row_y[c.row + 1] - t.row_y[c.row], .block = i };
                const cp = l.caretPos(pos - c.text.start) orelse return .{ .x = x0, .y = y0, .h = 20, .block = i };
                return .{ .x = x0 + cp.x, .y = y0 + cp.y, .h = @max(cp.h, 4), .block = i };
            }
            return .{ .x = it.x, .y = it.y, .h = it.h, .block = i };
        }
        if (it.formula) |f| {
            const fx = it.fx - it.sx + (if (pos > b.text.start) f.width else 0);
            return .{ .x = fx, .y = it.fy, .h = f.height(), .block = i };
        }
        if (it.text) |l| {
            const cp = l.caretPos(pos - b.text.start) orelse return .{ .x = it.tx - it.sx, .y = it.ty, .h = it.h, .block = i };
            return .{ .x = it.tx - it.sx + cp.x, .y = it.ty + cp.y, .h = @max(cp.h, 4), .block = i };
        }
        return .{ .x = it.x, .y = it.y, .h = it.h, .block = i };
    }

    /// Document-space vertical extent `[top, bot]` of `span`, for revealing expanded/shrunk selections.
    pub fn rangeSpanRect(v: *View, res: *Res, doc: *const dm.Doc, imgs: *const images.Store, span: dm.Span) ?struct { top: f32, bot: f32 } {
        if (v.items.len == 0) return null;
        if (span.len == 0) {
            v.ensurePos(res, doc, imgs, span.start);
            const cr = v.caretRect(doc, span.start) orelse return null;
            return .{ .top = cr.y, .bot = cr.y + cr.h };
        }
        const a = span.start;
        const b_end = span.start + span.len;
        var first_blk: ?usize = null;
        var last_blk: usize = 0;
        for (doc.blocks.items, 0..) |_, bi| {
            const s = doc.blockStartPos(bi) orelse continue;
            const e = doc.blockEndPos(bi) orelse continue;
            if (e <= a or s >= b_end) continue;
            if (first_blk == null) first_blk = bi;
            last_blk = bi;
        }
        const fb = first_blk orelse return null;
        v.ensureItem(res, doc, imgs, fb);
        if (fb != last_blk) v.ensureItem(res, doc, imgs, last_blk);
        const top_r = v.rangeTop(doc, .{ .start = @max(a, doc.blockStartPos(fb).?), .len = 1 });
        const top_y = if (top_r) |tr| tr.y else v.items[fb].y;
        const end_pos = @min(b_end, doc.blockEndPos(last_blk).?);
        const bot_r = v.caretRect(doc, end_pos);
        const bot_y = if (bot_r) |br| br.y + br.h else v.items[last_blk].y + v.items[last_blk].h;
        return .{ .top = top_y, .bot = @max(top_y + 4, bot_y) };
    }

    /// Scrolls a wide block sideways if needed so `pos` is visible inside `[it.x + 12, it.x + it.w - 12]`.
    pub fn revealCaretX(v: *View, doc: *const dm.Doc, pos: u32) bool {
        const i = blockAt(doc, pos) orelse return false;
        if (i >= v.items.len) return false;
        const it = v.items[i];
        if (it.sw <= 0) return false;
        const b = doc.blocks.items[i];
        var unshifted_x: f32 = 0;
        if (it.table) |t| {
            for (doc.cellsOf(b.cells), t.cells) |c, lay| {
                if (pos < c.text.start or pos > c.text.start + c.text.len) continue;
                const l = lay orelse return false;
                const cp = l.caretPos(pos - c.text.start) orelse return false;
                unshifted_x = it.x + t.col_x[c.col] + theme.cell_pad_x + cp.x;
                break;
            } else return false;
        } else if (it.formula) |f| {
            unshifted_x = it.fx + (if (pos > b.text.start) f.width else 0);
        } else if (it.text) |l| {
            const cp = l.caretPos(pos - b.text.start) orelse return false;
            unshifted_x = it.tx + cp.x;
        } else return false;

        const pad: f32 = 16;
        const vis_x = unshifted_x - it.sx;
        if (vis_x >= it.x + pad and vis_x <= it.x + it.w - pad) return false;
        const target_sx = if (vis_x < it.x + pad)
            unshifted_x - (it.x + pad)
        else
            unshifted_x - (it.x + it.w - pad);
        return v.setScrollX(i, target_sx);
    }

    /// Visual line start (`Home`) or end (`End`) in the block/cell containing `pos`.
    pub fn lineEdge(v: *View, res: *Res, doc: *const dm.Doc, imgs: *const images.Store, pos: u32, edge: enum { home, end }) u32 {
        const loc = doc.spanLocAt(pos) orelse return pos;
        v.ensureItem(res, doc, imgs, loc.block);
        const it = v.items[loc.block];
        if (it.formula != null) {
            return if (edge == .home) loc.span.start else loc.span.start + loc.span.len;
        }
        const lay_info = v.layoutForLoc(doc, loc) orelse return pos;
        var stack: [256]d2d.LineMetrics = undefined;
        const lms = getLineMetricsSlice(lay_info.lay, &stack) orelse return pos;
        defer if (lms.heap) std.heap.page_allocator.free(lms.slice);
        const lines = lms.slice;
        if (lines.len == 0) return pos;
        const rel = pos - loc.span.start;
        const li = lineIndexForPos(lines, rel, loc.span.len);
        const bounds = lineBounds(lines, li, loc.span.len);
        const target_rel = if (edge == .home) bounds.start else bounds.end_caret;
        return snapCaretPos(doc, loc.runs, loc.span.start + target_rel);
    }

    /// Moves one visual line up or down using DirectWrite line metrics and preserved document `target_x`.
    pub fn moveLine(v: *View, res: *Res, doc: *const dm.Doc, imgs: *const images.Store, pos: u32, dir: enum { up, down }, target_x: f32) u32 {
        const loc = doc.spanLocAt(pos) orelse return pos;
        v.ensureItem(res, doc, imgs, loc.block);
        const b = doc.blocks.items[loc.block];

        if (v.layoutForLoc(doc, loc)) |info| {
            var stack: [256]d2d.LineMetrics = undefined;
            if (getLineMetricsSlice(info.lay, &stack)) |lms| {
                defer if (lms.heap) std.heap.page_allocator.free(lms.slice);
                const lines = lms.slice;
                if (lines.len > 0) {
                    const rel = pos - loc.span.start;
                    const li = lineIndexForPos(lines, rel, loc.span.len);
                    if (dir == .up and li > 0) {
                        return hitLineAtX(doc, info.lay, loc.span, loc.runs, lines, li - 1, target_x - (info.ox - info.sx));
                    }
                    if (dir == .down and li + 1 < lines.len) {
                        return hitLineAtX(doc, info.lay, loc.span, loc.runs, lines, li + 1, target_x - (info.ox - info.sx));
                    }
                }
            }
        }

        // Cross table rows vertically in the same column.
        if (loc.cell) |ci| {
            const it = v.items[loc.block];
            const cur = doc.cells.items[ci];
            const cells = doc.cellsOf(b.cells);
            if (dir == .up and cur.row > 0) {
                if (findCellInRow(cells, cur.row - 1, cur.col)) |rel_ci| {
                    return v.hitCellEdgeLine(doc, it, b.cells.start + rel_ci, true, target_x);
                }
            } else if (dir == .down) {
                if (findCellInRow(cells, cur.row + 1, cur.col)) |rel_ci| {
                    return v.hitCellEdgeLine(doc, it, b.cells.start + rel_ci, false, target_x);
                }
            }
        }

        // Cross to the adjacent navigable block.
        var nb = loc.block;
        while (true) {
            if (dir == .up) {
                if (nb == 0) return pos;
                nb -= 1;
            } else {
                nb += 1;
                if (nb >= doc.blocks.items.len) return pos;
            }
            if (dm.Doc.isTextBlock(doc.blocks.items[nb])) break;
        }
        v.ensureItem(res, doc, imgs, nb);
        const nit = v.items[nb];
        const nblk = doc.blocks.items[nb];
        if (nit.table) |t| {
            const cells = doc.cellsOf(nblk.cells);
            if (cells.len == 0) return pos;
            const target_row: u32 = if (dir == .up) cells[cells.len - 1].row else 0;
            const rel_ci = closestCellInRowByX(cells, nit, t, target_row, target_x) orelse return pos;
            return v.hitCellEdgeLine(doc, nit, nblk.cells.start + rel_ci, dir == .up, target_x);
        }
        if (nit.formula) |f| {
            return if (target_x > nit.fx - nit.sx + f.width / 2) nblk.text.start + nblk.text.len else nblk.text.start;
        }
        if (nit.text) |lay| {
            var stack: [256]d2d.LineMetrics = undefined;
            const lms = getLineMetricsSlice(lay, &stack) orelse return nblk.text.start;
            defer if (lms.heap) std.heap.page_allocator.free(lms.slice);
            if (lms.slice.len == 0) return nblk.text.start;
            const li = if (dir == .up) lms.slice.len - 1 else 0;
            return hitLineAtX(doc, lay, nblk.text, nblk.runs, lms.slice, li, target_x - (nit.tx - nit.sx));
        }
        return pos;
    }

    /// Start of the first visible line in the first visible text block (for F7 caret placement).
    pub fn firstVisibleLineStart(v: *View, res: *Res, doc: *const dm.Doc, imgs: *const images.Store, view_top: f32, view_bot: f32) ?u32 {
        if (v.items.len == 0) return null;
        var fallback_pos: ?u32 = null;
        var i = v.firstEndingAfter(view_top);
        while (i < v.items.len) : (i += 1) {
            if (v.items[i].y >= view_bot) break;
            const b = doc.blocks.items[i];
            if (!dm.Doc.isTextBlock(b)) continue;
            v.ensureItem(res, doc, imgs, i);
            const it = v.items[i];
            if (it.y + it.h < view_top + 4) continue;
            if (it.y >= view_top) return doc.blockStartPos(i);
            // Partially scrolled off the top: find the first line whose top is >= view_top.
            if (it.table) |t| {
                for (doc.cellsOf(b.cells)) |c| {
                    const row_top = it.y + t.row_y[c.row];
                    if (row_top >= view_top) return c.text.start;
                    if (it.y + t.row_y[c.row + 1] > view_top + 4 and fallback_pos == null) fallback_pos = c.text.start;
                }
            } else if (it.text) |lay| {
                var stack: [256]d2d.LineMetrics = undefined;
                if (getLineMetricsSlice(lay, &stack)) |lms| {
                    defer if (lms.heap) std.heap.page_allocator.free(lms.slice);
                    var start: u32 = 0;
                    for (lms.slice) |lm| {
                        const cp = lay.caretPos(start);
                        const ly = it.ty + (if (cp) |p| p.y else 0);
                        const lh = if (cp) |p| p.h else lm.height;
                        if (ly >= view_top and ly < view_bot) return snapCaretPos(doc, b.runs, b.text.start + start);
                        if (ly + lh > view_top + 4) fallback_pos = snapCaretPos(doc, b.runs, b.text.start + start);
                        start += lm.length;
                    }
                }
            } else if (fallback_pos == null) {
                fallback_pos = doc.blockStartPos(i);
            }
        }
        return fallback_pos;
    }

    fn layoutForLoc(v: *const View, doc: *const dm.Doc, loc: dm.Doc.SpanLoc) ?struct { lay: *TextLayout, ox: f32, oy: f32, sx: f32 } {
        const it = v.items[loc.block];
        if (loc.cell) |ci| {
            const b = doc.blocks.items[loc.block];
            const t = it.table orelse return null;
            const c = doc.cells.items[ci];
            const lay = t.cells[ci - b.cells.start] orelse return null;
            return .{ .lay = lay, .ox = it.x + t.col_x[c.col] + theme.cell_pad_x, .oy = it.y + t.row_y[c.row] + theme.cell_pad_y, .sx = it.sx };
        }
        const lay = it.text orelse return null;
        return .{ .lay = lay, .ox = it.tx, .oy = it.ty, .sx = it.sx };
    }

    fn hitCellEdgeLine(v: *const View, doc: *const dm.Doc, it: Item, abs_ci: usize, last_line: bool, target_x: f32) u32 {
        _ = v;
        const c = doc.cells.items[abs_ci];
        const t = it.table orelse return c.text.start;
        const b = doc.blocks.items[blockAt(doc, c.text.start) orelse return c.text.start];
        const lay = t.cells[abs_ci - b.cells.start] orelse return c.text.start;
        var stack: [256]d2d.LineMetrics = undefined;
        const lms = getLineMetricsSlice(lay, &stack) orelse return c.text.start;
        defer if (lms.heap) std.heap.page_allocator.free(lms.slice);
        if (lms.slice.len == 0) return c.text.start;
        const li = if (last_line) lms.slice.len - 1 else 0;
        const ox = it.x - it.sx + t.col_x[c.col] + theme.cell_pad_x;
        return hitLineAtX(doc, lay, c.text, c.runs, lms.slice, li, target_x - ox);
    }

    /// Document y and height of the first line of a text range (to scroll a find match into view).
    pub fn rangeTop(v: *const View, doc: *const dm.Doc, span: dm.Span) ?struct { y: f32, h: f32 } {
        for (v.items, doc.blocks.items) |it, b| {
            if (!dm.Doc.isTextBlock(b)) continue;
            if (it.table) |t| {
                for (doc.cellsOf(b.cells), t.cells) |c, lay| {
                    if (span.start < c.text.start or span.start > c.text.start + c.text.len) continue;
                    if (span.len > 0 and span.start == c.text.start + c.text.len) continue;
                    const l = lay orelse return .{ .y = it.y + t.row_y[c.row], .h = t.row_y[c.row + 1] - t.row_y[c.row] };
                    var rects: [4]d2d.HitTestMetrics = undefined;
                    const rr = l.rangeRectsAlloc(std.heap.smp_allocator, span.start - c.text.start, span.len, &rects);
                    defer rr.deinit(std.heap.smp_allocator);
                    const top = it.y + t.row_y[c.row] + theme.cell_pad_y;
                    return if (rr.items.len > 0) .{ .y = top + rr.items[0].top, .h = rr.items[0].height } else .{ .y = top, .h = 20 };
                }
                continue;
            }
            if (span.start < b.text.start or span.start > b.text.start + b.text.len) continue;
            if (span.len > 0 and span.start == b.text.start + b.text.len) continue;
            if (it.formula) |f| return .{ .y = it.fy, .h = f.height() };
            const l = it.text orelse return .{ .y = it.y, .h = it.h };
            var rects: [4]d2d.HitTestMetrics = undefined;
            const rr = l.rangeRectsAlloc(std.heap.smp_allocator, span.start - b.text.start, span.len, &rects);
            defer rr.deinit(std.heap.smp_allocator);
            return if (rr.items.len > 0) .{ .y = it.ty + rr.items[0].top, .h = rr.items[0].height } else .{ .y = it.y, .h = it.h };
        }
        return null;
    }

    /// Document image index of the block-level SVG under document-space point `(x, y)`, if any.
    /// The block image under (x, y) that the lightbox can open: any block SVG, or a raster
    /// image shrunk to fit its column.
    pub fn blockZoomableAt(v: *const View, doc: *const dm.Doc, imgs: *const images.Store, zoom: f32, x: f32, y: f32) ?u32 {
        const i = v.itemAt(y) orelse return null;
        const it = v.items[i];
        if (doc.blocks.items[i].kind != .images) return null;
        for (it.boxes) |bx| {
            if (x < it.x + bx.x or x >= it.x + bx.x + bx.w or y < it.y + bx.y or y >= it.y + bx.y + bx.h) continue;
            return if (zoomable(imgs, bx.img, bx.w, zoom)) bx.img else null;
        }
        return null;
    }

    /// Every image `blockZoomableAt` would open, in document order (the lightbox steps through
    /// them). Uses each block's column width, so it works for blocks not currently realized.
    pub fn zoomableImages(v: *const View, doc: *const dm.Doc, imgs: *const images.Store, zoom: f32, out: *std.ArrayList(u32), a: std.mem.Allocator) void {
        out.clearRetainingCapacity();
        for (doc.blocks.items, 0..) |b, i| {
            if (b.kind != .images or i >= v.items.len) continue;
            const col_w = v.items[i].w;
            for (0..b.images.len) |k| {
                const idx: u32 = b.images.start + @as(u32, @intCast(k));
                if (zoomable(imgs, idx, col_w, zoom)) out.append(a, idx) catch return;
            }
        }
    }

    pub fn linkAt(v: *const View, doc: *const dm.Doc, imgs: *const images.Store, x: f32, y: f32) ?u32 {
        const i = v.itemAt(y) orelse return null;
        const it = v.items[i];
        const b = doc.blocks.items[i];
        if (b.kind == .images) {
            for (it.boxes) |bx| {
                if (x < it.x + bx.x or x >= it.x + bx.x + bx.w or y < it.y + bx.y or y >= it.y + bx.y + bx.h) continue;
                const img = doc.images.items[bx.img];
                if (img.link != dm.no_link) return img.link; // clickable image
                // A remote or missing image's box links to its source (the pill says why).
                const st = imgs.look(bx.img).state;
                return if ((st == .remote or st == .missing) and img.src_link != dm.no_link) img.src_link else null;
            }
            return null;
        }
        if (it.table) |t| {
            const lx = x - it.x + it.sx;
            const ly = v.unstick(i, y) - it.y;
            for (doc.cellsOf(b.cells), t.cells) |c, lay| {
                const cx = t.col_x[c.col];
                const cy = t.row_y[c.row];
                if (lx < cx or lx >= t.col_x[c.col + 1] or ly < cy or ly >= t.row_y[c.row + 1]) continue;
                const l = lay orelse return null;
                const pos = l.hitTest(lx - cx - theme.cell_pad_x, ly - cy - theme.cell_pad_y) orelse return null;
                return doc.linkAt(c.runs, c.text.start + pos);
            }
            return null;
        }
        const t = it.text orelse return null;
        if (t.hitTest(x - it.tx + it.sx, y - it.ty)) |pos| if (doc.linkAt(b.runs, b.text.start + pos)) |l| return l;
        // Footnote numbers are a few pixels wide: a near miss still counts.
        for ([_]f32{ -4, 4 }) |dx| {
            const pos = t.hitTest(x + dx - it.tx, y - it.ty) orelse continue;
            const l = doc.linkAt(b.runs, b.text.start + pos) orelse continue;
            if (doc.links.items[l].kind == .footnote) return l;
        }
        return null;
    }

    /// `x_off`: where the content area starts (right of the TOC panel, if open).
    pub fn paint(v: *const View, rt: *d2d.RenderTarget, res: *const Res, doc: *const dm.Doc, imgs: *images.Store, hl: Highlights, x_off: f32, scroll: f32, view_h: f32) void {
        // Drawn under the caller's transform (lattice positions the control with it).
        const base = rt.getTransform();
        rt.setTransform(d2d.Matrix3x2F.mul(.translation(x_off, -scroll), base));
        defer rt.setTransform(base);
        // Honor explicit CSS `math { color: ... }`; otherwise match the enclosing text ink.
        math.beginPaint(rt, res.scratch.?, res.palette.get(if (res.style.has_math_color) .math else .text));
        defer math.endPaint();
        imgs.beginPaint(rt, hl.dpi);
        defer imgs.endPaint();
        img_paint = .{ .rt = rt, .res = res, .imgs = imgs };
        defer img_paint = null;
        const top = scroll - 8;
        const bottom = scroll + view_h + 8;
        const s = res.size();

        // First block that may be visible (blocks are sorted by y).
        var lo: usize = 0;
        var hi: usize = v.items.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (v.items[mid].y + v.items[mid].h < top) lo = mid + 1 else hi = mid;
        }
        // Back up so quote bars spanning gaps still paint.
        lo -|= 1;

        for (v.boxes) |bx| {
            if (bx.y1 < top) continue;
            if (bx.y0 > bottom) break;
            callout.paint(rt, res.scratch.?, bx, doc.callouts.items[bx.callout - 1], res.palette);
        }

        for (v.items[lo..], doc.blocks.items[lo..], lo..) |it, b, i| {
            if (it.y > bottom) break;

            // Blockquote bars: span the gap above when the previous block is quoted at this
            // level too, so consecutive quoted blocks join up (but the quote's first block doesn't
            // reach into the gap before it).
            const prev_quote = if (i > 0) doc.blocks.items[i - 1].quote else 0;
            const cq = calloutQuote(doc, b);
            var q: u8 = 0;
            while (q < b.quote) : (q += 1) {
                if (q + 1 == cq) continue; // that level is drawn as a box
                const bx = v.left + @as(f32, @floatFromInt(q)) * theme.quote_indent * res.zoom + 2;
                const bar_top = if (q < prev_quote) it.y - gapBefore(b, s) else it.y;
                rt.fillRect(.{ .left = bx, .top = bar_top, .right = bx + 3, .bottom = it.y + it.h }, res.brush(.quote_bar));
            }

            switch (b.marker) {
                .none => {},
                .task => |t| paintCheckbox(rt, res, it, t.checked, v.checkbox_hover == i, hl.dpi),
                else => if (it.marker) |m| rt.drawText(it.x - theme.indent * res.zoom + it.marker_dx, it.y + it.marker_dy, m, res.brush(.muted)),
            }

            const quoted = b.quote > @intFromBool(cq != 0); // quote levels other than a callout box
            const fg: Ink = if (quoted) .muted else if (b.kind == .heading) .heading else .text;
            const math_fg: Ink = if (res.style.has_math_color) .math else fg;
            math.paint_ctx.?.fg = res.palette.get(math_fg);
            switch (b.kind) {
                .hr => rt.fillRect(.{ .left = it.x, .top = it.y, .right = it.x + it.w, .bottom = it.y + 2 }, res.brush(.rule)),
                .math => if (it.formula) |f| {
                    if (it.sw > 0) rt.pushClip(.{ .left = it.x, .top = it.y, .right = it.x + it.w, .bottom = it.y + it.h });
                    defer if (it.sw > 0) rt.popClip();
                    const fx = it.fx - it.sx;
                    // A display formula highlights as a whole.
                    const ink = wholeHighlight(b.text, hl);
                    if (ink) |k| rt.fillRoundedRect(.{ .left = fx - 4, .top = it.fy - 2, .right = fx + f.width + 4, .bottom = it.fy + f.height() + 2 }, 3, res.brush(k));
                    math.draw(f, rt, d2d.Matrix3x2F.mul(.translation(fx, it.fy), rt.getTransform()), res.scratch.?, res.palette.get(math_fg));
                    if (hl.caret) |cpos| if (cpos >= b.text.start and cpos <= b.text.start + b.text.len) {
                        const cx = fx + (if (cpos > b.text.start) f.width else 0);
                        drawCaretBar(rt, res.brush(fg), cx, it.fy, f.height(), hl.dpi);
                    };
                } else {
                    rt.fillRoundedRect(.{ .left = it.x, .top = it.y, .right = it.x + it.w, .bottom = it.y + it.h }, theme.radius, res.brush(.code_bg));
                    if (it.text) |t| paintCodeText(rt, res, it, t, b.text, hl, .code, true);
                },
                .code => {
                    rt.fillRoundedRect(.{ .left = it.x, .top = it.y, .right = it.x + it.w, .bottom = it.y + it.h }, theme.radius, res.brush(.code_bg));
                    if (it.text) |t| paintCodeText(rt, res, it, t, b.text, hl, .code, true);
                },
                .heading => if (it.text) |t| {
                    paintHighlights(rt, res, t, b.text, it.tx, it.ty, hl);
                    rt.drawText(it.tx, it.ty, t, res.brush(.heading));
                    if (hl.caret) |cpos| paintCaret(rt, res.brush(.heading), t, b.text, cpos, it.tx, it.ty, hl.dpi);
                    if (b.level <= 2) {
                        const ly = it.y + it.h - 1;
                        rt.fillRect(.{ .left = it.x, .top = ly, .right = it.x + it.w, .bottom = ly + 1 }, res.brush(.rule));
                    }
                },
                .paragraph => if (it.text) |t| {
                    paintInlineCode(rt, res, doc, b.runs, b.text.start, t, it.tx, it.ty);
                    paintHighlights(rt, res, t, b.text, it.tx, it.ty, hl);
                    rt.drawText(it.tx, it.ty, t, res.brush(fg));
                    if (hl.caret) |cpos| paintCaret(rt, res.brush(fg), t, b.text, cpos, it.tx, it.ty, hl.dpi);
                },
                .raw => {
                    const r: d2d.RectF = .{ .left = it.x, .top = it.y, .right = it.x + it.w, .bottom = it.y + it.h };
                    rt.fillRoundedRect(r, theme.radius, res.brush(.code_bg));
                    rt.drawRoundedRect(r, theme.radius, res.brush(.rule), 1);
                    if (it.text) |t| paintCodeText(rt, res, it, t, b.text, hl, .muted, b.raw != .tikz);
                },
                .table => if (it.table) |t| {
                    if (it.sw > 0) rt.pushClip(.{ .left = it.x - 1, .top = it.y, .right = it.x + it.w + 1, .bottom = it.y + it.h });
                    defer if (it.sw > 0) rt.popClip();
                    var shifted = it;
                    shifted.x -= it.sx;
                    paintTable(rt, res, doc, b, shifted, t, hl);
                },
                .images => paintImages(rt, res, imgs, it),
            }
            if (hbar(it, v.view_bottom)) |bar| {
                if (bar.floating) {
                    const back: d2d.RectF = .{ .left = bar.track.left - 3, .top = bar.track.top - 3, .right = bar.track.right + 3, .bottom = bar.track.bottom + 3 };
                    rt.fillRoundedRect(back, bar_h / 2 + 3, res.brush(.bg));
                }
                rt.fillRoundedRect(bar.track, bar_h / 2, res.brush(.rule));
                rt.fillRoundedRect(bar.thumb, bar_h / 2, res.brush(if (v.bar_hover == i) .text else .muted));
            }
        }

        // A table running past the top of the view repeats its header row there, over
        // whatever is drawn below it.
        if (v.itemAt(v.view_top)) |i| if (v.stickyAt(i)) |sy| {
            paintStickyHead(rt, res, doc, doc.blocks.items[i], v.items[i], v.items[i].table.?, sy, hl);
        };
    }

    // --- sticky table headers (document coordinates)

    /// Where block `i`'s table header row is drawn while it sticks to the top of the view.
    pub fn stickyAt(v: *const View, i: usize) ?f32 {
        if (i >= v.items.len) return null;
        const it = v.items[i];
        const t = it.table orelse return null;
        return stickyHead(it, t, v.view_top);
    }

    /// A document y on block `i`'s sticky header, moved to the real header row (for hit tests).
    fn unstick(v: *const View, i: usize, y: f32) f32 {
        const sy = v.stickyAt(i) orelse return y;
        const t = v.items[i].table.?;
        const head_h = t.row_y[1] - t.row_y[0];
        return if (y >= sy and y < sy + head_h) v.items[i].y + t.row_y[0] + (y - sy) else y;
    }

    /// How much of the top of the view a sticky header covers at `pos` (its table's header
    /// height when one is showing, else 0): to keep a caret there from hiding under it.
    pub fn stickyInset(v: *const View, doc: *const dm.Doc, pos: u32) f32 {
        const i = blockAt(doc, pos) orelse return 0;
        const sy = v.stickyAt(i) orelse return 0;
        const t = v.items[i].table.?;
        return @max(0, sy + t.row_y[1] - t.row_y[0] - v.view_top);
    }

    // --- horizontal scrolling of wide blocks (document coordinates)

    /// The block under a point, if it scrolls sideways.
    pub fn wideAt(v: *const View, x: f32, y: f32) ?usize {
        const i = v.itemAt(y) orelse return null;
        const it = v.items[i];
        return if (it.sw > 0 and x >= it.x and x < it.x + it.w) i else null;
    }

    /// The wide block showing the most of its height in the view, if any.
    pub fn wideInView(v: *const View) ?usize {
        var best: ?usize = null;
        var best_h: f32 = 0;
        var i = v.firstEndingAfter(v.view_top);
        while (i < v.items.len and v.items[i].y < v.view_bottom) : (i += 1) {
            const it = v.items[i];
            if (it.sw <= 0) continue;
            const h = @min(it.y + it.h, v.view_bottom) - @max(it.y, v.view_top);
            if (h > best_h) {
                best = i;
                best_h = h;
            }
        }
        return best;
    }

    /// The block whose scrollbar is under a point (a little taller than drawn, to be easy to hit).
    pub fn barAt(v: *const View, x: f32, y: f32) ?usize {
        const i = v.wideAt(x, y) orelse return null;
        const bar = hbar(v.items[i], v.view_bottom) orelse return null;
        return if (y >= bar.track.top - 5 and y < bar.track.bottom + 4 and x >= bar.track.left - 2 and x < bar.track.right + 2) i else null;
    }

    /// Scrolls block `i` to `sx` (clamped). Returns true if it moved.
    pub fn setScrollX(v: *View, i: usize, sx: f32) bool {
        if (i >= v.items.len) return false;
        const it = &v.items[i];
        const n = std.math.clamp(sx, 0, it.sw);
        if (n == it.sx) return false;
        it.sx = n;
        return true;
    }

    /// Content pixels per pixel of thumb movement, for dragging block `i`'s scrollbar.
    pub fn barRatio(v: *const View, i: usize) f32 {
        const bar = hbar(v.items[i], v.view_bottom) orelse return 1;
        const free = (bar.track.right - bar.track.left) - (bar.thumb.right - bar.thumb.left);
        return if (free > 0) v.items[i].sw / free else 1;
    }

    /// Scrolls a wide block sideways so a text range (a find match) is in view.
    pub fn revealX(v: *View, doc: *const dm.Doc, span: dm.Span) void {
        const i = blockAt(doc, span.start) orelse return;
        const it = &v.items[i];
        if (it.sw <= 0) return;
        const b = doc.blocks.items[i];
        var rects: [4]d2d.HitTestMetrics = undefined;
        var x0: f32 = 0;
        var x1: f32 = 0;
        if (it.table) |t| {
            for (doc.cellsOf(b.cells), t.cells) |c, lay| {
                if (span.start < c.text.start or span.start > c.text.start + c.text.len) continue;
                const l = lay orelse return;
                const rr = l.rangeRectsAlloc(std.heap.smp_allocator, span.start - c.text.start, span.len, &rects);
                defer rr.deinit(std.heap.smp_allocator);
                if (rr.items.len == 0) return;
                x0 = it.x + t.col_x[c.col] + theme.cell_pad_x + rr.items[0].left;
                x1 = x0 + rr.items[0].width;
                break;
            } else return;
        } else if (it.text) |l| {
            const rr = l.rangeRectsAlloc(std.heap.smp_allocator, span.start - b.text.start, span.len, &rects);
            defer rr.deinit(std.heap.smp_allocator);
            if (rr.items.len == 0) return;
            x0 = it.tx + rr.items[0].left;
            x1 = x0 + rr.items[0].width;
        } else return;
        const margin: f32 = 24;
        if (x0 - it.sx >= it.x + margin and x1 - it.sx <= it.x + it.w - margin) return; // already in view
        _ = v.setScrollX(i, x0 - it.x - it.w / 3);
    }
};

/// Text of a code-like block (code, raw LaTeX, unparsable math): clipped and shifted when it's
/// wider than the block and scrolled sideways.
fn paintCodeText(rt: *d2d.RenderTarget, res: *const Res, it: Item, t: *TextLayout, span: dm.Span, hl: Highlights, ink: Ink, highlight: bool) void {
    if (it.sw > 0) rt.pushClip(.{ .left = it.x + 2, .top = it.y, .right = it.x + it.w - 2, .bottom = it.y + it.h });
    defer if (it.sw > 0) rt.popClip();
    const x = it.tx - it.sx;
    if (highlight) paintHighlights(rt, res, t, span, x, it.ty, hl);
    rt.drawText(x, it.ty, t, res.brush(ink));
    if (highlight) if (hl.caret) |cpos| paintCaret(rt, res.brush(ink), t, span, cpos, x, it.ty, hl.dpi);
}

fn drawCaretBar(rt: *d2d.RenderTarget, brush: *d2d.SolidColorBrush, x: f32, y: f32, h: f32, dpi: f32) void {
    const scale = @max(1.0, dpi / 96.0);
    const w_px = @max(1.0, @round(1.5 * scale));
    const cw = w_px / scale;
    const cx = @round(x * scale) / scale;
    rt.fillRect(.{ .left = cx, .top = y, .right = cx + cw, .bottom = y + @max(h, 4) }, brush);
}

fn paintCaret(rt: *d2d.RenderTarget, brush: *d2d.SolidColorBrush, lay: *TextLayout, span: dm.Span, pos: u32, x: f32, y: f32, dpi: f32) void {
    if (pos < span.start or pos > span.start + span.len) return;
    const cp = lay.caretPos(pos - span.start) orelse return;
    drawCaretBar(rt, brush, x + cp.x, y + cp.y, cp.h, dpi);
}

/// Layout width for text that shouldn't wrap (code): wide blocks scroll instead.
const no_wrap: f32 = 1e5;

/// Lines a text needs at a width, from an average character width (line breaks count).
fn estLines(text: []const u16, width: f32, cw: f32) f32 {
    const per = @max(1, @floor(width / cw));
    var lines: f32 = 0;
    var seg: f32 = 0;
    for (text) |c| {
        if (c == 0x2028 or c == '\n') {
            lines += @max(1, @ceil(seg / per));
            seg = 0;
        } else seg += 1;
    }
    return lines + @max(1, @ceil(seg / per));
}

/// Average character widths of the body and code fonts, from a sample sentence.
fn calibrate(res: *Res) Est {
    const sample = L("The quick brown fox jumps over the lazy dog, then five wizards box quickly at noon.");
    const n: f32 = @floatFromInt(sample.len);
    var e: Est = .{ .cw = res.size() * 0.5, .mono_cw = res.codeSize() * 0.6 };
    if (res.body) |f| if (res.dw.createTextLayout(sample, f, 100000)) |l| {
        e.cw = l.metrics().width / n;
        d2d.release(l);
    };
    if (res.code) |f| if (res.dw.createTextLayout(sample, f, 100000)) |l| {
        e.mono_cw = l.metrics().width / n;
        d2d.release(l);
    };
    return e;
}

/// The block whose text holds a position (table blocks: their cells).
fn blockAt(doc: *const dm.Doc, pos: u32) ?usize {
    for (doc.blocks.items, 0..) |b, i| {
        if (!dm.Doc.isTextBlock(b)) continue;
        if (b.kind == .table) {
            const cells = doc.cellsOf(b.cells);
            if (cells.len > 0 and pos >= cells[0].text.start and pos <= cells[cells.len - 1].text.start + cells[cells.len - 1].text.len) return i;
            continue;
        }
        if (pos >= b.text.start and pos <= b.text.start + b.text.len) return i;
    }
    return null;
}

fn snapCaretPos(doc: *const dm.Doc, runs: dm.Span, pos: u32) u32 {
    if (doc.atomicRunAt(runs, pos)) |r| {
        if (pos > r.start and pos < r.start + r.len) {
            return if (pos - r.start >= r.len / 2) r.start + r.len else r.start;
        }
    }
    return pos;
}

const LineMetricsSlice = struct { slice: []d2d.LineMetrics, heap: bool };

fn getLineMetricsSlice(lay: *TextLayout, stack: *[256]d2d.LineMetrics) ?LineMetricsSlice {
    var actual: u32 = 0;
    if (lay.getLineMetrics(stack, &actual)) {
        return .{ .slice = stack[0..actual], .heap = false };
    }
    if (actual == 0) return null;
    const buf = std.heap.page_allocator.alloc(d2d.LineMetrics, actual) catch return null;
    var got: u32 = 0;
    if (!lay.getLineMetrics(buf, &got)) {
        std.heap.page_allocator.free(buf);
        return null;
    }
    return .{ .slice = buf[0..got], .heap = true };
}

fn lineIndexForPos(lines: []const d2d.LineMetrics, rel: u32, text_len: u32) usize {
    var start: u32 = 0;
    for (lines, 0..) |lm, idx| {
        const end = start + lm.length;
        if (rel < end or idx + 1 == lines.len) return idx;
        start = end;
    }
    _ = text_len;
    return lines.len -| 1;
}

fn lineBounds(lines: []const d2d.LineMetrics, line_idx: usize, text_len: u32) struct { start: u32, end_caret: u32 } {
    var start: u32 = 0;
    for (lines[0..line_idx]) |lm| start += lm.length;
    const lm = lines[line_idx];
    const end_caret = if (lm.newline_length > 0)
        start + (lm.length -| lm.newline_length)
    else if (line_idx + 1 < lines.len)
        start + (lm.length -| lm.trailing_whitespace_length)
    else
        text_len;
    return .{ .start = start, .end_caret = @max(start, end_caret) };
}

fn hitLineAtX(doc: *const dm.Doc, lay: *TextLayout, span: dm.Span, runs: dm.Span, lines: []const d2d.LineMetrics, line_idx: usize, local_x: f32) u32 {
    const b = lineBounds(lines, line_idx, span.len);
    const cp = lay.caretPos(b.start) orelse return span.start + b.start;
    const raw = lay.positionAt(local_x, cp.y + cp.h * 0.5);
    const clamped = std.math.clamp(raw, b.start, b.end_caret);
    return snapCaretPos(doc, runs, span.start + clamped);
}

fn findCellInRow(cells: []const dm.Cell, target_row: u32, target_col: u32) ?usize {
    var fallback: ?usize = null;
    for (cells, 0..) |c, idx| {
        if (c.row != target_row) continue;
        if (c.col == target_col) return idx;
        fallback = idx;
    }
    return fallback;
}

fn closestCellInRowByX(cells: []const dm.Cell, it: Item, t: *const Table, target_row: u32, target_x: f32) ?usize {
    var best_idx: ?usize = null;
    var best_dist: f32 = std.math.floatMax(f32);
    for (cells, 0..) |c, idx| {
        if (c.row != target_row or c.col + 1 >= t.col_x.len) continue;
        const x0 = it.x - it.sx + t.col_x[c.col];
        const x1 = it.x - it.sx + t.col_x[c.col + 1];
        const dist = if (target_x < x0) x0 - target_x else if (target_x > x1) target_x - x1 else 0;
        if (dist < best_dist) {
            best_dist = dist;
            best_idx = idx;
        }
    }
    return best_idx;
}

/// Vertical offset for a list marker so it sits on the block's first baseline (lines with
/// inline formulas can have a different baseline from plain text).
fn markerShift(b: dm.Block, it: Item, res: *const Res) f32 {
    const m = it.marker orelse return 0;
    if (it.formula) |f| return it.fy - it.y + f.ascent - m.firstBaseline();
    return switch (b.kind) {
        .paragraph, .heading => if (it.text) |t| t.firstBaseline() - m.firstBaseline() else 0,
        .code, .math, .raw => theme.code_pad * res.zoom - 2,
        else => 0,
    };
}

fn firstLineBaseline(b: dm.Block, it: Item, res: *const Res) f32 {
    if (it.formula) |f| return it.fy + f.ascent;
    return switch (b.kind) {
        .paragraph, .heading => blk: {
            if (it.text) |t| {
                const fb = t.firstBaseline();
                if (fb > 0) break :blk it.ty + fb;
            }
            break :blk it.ty + res.size() * res.style.line_height * 0.8;
        },
        .code, .math, .raw => blk: {
            if (it.text) |t| {
                const fb = t.firstBaseline();
                if (fb > 0) break :blk it.ty + fb;
            }
            break :blk it.ty + theme.code_pad * res.zoom + res.codeSize() * 1.45 * 0.8;
        },
        .images, .table, .hr => it.y + @min(it.h, res.size() * res.style.line_height) * 0.8,
    };
}

fn createCheckPath(fac: *d2d.Factory) ?*d2d.PathGeometry {
    const path = fac.createPath() orelse return null;
    const sink = path.open() orelse {
        d2d.release(path);
        return null;
    };
    sink.vtbl.BeginFigure(sink, .{ .x = 0.24, .y = 0.52 }, d2d.FIGURE_BEGIN_HOLLOW);
    sink.vtbl.AddLine(sink, .{ .x = 0.43, .y = 0.71 });
    sink.vtbl.AddLine(sink, .{ .x = 0.77, .y = 0.30 });
    sink.vtbl.EndFigure(sink, d2d.FIGURE_END_OPEN);
    const hr = sink.vtbl.Close(sink);
    d2d.release(sink);
    if (!d2d.succeeded(hr)) {
        d2d.release(path);
        return null;
    }
    return path;
}

fn checkboxBox(res: *const Res, it: Item, dpi: f32) d2d.RectF {
    const s = res.size();
    const scale = @max(1.0, dpi / 96.0);
    const size = @max(8.0, @round(s * 0.875 * scale)) / scale;
    const gap = 8.0 * res.zoom;
    const baseline_y = if (it.live) it.y + it.marker_dy else it.y + s * res.style.line_height * 0.8;
    const cy = baseline_y - 0.36 * s;
    const left = @round((it.x - gap - size) * scale) / scale;
    const top = @round((cy - size * 0.5) * scale) / scale;
    return .{ .left = left, .top = top, .right = left + size, .bottom = top + size };
}

fn paintCheckbox(rt: *d2d.RenderTarget, res: *const Res, it: Item, checked: bool, hovered: bool, dpi: f32) void {
    const r = checkboxBox(res, it, dpi);
    const size = r.right - r.left;
    const scale = @max(1.0, dpi / 96.0);
    const radius = @max(2.0, @round(size * 0.22 * scale) / scale);
    const stroke = @max(1.0, @round(1.25 * res.zoom * scale)) / scale;

    if (hovered) if (res.scratch) |sb| {
        const c = res.palette.get(.checkbox_fill);
        sb.setColor(.{ .r = c.r, .g = c.g, .b = c.b, .a = if (checked) 0.22 else 0.16 });
        const halo = @max(2.0, @round(2.5 * res.zoom * scale) / scale);
        rt.fillRoundedRect(.{
            .left = r.left - halo,
            .top = r.top - halo,
            .right = r.right + halo,
            .bottom = r.bottom + halo,
        }, radius + halo * 0.6, sb);
    };

    if (checked) {
        rt.fillRoundedRect(r, radius, res.brush(.checkbox_fill));
        const check_w = @max(1.5 / scale, @round(size * 0.145 * scale) / scale);
        const cb = res.brush(.checkbox_check);
        if (res.check_path) |cp| {
            const prev = rt.getTransform();
            const xf = d2d.Matrix3x2F.mul(
                d2d.Matrix3x2F.scaling(size, size),
                d2d.Matrix3x2F.mul(d2d.Matrix3x2F.translation(r.left, r.top), prev),
            );
            rt.setTransform(xf);
            rt.drawGeometry(cp, cb, check_w / size, res.check_stroke);
            rt.setTransform(prev);
        } else {
            const p0: d2d.Point2F = .{ .x = r.left + size * 0.24, .y = r.top + size * 0.52 };
            const p1: d2d.Point2F = .{ .x = r.left + size * 0.43, .y = r.top + size * 0.71 };
            const p2: d2d.Point2F = .{ .x = r.left + size * 0.77, .y = r.top + size * 0.30 };
            rt.drawStyledLine(p0, p1, cb, check_w, res.check_stroke);
            rt.drawStyledLine(p1, p2, cb, check_w, res.check_stroke);
        }
    } else {
        rt.fillRoundedRect(r, radius, res.brush(if (hovered) .checkbox_hover else .checkbox_bg));
        const half = stroke * 0.5;
        const sr: d2d.RectF = .{
            .left = r.left + half,
            .top = r.top + half,
            .right = r.right - half,
            .bottom = r.bottom - half,
        };
        rt.drawRoundedRect(sr, @max(1.0, radius - half), res.brush(if (hovered) .checkbox_fill else .checkbox_border), stroke);
    }
}

/// Find matches and the selection behind a text layout whose text is `span` of doc.text.
fn paintHighlights(rt: *d2d.RenderTarget, res: *const Res, lay: *TextLayout, span: dm.Span, x: f32, y: f32, hl: Highlights) void {
    const end = span.start + span.len;
    if (hl.matches.len > 0) {
        var lo: usize = 0;
        var hi: usize = hl.matches.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (hl.matches[mid].start < span.start) lo = mid + 1 else hi = mid;
        }
        while (lo < hl.matches.len and hl.matches[lo].start < end) : (lo += 1) {
            const m = hl.matches[lo];
            fillRange(rt, res.brush(if (hl.current == lo) .find_current else .find_match), lay, span, m.start, m.start + m.len, x, y);
        }
    }
    if (hl.sel_b > hl.sel_a) fillRange(rt, res.brush(.selection), lay, span, hl.sel_a, hl.sel_b, x, y);
}

fn fillRange(rt: *d2d.RenderTarget, brush: *d2d.SolidColorBrush, lay: *TextLayout, span: dm.Span, a: u32, b: u32, x: f32, y: f32) void {
    const lo = @max(a, span.start);
    const hi = @min(b, span.start + span.len);
    if (hi <= lo) return;
    var rects: [64]d2d.HitTestMetrics = undefined;
    const rr = lay.rangeRectsAlloc(std.heap.smp_allocator, lo - span.start, hi - lo, &rects);
    defer rr.deinit(std.heap.smp_allocator);
    for (rr.items) |m| {
        rt.fillRect(.{ .left = x + m.left, .top = y + m.top, .right = x + m.left + @max(m.width, 3), .bottom = y + m.top + m.height }, brush);
    }
}

/// Highlight for something that is selected or matched as a whole (a display formula).
fn wholeHighlight(span: dm.Span, hl: Highlights) ?Ink {
    const end = span.start + span.len;
    for (hl.matches, 0..) |m, k| if (m.start >= span.start and m.start < end) return if (hl.current == k) .find_current else .find_match;
    if (hl.sel_b > hl.sel_a and hl.sel_a < end and hl.sel_b > span.start) return .selection;
    return null;
}

fn paintInlineCode(rt: *d2d.RenderTarget, res: *const Res, doc: *const dm.Doc, runs: dm.Span, base: u32, t: *TextLayout, x: f32, y: f32) void {
    for (doc.runsOf(runs)) |r| {
        if (!r.style.code or r.len == 0) continue;
        var rects: [16]d2d.HitTestMetrics = undefined;
        const rr = t.rangeRectsAlloc(std.heap.smp_allocator, r.start - base, r.len, &rects);
        defer rr.deinit(std.heap.smp_allocator);
        for (rr.items) |m| {
            rt.fillRoundedRect(.{
                .left = x + m.left - 3,
                .top = y + m.top + 2,
                .right = x + m.left + m.width + 3,
                .bottom = y + m.top + m.height - 1,
            }, 4, res.brush(.inline_bg));
        }
    }
}

fn paintTable(rt: *d2d.RenderTarget, res: *const Res, doc: *const dm.Doc, b: dm.Block, it: Item, t: *const Table, hl: Highlights) void {
    const nrows = t.row_y.len - 1;
    const right = it.x + t.col_x[t.col_x.len - 1];
    var r: usize = 0;
    while (r < nrows) : (r += 1) {
        const ink: ?Ink = if (r == 0) .table_head else if (r % 2 == 0) .table_alt else null;
        if (ink) |k| rt.fillRect(.{ .left = it.x, .top = it.y + t.row_y[r], .right = right, .bottom = it.y + t.row_y[r + 1] }, res.brush(k));
    }
    const border = res.brush(.table_border);
    for (t.row_y) |ry| rt.drawLine(.{ .x = it.x, .y = it.y + ry }, .{ .x = right, .y = it.y + ry }, border, 1);
    const bottom = it.y + t.row_y[nrows]; // not it.h: that includes room for a scrollbar
    for (t.col_x) |cx| rt.drawLine(.{ .x = it.x + cx, .y = it.y }, .{ .x = it.x + cx, .y = bottom }, border, 1);
    for (doc.cellsOf(b.cells), t.cells) |c, lay| {
        const l = lay orelse continue;
        const x = it.x + t.col_x[c.col] + theme.cell_pad_x;
        const y = it.y + t.row_y[c.row] + theme.cell_pad_y;
        paintInlineCode(rt, res, doc, c.runs, c.text.start, l, x, y);
        paintHighlights(rt, res, l, c.text, x, y, hl);
        rt.drawText(x, y, l, res.brush(.text));
        if (hl.caret) |cpos| paintCaret(rt, res.brush(.text), l, c.text, cpos, x, y, hl.dpi);
    }
}

/// Top of the copy of a table's header row (row 0) that sticks to the top of the view while
/// the table's top is above it (`view_top`, document coordinates), or null when the real header
/// shows. Near the table's end the copy slides up with the last row rather than covering what follows.
fn stickyHead(it: Item, t: *const Table, view_top: f32) ?f32 {
    const nrows = t.row_y.len -| 1;
    if (nrows < 2) return null; // nothing under the header to keep it for
    const head_top = it.y + t.row_y[0];
    const head_h = t.row_y[1] - t.row_y[0];
    const body_end = it.y + t.row_y[nrows];
    if (view_top <= head_top or view_top >= body_end) return null;
    return @min(view_top, body_end - head_h);
}

/// The sticky copy of a table's header row, drawn at `y` (see `stickyHead`).
fn paintStickyHead(rt: *d2d.RenderTarget, res: *const Res, doc: *const dm.Doc, b: dm.Block, it: Item, t: *const Table, y: f32, hl: Highlights) void {
    const head_h = t.row_y[1] - t.row_y[0];
    const x0 = it.x - it.sx;
    const right = x0 + t.col_x[t.col_x.len - 1];
    // A faint shadow under it, so it reads as floating over the rows.
    if (res.scratch) |sh| {
        var c = res.palette.get(.text);
        var k: f32 = 0;
        while (k < 3) : (k += 1) {
            c.a = 0.07 * (3 - k) / 3;
            sh.setColor(c);
            rt.fillRect(.{ .left = @max(x0, it.x), .top = y + head_h + k, .right = @min(right, it.x + it.w), .bottom = y + head_h + k + 1 }, sh);
        }
    }
    rt.pushClip(.{ .left = it.x - 1, .top = y, .right = it.x + it.w + 1, .bottom = y + head_h + 1 });
    defer rt.popClip();
    const row: d2d.RectF = .{ .left = x0, .top = y, .right = right, .bottom = y + head_h };
    rt.fillRect(row, res.brush(.bg)); // the header tint may be translucent
    rt.fillRect(row, res.brush(.table_head));
    const border = res.brush(.table_border);
    rt.drawLine(.{ .x = x0, .y = y }, .{ .x = right, .y = y }, border, 1);
    rt.drawLine(.{ .x = x0, .y = y + head_h }, .{ .x = right, .y = y + head_h }, border, 1);
    for (t.col_x) |cx| rt.drawLine(.{ .x = x0 + cx, .y = y }, .{ .x = x0 + cx, .y = y + head_h }, border, 1);
    for (doc.cellsOf(b.cells), t.cells) |c, lay| {
        if (c.row != 0) continue;
        const l = lay orelse continue;
        const tx = x0 + t.col_x[c.col] + theme.cell_pad_x;
        const ty = y + theme.cell_pad_y;
        paintInlineCode(rt, res, doc, c.runs, c.text.start, l, tx, ty);
        paintHighlights(rt, res, l, c.text, tx, ty, hl);
        rt.drawText(tx, ty, l, res.brush(.text));
        if (hl.caret) |cpos| paintCaret(rt, res.brush(.text), l, c.text, cpos, tx, ty, hl.dpi);
    }
}

fn makeText(res: *Res, doc: *const dm.Doc, text: dm.Span, runs: dm.Span, fmt: ?*TextFormat, width: f32, base_size: f32) ?*TextLayout {
    var f = fmt orelse return null;
    // Body text with inline math or pictures uses proportional line spacing, so tall ones get room.
    if (f == res.body) for (doc.runsOf(runs)) |r| if (r.style.math or r.style.image) {
        f = res.body_math orelse f;
        break;
    };
    const lay = res.dw.createTextLayout(doc.slice(text), f, @max(width, 1)) orelse return null;
    for (doc.runsOf(runs)) |r| {
        if (r.len == 0) continue;
        const range: d2d.TextRange = .{ .start = r.start - text.start, .length = r.len };
        if (r.style.bold) lay.setWeight(d2d.FONT_WEIGHT_BOLD, range);
        if (r.style.italic or r.style.image) lay.setItalic(range);
        if (r.style.strike) lay.setStrike(range);
        if (r.style.underline) lay.setUnderline(range);
        if (r.style.code) {
            lay.setFamily(res.monoFont(), range);
            lay.setSize(base_size * res.style.code_scale, range);
            lay.setBrush(res.brush(.code), range);
        }
        if (r.style.math) {
            if (math.getAt(doc.text.items[r.start..][0..r.len], base_size * res.style.math_scale, r.style.display, r.start)) |formula| {
                lay.setInline(&formula.obj, range);
            } else {
                // Not valid LaTeX (for qwire): show the source, marked as an error.
                lay.setFamily(res.monoFont(), range);
                lay.setSize(base_size * res.style.code_scale, range);
                lay.setBrush(res.brush(.link_broken), range);
            }
        }
        if (r.style.link and r.link != dm.no_link) {
            const l = doc.links.items[r.link];
            if (l.broken) {
                lay.setBrush(res.brush(.link_broken), range);
                if (!r.style.icon) lay.setUnderline(range);
            } else {
                lay.setBrush(res.brush(if (l.kind.leaves()) .link_out else .link), range);
            }
        }
        if (r.style.icon) lay.setSize(base_size * 0.85, range);
    }
    placeInlineImages(res, doc, text, lay, width);
    return lay;
}

// ---------------------------------------------------------------- images inside text

/// Set during View.build / View.paint for the inline image objects.
var layout_imgs: ?*const images.Store = null;
var layout_arena: ?std.mem.Allocator = null;
var img_paint: ?struct { rt: *d2d.RenderTarget, res: *const Res, imgs: *images.Store } = null;

/// A picture in the text flow: replaces its "[alt]" placeholder, sits on the baseline.
const ImgObj = extern struct {
    obj: d2d.InlineObject = .{ .vtbl = &img_vtbl },
    index: u32, // into doc.images
    w: f32,
    h: f32,
};

/// Swaps each image's "[alt]" text in `text` for the picture, if it can be shown (remote and
/// missing images keep their alt text).
fn placeInlineImages(res: *Res, doc: *const dm.Doc, text: dm.Span, lay: *TextLayout, width: f32) void {
    const imgs = layout_imgs orelse return;
    const a = layout_arena orelse return;
    const end = text.start + text.len;
    for (doc.images.items, 0..) |img, k| {
        if (img.text.start < text.start or img.text.len == 0) continue;
        if (img.text.start + img.text.len > end) break; // images are in text order
        const look = imgs.look(@intCast(k));
        if (!(look.state == .pending or look.state == .ready) or look.w <= 0 or look.h <= 0) continue;
        var iw = look.w * res.zoom;
        var ih = look.h * res.zoom;
        if (iw > width) {
            ih *= width / iw;
            iw = width;
        }
        const o = a.create(ImgObj) catch return;
        o.* = .{ .index = @intCast(k), .w = @round(iw), .h = @round(ih) };
        lay.setInline(&o.obj, .{ .start = img.text.start - text.start, .length = img.text.len });
    }
}

const img_vtbl: d2d.InlineObject.Vtbl = .{
    .unk = .{ .QueryInterface = imgQuery, .AddRef = imgAddRef, .Release = imgRelease },
    .Draw = imgDraw,
    .GetMetrics = imgMetrics,
    .GetOverhangMetrics = imgOverhang,
    .GetBreakConditions = imgBreak,
};

fn imgOf(obj: *d2d.InlineObject) *ImgObj {
    return @fieldParentPtr("obj", obj);
}

fn imgQuery(self: *anyopaque, iid: *const d2d.GUID, out: *?*anyopaque) callconv(.winapi) w32.HRESULT {
    const eq = std.mem.eql;
    if (eq(u8, std.mem.asBytes(iid), std.mem.asBytes(&d2d.InlineObject.iid)) or eq(u8, std.mem.asBytes(iid), std.mem.asBytes(&d2d.IID_IUnknown))) {
        out.* = self;
        return 0;
    }
    out.* = null;
    return @bitCast(@as(u32, 0x80004002)); // E_NOINTERFACE
}
// Lifetime: the view's layout arena (freed after the layouts that use them).
fn imgAddRef(_: *anyopaque) callconv(.winapi) u32 {
    return 1;
}
fn imgRelease(_: *anyopaque) callconv(.winapi) u32 {
    return 1;
}

fn imgDraw(obj: *d2d.InlineObject, _: ?*anyopaque, _: ?*anyopaque, x: f32, y: f32, _: w32.BOOL, _: w32.BOOL, _: ?*anyopaque) callconv(.winapi) w32.HRESULT {
    const ctx = img_paint orelse return 0;
    const o = imgOf(obj);
    const r: d2d.RectF = .{ .left = x, .top = y, .right = x + o.w, .bottom = y + o.h };
    const look = ctx.imgs.look(o.index);
    if (look.bitmap) |bm| {
        ctx.rt.drawBitmap(bm, r);
    } else if (look.svg) {
        ctx.imgs.drawSvg(o.index, ctx.rt, r);
    } else {
        ctx.rt.fillRoundedRect(r, 3, ctx.res.brush(.code_bg)); // still decoding
    }
    return 0;
}

fn imgMetrics(obj: *d2d.InlineObject, m: *d2d.InlineObjectMetrics) callconv(.winapi) w32.HRESULT {
    const o = imgOf(obj);
    m.* = .{ .width = o.w, .height = o.h, .baseline = o.h, .supports_sideways = 0 };
    return 0;
}

fn imgOverhang(_: *d2d.InlineObject, m: *d2d.OverhangMetrics) callconv(.winapi) w32.HRESULT {
    m.* = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
    return 0;
}

fn imgBreak(_: *d2d.InlineObject, before: *u32, after: *u32) callconv(.winapi) w32.HRESULT {
    before.* = 0; // DWRITE_BREAK_CONDITION_NEUTRAL
    after.* = 0;
    return 0;
}

/// A list marker, right-aligned in the indent. One wider than that ("10.") gets a wider box
/// (so it doesn't wrap) starting `dx` further left.
fn makeMarker(res: *Res, m: dm.Marker, dx: *f32) ?*TextLayout {
    var buf: [16]u16 = undefined;
    const text: []const u16 = switch (m) {
        .none => return null,
        .bullet => |depth| switch (depth % 3) {
            0 => L("•"),
            1 => L("◦"),
            else => L("▪"),
        },
        .task => return null,
        .number => |n| blk: {
            var tmp: [16]u8 = undefined;
            const s = std.fmt.bufPrint(&tmp, "{d}.", .{n}) catch "?.";
            for (s, 0..) |c, i| buf[i] = c;
            break :blk buf[0..s.len];
        },
    };
    const f = res.marker orelse return null;
    const lay = res.dw.createTextLayout(text, f, 1000) orelse return null;
    const box = theme.indent * res.zoom - 8;
    const wide = lay.metrics().width + 1;
    lay.setMaxWidth(@max(box, wide));
    dx.* = @min(0, box - wide);
    return lay;
}

fn layoutTable(res: *Res, doc: *const dm.Doc, b: dm.Block, it: *Item, a: std.mem.Allocator) void {
    const cells = doc.cellsOf(b.cells);
    if (cells.len == 0 or b.cols == 0) return;
    var nrows: usize = 0;
    for (cells) |c| nrows = @max(nrows, c.row + 1);
    const ncols: usize = b.cols;

    const t = a.create(Table) catch return;
    t.cells = a.alloc(?*TextLayout, cells.len) catch return;
    t.col_x = a.alloc(f32, ncols + 1) catch return;
    t.row_y = a.alloc(f32, nrows + 1) catch return;
    const natural = a.alloc(f32, ncols) catch return;
    const minimum = a.alloc(f32, ncols) catch return;
    @memset(natural, 0);
    @memset(minimum, 0);

    const s = res.size();
    const px = theme.cell_pad_x;
    const py = theme.cell_pad_y;

    // Measure each cell unconstrained.
    for (cells, t.cells) |c, *slot| {
        slot.* = makeText(res, doc, c.text, c.runs, res.body, 1e5, s);
        const l = slot.* orelse continue;
        if (c.header) l.setWeight(d2d.FONT_WEIGHT_SEMIBOLD, .{ .start = 0, .length = c.text.len });
        if (c.col >= ncols) continue;
        natural[c.col] = @max(natural[c.col], l.metrics().width_incl_trailing + 2 * px);
        minimum[c.col] = @max(minimum[c.col], l.minWidth() + 2 * px);
    }

    // Distribute width: natural if it fits, otherwise shrink, but not below a readable
    // width (a column's natural width up to about 10 em); a table that still doesn't fit
    // scrolls sideways.
    var sum_nat: f32 = 0;
    var sum_min: f32 = 0;
    for (natural, minimum) |n, *m| {
        m.* = @max(m.*, @min(n, 10 * s + 2 * px));
        sum_nat += n;
        sum_min += m.*;
    }
    const avail = it.w;
    t.col_x[0] = 0;
    for (0..ncols) |c| {
        const width = if (sum_nat <= avail or sum_nat <= sum_min)
            natural[c]
        else if (sum_min >= avail)
            minimum[c]
        else
            minimum[c] + (natural[c] - minimum[c]) * (avail - sum_min) / (sum_nat - sum_min);
        t.col_x[c + 1] = t.col_x[c] + @ceil(width);
    }

    // Re-wrap to final widths and size rows.
    const row_h = a.alloc(f32, nrows) catch return;
    @memset(row_h, 0);
    for (cells, t.cells) |c, lay| {
        const l = lay orelse continue;
        if (c.col >= ncols) continue;
        l.setMaxWidth(@max(1, t.col_x[c.col + 1] - t.col_x[c.col] - 2 * px));
        l.setAlignment(switch (c.alignment) {
            .center => d2d.TEXT_ALIGNMENT_CENTER,
            .right => d2d.TEXT_ALIGNMENT_TRAILING,
            else => d2d.TEXT_ALIGNMENT_LEADING,
        });
        row_h[c.row] = @max(row_h[c.row], l.metrics().height + 2 * py);
    }
    t.row_y[0] = 0;
    for (row_h, 0..) |h, r| t.row_y[r + 1] = t.row_y[r] + @ceil(h);

    it.table = t;
    it.h = t.row_y[nrows];
}

const img_gap: f32 = 8;
const alt_pad: f32 = 10;

/// Flows the images of an image block left to right, wrapping into rows. Images are shown
/// at their natural size (1 px = 1 DIP, times zoom), scaled down to fit the width.
/// Whether the lightbox opens image `idx` shown `shown_w` wide: block SVGs always (they're
/// diagrams worth inspecting), raster images only when shrunk below their natural size.
fn zoomable(imgs: *const images.Store, idx: u32, shown_w: f32, zoom: f32) bool {
    if (imgs.isSvgImage(idx)) return true;
    return imgs.isRasterReady(idx) and imgs.look(idx).w * zoom > shown_w + 0.5;
}

fn layoutImages(res: *Res, doc: *const dm.Doc, imgs: *const images.Store, b: dm.Block, it: *Item, a: std.mem.Allocator) void {
    const boxes = a.alloc(ImgBox, b.images.len) catch return;
    var x: f32 = 0;
    var y: f32 = 0;
    var row_h: f32 = 0;
    for (boxes, 0..) |*bx, k| {
        const idx: u32 = b.images.start + @as(u32, @intCast(k));
        const look = imgs.look(idx);
        var bw: f32 = 0;
        var bh: f32 = 0;
        bx.* = .{ .x = 0, .y = 0, .w = 0, .h = 0, .img = idx };
        if ((look.state == .pending or look.state == .ready) and look.w > 0 and look.h > 0) {
            bw = look.w * res.zoom;
            bh = look.h * res.zoom;
            if (bw > it.w) {
                bh *= it.w / bw;
                bw = it.w;
            }
        } else {
            bx.alt = makeAltText(res, doc, doc.images.items[idx], look.state, @min(it.w, 420) - 2 * alt_pad);
            if (bx.alt) |l| {
                const m = l.metrics();
                bw = m.width + 2 * alt_pad;
                bh = m.height + 2 * alt_pad;
            }
        }
        if (x > 0 and x + bw > it.w) {
            x = 0;
            y += row_h + img_gap;
            row_h = 0;
        }
        bx.x = x;
        bx.y = y;
        bx.w = @round(bw);
        bx.h = @round(bh);
        x += bx.w + img_gap;
        row_h = @max(row_h, bx.h);
    }
    it.boxes = boxes;
    it.h = y + row_h;
}

/// "alt text  —  why it isn't shown" (the file name stands in for an empty alt text).
fn makeAltText(res: *Res, doc: *const dm.Doc, img: dm.Image, state: images.State, max_w: f32) ?*TextLayout {
    const f = res.body orelse return null;
    var buf: [600]u16 = undefined;
    var n: usize = 0;
    const alt = doc.slice(img.alt);
    if (alt.len > 0) {
        const take = @min(alt.len, 400);
        @memcpy(buf[0..take], alt[0..take]);
        n = take;
    } else {
        const base = img.src[if (std.mem.lastIndexOfAny(u8, img.src, "/\\")) |i| i + 1 else 0..];
        for (base[0..@min(base.len, 200)]) |c| {
            buf[n] = c; // non-ASCII file names show as Latin-1 here; good enough for a fallback
            n += 1;
        }
    }
    const note: []const u8 = switch (state) {
        .missing => "image not found",
        .remote => "remote image (not loaded)",
        else => "can't display this image",
    };
    const sep = [_]u16{ ' ', ' ', 0x2014, ' ', ' ' };
    @memcpy(buf[n..][0..sep.len], &sep);
    n += sep.len;
    for (note) |c| {
        buf[n] = c;
        n += 1;
    }
    return res.dw.createTextLayout(buf[0..n], f, @max(40, max_w));
}

fn paintImages(rt: *d2d.RenderTarget, res: *const Res, imgs: *images.Store, it: Item) void {
    for (it.boxes) |bx| {
        const r: d2d.RectF = .{ .left = it.x + bx.x, .top = it.y + bx.y, .right = it.x + bx.x + bx.w, .bottom = it.y + bx.y + bx.h };
        const look = imgs.look(bx.img);
        if (look.bitmap) |bm| {
            rt.drawBitmap(bm, r);
        } else if (look.svg) {
            imgs.drawSvg(bx.img, rt, r);
        } else if (bx.alt) |l| {
            rt.fillRoundedRect(r, theme.radius, res.brush(.code_bg));
            rt.drawRoundedRect(r, theme.radius, res.brush(.rule), 1);
            rt.drawText(r.left + alt_pad, r.top + alt_pad, l, res.brush(if (look.state == .missing) .link_broken else .muted));
        } else {
            rt.fillRoundedRect(r, theme.radius, res.brush(.code_bg)); // still decoding
        }
    }
}

test "view caret hit-test, line navigation, and Direct2D caret paint" {
    var d2f: ?*d2d.Factory = null;
    try std.testing.expect(d2d.succeeded(d2d.D2D1CreateFactory(0, &d2d.Factory.iid, null, &d2f)));
    defer d2d.release(d2f.?);

    var dw: ?*d2d.DWriteFactory = null;
    try std.testing.expect(d2d.succeeded(d2d.DWriteCreateFactory(0, &d2d.DWriteFactory.iid, &dw)));
    defer d2d.release(dw.?);

    var res: Res = .{ .dw = dw.?, .mono = L("Consolas") };
    res.buildFormats();
    defer res.releaseFormats();

    const hwnd = w32.CreateWindowExW(0, w32.L("STATIC"), w32.L(""), 0, 0, 0, 500, 400, null, null, null, null) orelse return error.TestUnexpectedResult;
    defer _ = w32.DestroyWindow(hwnd);

    var rt: ?*d2d.RenderTarget = null;
    const hr = d2f.?.vtbl.CreateHwndRenderTarget(d2f.?, &.{ .type = 1, .dpi_x = 96, .dpi_y = 96 }, &.{
        .hwnd = hwnd,
        .size = .{ .width = 500, .height = 400 },
    }, &rt);
    try std.testing.expect(d2d.succeeded(hr));
    defer d2d.release(rt.?);

    res.createBrushes(rt.?, &theme.light);
    defer res.releaseBrushes();

    const src =
        \\First line wraps across a narrow viewport so we can test line movement cleanly.
        \\
        \\```
        \\abc
        \\
        \\defgh
        \\```
        \\
        \\| A | B |
        \\|---|---|
        \\| 1 | 2 |
        \\
    ;
    const doc = try dm.parse(std.testing.allocator, src, .github);
    defer doc.deinit();
    var imgs: images.Store = .{};
    var v: View = .{};
    defer v.release();

    v.build(&res, doc, &imgs, 320, 36);
    var scroll: f32 = 0;
    _ = v.realize(&res, doc, &imgs, &scroll, 36, 400);

    // Clicking blank left margin does NOT hit text.
    try std.testing.expect(v.textPosAt(doc, 2, v.items[0].ty + 4) == null);
    // Clicking directly on text hits a valid position.
    const hit_p = v.textPosAt(doc, v.items[0].tx + 20, v.items[0].ty + 6).?;
    const cr = v.caretRect(doc, hit_p).?;
    try std.testing.expect(cr.h > 4);

    // Home / End on first visual line of wrapped paragraph.
    const b0 = doc.blocks.items[0].text;
    const home0 = v.lineEdge(&res, doc, &imgs, b0.start + 5, .home);
    try std.testing.expectEqual(b0.start, home0);
    const end0 = v.lineEdge(&res, doc, &imgs, b0.start, .end);
    try std.testing.expect(end0 > b0.start and end0 < b0.start + b0.len);

    // Down from line 0 -> line 1 in wrapped paragraph, preserving X.
    const tx = v.caretRect(doc, b0.start + 5).?.x;
    const down1 = v.moveLine(&res, doc, &imgs, b0.start + 5, .down, tx);
    try std.testing.expect(down1 > end0);
    const up0 = v.moveLine(&res, doc, &imgs, down1, .up, tx);
    try std.testing.expect(up0 <= end0);

    // Code block with empty line in the middle ("abc\n\ndefgh"): target X preserved across blank line.
    const code = doc.blocks.items[1].text;
    const code_col2 = code.start + 2; // 'c' in "abc"
    const code_tx = v.caretRect(doc, code_col2).?.x;
    const blank_pos = v.moveLine(&res, doc, &imgs, code_col2, .down, code_tx);
    try std.testing.expectEqual(code.start + 4, blank_pos); // empty line between \n and \n
    const line3_pos = v.moveLine(&res, doc, &imgs, blank_pos, .down, code_tx);
    try std.testing.expect(line3_pos >= code.start + 5 + 1 and line3_pos <= code.start + code.len);

    // Table column movement: row 0 col 1 ("B") -> Down -> row 1 col 1 ("2").
    const tbl = doc.blocks.items[2];
    const cell_b = doc.cellsOf(tbl.cells)[1];
    const cell_2 = doc.cellsOf(tbl.cells)[3];
    const tbl_tx = v.caretRect(doc, cell_b.text.start).?.x;
    const moved_cell = v.moveLine(&res, doc, &imgs, cell_b.text.start, .down, tbl_tx);
    try std.testing.expect(moved_cell >= cell_2.text.start and moved_cell <= cell_2.text.start + cell_2.text.len);

    // firstVisibleLineStart skips scrolled-past lines without jumping backward.
    const vis0 = v.firstVisibleLineStart(&res, doc, &imgs, 0, 400).?;
    try std.testing.expectEqual(b0.start, vis0);
    const mid_b0 = v.items[0].y + v.items[0].h - 6;
    const vis_scrolled = v.firstVisibleLineStart(&res, doc, &imgs, mid_b0, mid_b0 + 400).?;
    try std.testing.expect(vis_scrolled > b0.start);

    // Paint with active caret and selection succeeds in Direct2D.
    rt.?.beginDraw();
    rt.?.clear(theme.light.get(.bg));
    v.paint(rt.?, &res, doc, &imgs, .{
        .sel_a = b0.start,
        .sel_b = b0.start + 5,
        .caret = hit_p,
        .dpi = 144,
    }, 0, 0, 400);
    try std.testing.expect(d2d.succeeded(rt.?.endDraw()));
}

test "view checkbox hit-testing and vector Direct2D rendering" {
    var d2f: ?*d2d.Factory = null;
    try std.testing.expect(d2d.succeeded(d2d.D2D1CreateFactory(0, &d2d.Factory.iid, null, &d2f)));
    defer d2d.release(d2f.?);

    var dw: ?*d2d.DWriteFactory = null;
    try std.testing.expect(d2d.succeeded(d2d.DWriteCreateFactory(0, &d2d.DWriteFactory.iid, &dw)));
    defer d2d.release(dw.?);

    var res: Res = .{ .dw = dw.?, .mono = L("Consolas") };
    res.buildFormats();
    defer res.releaseFormats();

    const hwnd = w32.CreateWindowExW(0, w32.L("STATIC"), w32.L(""), 0, 0, 0, 500, 400, null, null, null, null) orelse return error.TestUnexpectedResult;
    defer _ = w32.DestroyWindow(hwnd);

    var rt: ?*d2d.RenderTarget = null;
    const hr = d2f.?.vtbl.CreateHwndRenderTarget(d2f.?, &.{ .type = 1, .dpi_x = 96, .dpi_y = 96 }, &.{
        .hwnd = hwnd,
        .size = .{ .width = 500, .height = 400 },
    }, &rt);
    try std.testing.expect(d2d.succeeded(hr));
    defer d2d.release(rt.?);

    res.createBrushes(rt.?, &theme.light);
    defer res.releaseBrushes();
    try std.testing.expect(res.check_stroke != null);
    try std.testing.expect(res.check_path != null);

    const src =
        \\- [ ] Open item
        \\  - [x] Nested checked item
        \\> - [ ] Blockquoted task
        \\- Plain bullet
        \\
    ;
    const doc = try dm.parse(std.testing.allocator, src, .github);
    defer doc.deinit();
    var imgs: images.Store = .{};
    var v: View = .{};
    defer v.release();

    v.build(&res, doc, &imgs, 480, 36);
    var scroll: f32 = 0;
    _ = v.realize(&res, doc, &imgs, &scroll, 36, 400);

    // Hit-test each checkbox center, and ensure text to the right & plain bullets miss.
    for (0..3) |bi| {
        const box = checkboxBox(&res, v.items[bi], 96);
        const cx = (box.left + box.right) * 0.5;
        const cy = (box.top + box.bottom) * 0.5;
        try std.testing.expectEqual(@as(?usize, bi), v.checkboxAt(&res, doc, cx, cy));
        try std.testing.expectEqual(@as(?usize, null), v.checkboxAt(&res, doc, v.items[bi].tx + 12, cy));
    }
    try std.testing.expectEqual(@as(?usize, null), v.checkboxAt(&res, doc, v.items[3].x - 14, v.items[3].y + 8));

    // Render light & dark palettes with hover at 96 and 144 DPI.
    for ([_]*const theme.Palette{ &theme.light, &theme.dark }) |pal| {
        res.setPalette(pal);
        v.checkbox_hover = 0;
        for ([_]f32{ 96, 144 }) |dpi| {
            rt.?.beginDraw();
            rt.?.clear(pal.get(.bg));
            v.paint(rt.?, &res, doc, &imgs, .{ .dpi = dpi }, 0, 0, 400);
            try std.testing.expect(d2d.succeeded(rt.?.endDraw()));
        }
    }
}

test "view paints block and inline SVGs directly onto Direct2D across zooms and device loss" {
    var d2f: ?*d2d.Factory = null;
    try std.testing.expect(d2d.succeeded(d2d.D2D1CreateFactory(0, &d2d.Factory.iid, null, &d2f)));
    defer d2d.release(d2f.?);

    var dw: ?*d2d.DWriteFactory = null;
    try std.testing.expect(d2d.succeeded(d2d.DWriteCreateFactory(0, &d2d.DWriteFactory.iid, &dw)));
    defer d2d.release(dw.?);

    var res: Res = .{ .dw = dw.?, .mono = L("Consolas") };
    res.buildFormats();
    defer res.releaseFormats();

    const src =
        \\### ![ok](samples/images/ok.svg) Heading with inline SVG
        \\
        \\Inline icon ![ok](samples/images/ok.svg) and badge ![badge](samples/images/badge.svg) in text.
        \\
        \\| Icon | Label |
        \\|---|---|
        \\| ![warn](samples/images/warn.svg) | Table inline SVG |
        \\
        \\![Features](samples/images/features.svg)
        \\
    ;
    const doc = try dm.parse(std.testing.allocator, src, .github);
    defer doc.deinit();

    const resolve = struct {
        fn f(rel: []const u8, buf: []u8) ?[]const u8 {
            if (rel.len > buf.len) return null;
            for (rel, 0..) |c, i| buf[i] = if (c == '/') '\\' else c;
            return buf[0..rel.len];
        }
    }.f;

    var imgs: images.Store = .{};
    defer imgs.deinit();
    imgs.sync(doc, resolve);
    imgs.buildPendingSvgsForTest();
    for (0..doc.images.items.len) |k| {
        const lk = imgs.look(@intCast(k));
        try std.testing.expect(lk.svg and lk.state == .ready);
    }

    const hwnd = w32.CreateWindowExW(0, w32.L("STATIC"), w32.L(""), 0, 0, 0, 700, 600, null, null, null, null) orelse return error.TestUnexpectedResult;
    defer _ = w32.DestroyWindow(hwnd);

    for ([_]u32{ 0, 1 }) |rt_type| {
        var rt: ?*d2d.RenderTarget = null;
        const hr = d2f.?.vtbl.CreateHwndRenderTarget(d2f.?, &.{ .type = rt_type, .dpi_x = 144, .dpi_y = 144 }, &.{
            .hwnd = hwnd,
            .size = .{ .width = 700, .height = 600 },
        }, &rt);
        try std.testing.expect(d2d.succeeded(hr));
        defer d2d.release(rt.?);

        res.createBrushes(rt.?, &theme.light);
        defer res.releaseBrushes();

        for ([_]f32{ 1.0, 1.8 }) |zoom| {
            res.zoom = zoom;
            res.buildFormats();
            var v: View = .{};
            defer v.release();
            v.build(&res, doc, &imgs, 680, 36);
            var scroll: f32 = 0;
            _ = v.realize(&res, doc, &imgs, &scroll, 36, 600);

            // Last block is the block-level SVG (features.svg): blockZoomableAt hits its box, misses margin & inline text.
            const img_blk = v.items[v.items.len - 1];
            const bx = img_blk.boxes[0];
            try std.testing.expectEqual(@as(?u32, bx.img), v.blockZoomableAt(doc, &imgs, zoom, img_blk.x + bx.x + 10, img_blk.y + bx.y + 10));
            try std.testing.expectEqual(@as(?u32, null), v.blockZoomableAt(doc, &imgs, zoom, 2, img_blk.y + 10));
            try std.testing.expectEqual(@as(?u32, null), v.blockZoomableAt(doc, &imgs, zoom, v.items[1].tx + 5, v.items[1].ty + 5));

            rt.?.beginDraw();
            rt.?.clear(theme.light.get(.bg));
            v.paint(rt.?, &res, doc, &imgs, .{ .dpi = 144 }, 0, 0, 600);
            try std.testing.expect(d2d.succeeded(rt.?.endDraw()));
        }
        imgs.releaseBitmaps();
    }
}

test "sticky table header: where it shows and how it slides out" {
    var col_x = [_]f32{ 0, 100 };
    var row_y = [_]f32{ 0, 30, 60, 90, 120 };
    var t: Table = .{ .col_x = &col_x, .row_y = &row_y, .cells = &.{} };
    const it: Item = .{ .y = 1000, .h = 120 };
    // View top above the table, or at its header: the real header shows.
    try std.testing.expectEqual(@as(?f32, null), stickyHead(it, &t, 900));
    try std.testing.expectEqual(@as(?f32, null), stickyHead(it, &t, 1000));
    // Inside: sticks to the view top.
    try std.testing.expectEqual(@as(?f32, 1040), stickyHead(it, &t, 1040));
    // Near the end: slides up with the last row (never below 120 - 30).
    try std.testing.expectEqual(@as(?f32, 1090), stickyHead(it, &t, 1100));
    // Past the table: gone.
    try std.testing.expectEqual(@as(?f32, null), stickyHead(it, &t, 1120));
    // A table with only a header row has nothing to keep it for.
    var one_row = [_]f32{ 0, 30 };
    t.row_y = &one_row;
    try std.testing.expectEqual(@as(?f32, null), stickyHead(it, &t, 1010));
}

test "horizontal scrollbar floats at the view bottom while the block's end is below it" {
    const it: Item = .{ .x = 0, .y = 1000, .w = 400, .h = 2000, .sw = 400 };
    // Block bottom visible: at its own bottom edge.
    const home = hbar(it, 4000).?;
    try std.testing.expect(!home.floating);
    try std.testing.expectEqual(@as(f32, 3000 - 4 - bar_h), home.track.top);
    // Block runs past the view: pinned to the view bottom.
    const pinned = hbar(it, 1500).?;
    try std.testing.expect(pinned.floating);
    try std.testing.expectEqual(@as(f32, 1500 - 6 - bar_h), pinned.track.top);
    // Only the block's top sliver shows: not yet.
    try std.testing.expect(!hbar(it, 1010).?.floating);
    // Narrow blocks have none.
    try std.testing.expectEqual(@as(?HBar, null), hbar(.{ .w = 400 }, 1500));
}
