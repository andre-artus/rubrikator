//! LaTeX math via qwire (pure Zig + OpenType MATH + Direct2D/DirectWrite). A formula is
//! typeset once into a `qdraw.Drawing` and replayed directly onto the window's Direct2D
//! device context.
//!
//! Formulas (and any diagnostics they produce) are kept in a cache keyed by (source, size,
//! style), so relayouts and live reloads don't re-typeset; `beginBuild`/`endBuild` drop
//! entries a layout no longer uses.

const std = @import("std");
const w = @import("win32.zig");
const d2d = @import("d2d.zig");
const qmath = @import("qmath");
const qdraw = @import("qdraw");
const qdiag = @import("qdiag");
const qwin = @import("qwin");
const dm = @import("doc.zig");
const warnings = @import("warnings.zig");

const gpa = std.heap.smp_allocator;

/// Sentinel foreground colour passed to `qmath.typeset`: any command carrying this colour
/// is recoloured to the block's/theme's foreground at draw time, while explicit `\color` /
/// `\textcolor` / `\definecolor` values keep their own colours.
const default_fg: qdraw.Color = .{ .r = -1, .g = -1, .b = -1, .a = 1 };

const IID_ID2D1DeviceContext = qwin.base.GUID.parse("e8f7fe7a-191c-466d-ad95-975678bda998");

// ---------------------------------------------------------------- state

var dwrite: ?*d2d.DWriteFactory = null;
var mono_buf: [128]u8 = undefined;
var mono_utf8: []const u8 = "Consolas";
var font_pairs: [1]qmath.FontPair = undefined;
var ctx: ?qmath.Context = null;
var ctx_failed: bool = false;

pub const MacroSource = struct {
    /// Display name for diagnostics (e.g. "macros.tex", "../shared.tex", or "header-includes").
    name: []const u8,
    /// Optional resolved full path for clipboard copy.
    path: []const u8 = "",
    bytes: []const u8,
    /// Optional 1-based line number in the originating file for each `\n`-separated line of
    /// `bytes` (used for front-matter `header-includes` so errors report the actual `.md` line).
    line_numbers: []const u32 = &.{},
};

const DiagRecord = struct {
    origin: []const u8 = "",
    file: []const u8 = "",
    kind: qdiag.Kind,
    location: qdiag.Location,
    message: []const u8,
    fallback: []const u8,
};

const CacheEntry = struct {
    formula: ?*Formula = null,
    diags: []DiagRecord = &.{},
    first_block: ?u32 = null,
    used: u32 = 0,

    fn deinit(e: *CacheEntry) void {
        if (e.formula) |f| f.deinit();
        freeDiags(e.diags);
        gpa.destroy(e);
    }
};

const SiteUse = struct {
    /// Unique UTF-16 start offset in `Doc.text` (dedups re-measured lazy blocks and gives document order).
    text_start: u32,
    cache_key: u64,
    block: ?u32,
    trim_lines: u32,
    trim_cols: u32,
};

var cache: std.AutoHashMapUnmanaged(u64, *CacheEntry) = .empty;
var site_uses: std.AutoHashMapUnmanaged(u32, SiteUse) = .empty;
var generation: u32 = 0;
var current_block: ?u32 = null;

var active_font_buf: [128]u8 = undefined;
var active_font: []const u8 = "Cambria Math";
var active_macros: ?qmath.Macros = null;
var preamble_diags: []DiagRecord = &.{};
var config_sig: u64 = 0;

pub fn setup(dw: *d2d.DWriteFactory, mono: w.WSTR) void {
    dwrite = dw;
    const span = std.mem.span(mono);
    var out_len: usize = 0;
    var it = std.unicode.Utf16LeIterator.init(span);
    while (it.nextCodepoint() catch null) |cp| {
        var tmp: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &tmp) catch continue;
        if (out_len + n > mono_buf.len) break;
        @memcpy(mono_buf[out_len..][0..n], tmp[0..n]);
        out_len += n;
    }
    if (out_len > 0) mono_utf8 = mono_buf[0..out_len];
}

fn ensureContext() ?*qmath.Context {
    if (ctx) |*c| return c;
    if (ctx_failed) return null;
    font_pairs = .{.{
        .math_font = "Cambria Math",
        .text_font = "Cambria",
        .sans_font = "Segoe UI",
        .mono_font = mono_utf8,
    }};
    ctx = qmath.Context.init(gpa, .{
        .dwrite = if (dwrite) |dw| @ptrCast(dw) else null,
        .text_pairs = &font_pairs,
    }) catch {
        ctx_failed = true;
        return null;
    };
    return &ctx.?;
}

// ---------------------------------------------------------------- formulas

pub const Formula = struct {
    /// Lets the formula sit in DirectWrite's text flow (see `inline_vtbl`).
    obj: d2d.InlineObject = .{ .vtbl = &inline_vtbl },
    inner: qmath.Formula,
    /// Indices into `inner.drawing.commands` that use the default (theme) foreground colour.
    default_cmds: []u32,
    last_fg: qdraw.Color = default_fg,
    width: f32,
    ascent: f32, // above the baseline
    depth: f32, // below the baseline

    pub fn height(f: *const Formula) f32 {
        return f.ascent + f.depth;
    }

    fn deinit(f: *Formula) void {
        gpa.free(f.default_cmds);
        f.inner.deinit();
        gpa.destroy(f);
    }
};

/// Records which document block is currently being measured so warnings can jump to it.
pub fn setBlock(block: ?u32) void {
    current_block = block;
}

/// Call before a layout pass; entries not requested during the pass are freed by `endBuild`.
pub fn beginBuild() void {
    generation +%= 1;
    site_uses.clearRetainingCapacity();
    var it = cache.valueIterator();
    while (it.next()) |e| e.*.first_block = null;
}

pub fn endBuild() void {
    var it = cache.iterator();
    var stale: std.ArrayList(u64) = .empty;
    defer stale.deinit(gpa);
    while (it.next()) |e| if (e.value_ptr.*.used != generation) stale.append(gpa, e.key_ptr.*) catch {};
    for (stale.items) |k| if (cache.fetchRemove(k)) |kv| kv.value.deinit();
}

const LineOrigin = struct {
    name: []const u8,
    path: []const u8,
    orig_line: u32,
};

/// Configures document-level math settings (from YAML front matter `math-font`, project
/// `macros.tex`, front-matter `macros:` files, and `header-includes`, in ascending precedence).
/// Clears cached formulas only when the font, macro sources, or missing files changed.
pub fn setDocumentConfig(font_name: ?[]const u8, sources: []const MacroSource, missing_files: []const []const u8) void {
    const want_font = if (font_name) |f| (if (f.len > 0) f else "Cambria Math") else "Cambria Math";
    var h = std.hash.Wyhash.init(0x9e3779b97f4a7c15);
    h.update(want_font);
    h.update(&.{0});
    for (sources) |s| {
        h.update(s.name);
        h.update(&.{1});
        h.update(s.bytes);
        h.update(&.{0});
        h.update(std.mem.sliceAsBytes(s.line_numbers));
        h.update(&.{3});
    }
    h.update(&.{2});
    for (missing_files) |m| {
        h.update(m);
        h.update(&.{0});
    }
    const sig = h.final();
    if (sig == config_sig) return;
    config_sig = sig;

    clearCache();
    if (active_macros) |*m| m.deinit();
    active_macros = null;
    freeDiags(preamble_diags);
    preamble_diags = &.{};

    const n = @min(want_font.len, active_font_buf.len);
    @memcpy(active_font_buf[0..n], want_font[0..n]);
    active_font = active_font_buf[0..n];

    var out_diags: std.ArrayList(DiagRecord) = .empty;
    for (missing_files) |path| {
        const orig = gpa.dupe(u8, path) catch continue;
        const msg = gpa.dupe(u8, "macros file not found") catch {
            gpa.free(orig);
            continue;
        };
        const fb = gpa.dupe(u8, "ignored") catch {
            gpa.free(orig);
            gpa.free(msg);
            continue;
        };
        out_diags.append(gpa, .{
            .origin = orig,
            .kind = .reference,
            .location = .unknown,
            .message = msg,
            .fallback = fb,
        }) catch {
            gpa.free(orig);
            gpa.free(msg);
            gpa.free(fb);
        };
    }

    // Extract macro definitions from each source in precedence order so Pandoc preamble
    // boilerplate (\usepackage, \pagestyle, etc.) doesn't stop \newcommand / \DeclareMathOperator
    // definitions from loading, while preserving original filenames & line numbers for diagnostics.
    var filtered: std.ArrayList(u8) = .empty;
    defer filtered.deinit(gpa);
    var line_map: std.ArrayList(LineOrigin) = .empty;
    defer line_map.deinit(gpa);
    for (sources) |s| {
        if (s.bytes.len == 0) continue;
        extractMacroLines(s.name, s.path, s.bytes, s.line_numbers, &filtered, &line_map);
    }

    if (filtered.items.len > 0) {
        var diags: qdiag.Diagnostics = .init(gpa);
        defer diags.deinit();
        if (qmath.Macros.parse(gpa, filtered.items, &diags)) |m| {
            active_macros = m;
        } else |err| {
            if (diags.count() == 0) diags.add(.syntax, .unknown, "failed to parse math macros ({s})", .{@errorName(err)});
        }
        for (diags.items.items) |d| {
            var loc = d.location;
            var src_name: []const u8 = if (sources.len > 0) sources[0].name else "header-includes";
            var src_path: []const u8 = if (sources.len > 0) sources[0].path else "";
            if (loc.line > 0 and loc.line <= line_map.items.len) {
                const mapped = line_map.items[loc.line - 1];
                src_name = mapped.name;
                src_path = mapped.path;
                loc.line = mapped.orig_line;
            }
            const orig = gpa.dupe(u8, src_name) catch continue;
            const file = if (src_path.len > 0) (gpa.dupe(u8, src_path) catch &.{}) else &.{};
            const msg = gpa.dupe(u8, d.message) catch {
                gpa.free(orig);
                if (file.len > 0) gpa.free(file);
                continue;
            };
            const fb = if (d.fallback.len > 0) (gpa.dupe(u8, d.fallback) catch &.{}) else &.{};
            out_diags.append(gpa, .{
                .origin = orig,
                .file = file,
                .kind = d.kind,
                .location = loc,
                .message = msg,
                .fallback = fb,
            }) catch {
                gpa.free(orig);
                if (file.len > 0) gpa.free(file);
                gpa.free(msg);
                if (fb.len > 0) gpa.free(fb);
            };
        }
    }

    preamble_diags = out_diags.toOwnedSlice(gpa) catch blk: {
        for (out_diags.items) |d| {
            if (d.origin.len > 0) gpa.free(d.origin);
            if (d.file.len > 0) gpa.free(d.file);
            gpa.free(d.message);
            if (d.fallback.len > 0) gpa.free(d.fallback);
        }
        out_diags.deinit(gpa);
        break :blk &.{};
    };
}

fn clearCache() void {
    site_uses.clearRetainingCapacity();
    var it = cache.valueIterator();
    while (it.next()) |e| e.*.deinit();
    cache.clearRetainingCapacity();
}

/// Net unescaped `{` minus `}` change on one LaTeX line (stopping at an unescaped `%` comment).
fn lineBraceDelta(line: []const u8) i32 {
    var delta: i32 = 0;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] == '\\') {
            i += 1;
            continue;
        }
        if (line[i] == '%') break;
        if (line[i] == '{') delta += 1 else if (line[i] == '}') delta -= 1;
    }
    return delta;
}

/// Copies macro-definition chunks from a LaTeX preamble (skipping `%` comments and
/// non-math document commands such as `\usepackage` or `\setmainfont`), supporting
/// multi-line balanced-brace definitions and recording original line numbers.
fn extractMacroLines(source_name: []const u8, source_path: []const u8, preamble: []const u8, line_numbers: []const u32, out: *std.ArrayList(u8), line_map: *std.ArrayList(LineOrigin)) void {
    var pos: usize = 0;
    var src_line: u32 = 0;
    var in_def = false;
    var brace_depth: i32 = 0;
    while (pos < preamble.len) {
        src_line += 1;
        const orig_line: u32 = if (src_line <= line_numbers.len) line_numbers[src_line - 1] else src_line;
        const nl = std.mem.indexOfScalarPos(u8, preamble, pos, '\n') orelse preamble.len;
        const line = std.mem.trim(u8, preamble[pos..nl], " \t\r");
        pos = @min(nl + 1, preamble.len);
        if (in_def) {
            out.appendSlice(gpa, line) catch return;
            out.append(gpa, '\n') catch return;
            line_map.append(gpa, .{ .name = source_name, .path = source_path, .orig_line = orig_line }) catch return;
            brace_depth += lineBraceDelta(line);
            if (brace_depth <= 0) {
                in_def = false;
                brace_depth = 0;
            }
            continue;
        }
        if (line.len == 0 or line[0] == '%') continue;
        if (line[0] == '\\') {
            var end: usize = 1;
            while (end < line.len and std.ascii.isAlphabetic(line[end])) end += 1;
            const cmd = line[1..end];
            if (qmath.macros.isDefinitionCmd(cmd)) {
                out.appendSlice(gpa, line) catch return;
                out.append(gpa, '\n') catch return;
                line_map.append(gpa, .{ .name = source_name, .path = source_path, .orig_line = orig_line }) catch return;
                const d = lineBraceDelta(line);
                if (d > 0) {
                    in_def = true;
                    brace_depth = d;
                }
            }
        }
    }
}

/// Maps a formula-local 1-based `(line, column)` from `qmath` back to the exact 1-based
/// `(line, column)` in the enclosing Markdown file using `doc_lines` recorded by `doc.zig`.
fn mapFormulaLocation(doc_lines: []const dm.SrcPos, trim_lines: u32, trim_cols: u32, loc: qdiag.Location) qdiag.Location {
    if (doc_lines.len == 0) return loc;
    if (loc.line == 0) {
        const idx = @min(trim_lines, @as(u32, @intCast(doc_lines.len - 1)));
        const base = doc_lines[idx];
        return .{ .line = base.line, .column = base.column + trim_cols };
    }
    const idx = trim_lines + (loc.line - 1);
    if (idx < doc_lines.len) {
        const base = doc_lines[idx];
        const extra: u32 = if (loc.line == 1) trim_cols else 0;
        return .{ .line = base.line, .column = base.column + extra + (loc.column -| 1) };
    }
    const last = doc_lines[doc_lines.len - 1];
    return .{ .line = last.line + (idx - @as(u32, @intCast(doc_lines.len - 1))), .column = loc.column };
}

/// Appends diagnostics from preamble parsing and all formulas used in the current build to `out`.
/// When `doc` is provided and formulas were looked up via `getAt`, each formula occurrence is
/// emitted in document order with its exact line and column in the Markdown source.
pub fn collectWarnings(doc: ?*const dm.Doc, out: *warnings.List) void {
    for (preamble_diags) |d| {
        out.add(.{
            .source = .math,
            .kind = d.kind,
            .origin = if (d.origin.len > 0) d.origin else "header-includes",
            .file = d.file,
            .location = d.location,
            .message = d.message,
            .fallback = d.fallback,
            .block = null,
        });
    }
    if (doc) |d_doc| if (site_uses.count() > 0) {
        var ordered: std.ArrayList(SiteUse) = .empty;
        defer ordered.deinit(gpa);
        var sit = site_uses.valueIterator();
        while (sit.next()) |u| ordered.append(gpa, u.*) catch {};
        std.mem.sort(SiteUse, ordered.items, {}, struct {
            fn lessThan(_: void, a: SiteUse, b: SiteUse) bool {
                return a.text_start < b.text_start;
            }
        }.lessThan);
        for (ordered.items) |u| {
            const e = cache.get(u.cache_key) orelse continue;
            if (e.diags.len == 0) continue;
            const doc_lines = d_doc.mathOriginAt(u.text_start);
            for (e.diags) |d| {
                out.add(.{
                    .source = .math,
                    .kind = d.kind,
                    .origin = "math",
                    .location = mapFormulaLocation(doc_lines, u.trim_lines, u.trim_cols, d.location),
                    .message = d.message,
                    .fallback = d.fallback,
                    .block = u.block,
                });
            }
        }
        return;
    };
    var it = cache.valueIterator();
    while (it.next()) |ep| {
        const e = ep.*;
        if (e.used != generation) continue;
        for (e.diags) |d| {
            out.add(.{
                .source = .math,
                .kind = d.kind,
                .origin = "math",
                .location = d.location,
                .message = d.message,
                .fallback = d.fallback,
                .block = e.first_block,
            });
        }
    }
}

/// The formula for a LaTeX source (UTF-16, as stored in the document), or null if qwire
/// can't typeset it (the caller shows the source instead).
pub fn get(tex: []const u16, size: f32, display: bool) ?*Formula {
    return getImpl(tex, size, display, null);
}

/// Same as `get`, while recording the occurrence's `text_start` in `Doc.text` so diagnostics
/// map back to the exact Markdown line and column even when identical formulas repeat.
pub fn getAt(tex: []const u16, size: f32, display: bool, text_start: u32) ?*Formula {
    return getImpl(tex, size, display, text_start);
}

fn getImpl(tex: []const u16, size: f32, display: bool, text_start: ?u32) ?*Formula {
    const tr = trimSpaceWithOffset(tex);
    if (tr.slice.len == 0) return null;
    var h = std.hash.Wyhash.init(@as(u64, @intFromBool(display)) << 32 | @as(u32, @bitCast(size)));
    h.update(std.mem.sliceAsBytes(tr.slice));
    const key = h.final();
    const e = if (cache.get(key)) |hit| blk: {
        hit.used = generation;
        if (hit.first_block == null) hit.first_block = current_block;
        break :blk hit;
    } else blk: {
        const created = createEntry(tr.slice, size, display) orelse return null;
        created.used = generation;
        created.first_block = current_block;
        cache.put(gpa, key, created) catch {
            created.deinit();
            return null;
        };
        break :blk created;
    };
    if (text_start) |ts| {
        site_uses.put(gpa, ts, .{
            .text_start = ts,
            .cache_key = key,
            .block = current_block,
            .trim_lines = tr.lines,
            .trim_cols = tr.cols,
        }) catch {};
    }
    return e.formula;
}

const Trimmed = struct {
    slice: []const u16,
    lines: u32,
    cols: u32,
};

fn trimSpaceWithOffset(s: []const u16) Trimmed {
    var a: usize = 0;
    var b: usize = s.len;
    var lines: u32 = 0;
    var cols: u32 = 0;
    while (a < b and isSpace(s[a])) {
        if (s[a] == '\n' or s[a] == 0x2028) {
            lines += 1;
            cols = 0;
            a += 1;
        } else if (s[a] == '\r') {
            lines += 1;
            cols = 0;
            a += if (a + 1 < b and s[a + 1] == '\n') 2 else 1;
        } else {
            cols += 1;
            a += 1;
        }
    }
    while (b > a and isSpace(s[b - 1])) b -= 1;
    return .{ .slice = s[a..b], .lines = lines, .cols = cols };
}

fn isSpace(c: u16) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x2028;
}

fn copyDiags(diags: *const qdiag.Diagnostics) []DiagRecord {
    if (diags.items.items.len == 0) return &.{};
    var list: std.ArrayList(DiagRecord) = .empty;
    for (diags.items.items) |d| {
        const msg = gpa.dupe(u8, d.message) catch continue;
        const fb = if (d.fallback.len > 0) (gpa.dupe(u8, d.fallback) catch &.{}) else &.{};
        list.append(gpa, .{
            .kind = d.kind,
            .location = d.location,
            .message = msg,
            .fallback = fb,
        }) catch {
            gpa.free(msg);
            if (fb.len > 0) gpa.free(fb);
            continue;
        };
    }
    return list.toOwnedSlice(gpa) catch {
        for (list.items) |d| {
            gpa.free(d.message);
            if (d.fallback.len > 0) gpa.free(d.fallback);
        }
        list.deinit(gpa);
        return &.{};
    };
}

fn freeDiags(diags: []DiagRecord) void {
    for (diags) |d| {
        if (d.origin.len > 0) gpa.free(d.origin);
        if (d.file.len > 0) gpa.free(d.file);
        gpa.free(d.message);
        if (d.fallback.len > 0) gpa.free(d.fallback);
    }
    if (diags.len > 0) gpa.free(diags);
}

fn createEntry(src: []const u16, size: f32, display: bool) ?*CacheEntry {
    const c = ensureContext() orelse return null;
    // UTF-16 -> UTF-8 (U+2028 line breaks become spaces).
    var utf8: std.ArrayList(u8) = .empty;
    defer utf8.deinit(gpa);
    var it = std.unicode.Utf16LeIterator.init(src);
    while (it.nextCodepoint() catch null) |cp0| {
        const cp: u21 = if (cp0 == 0x2028) ' ' else cp0;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch continue;
        utf8.appendSlice(gpa, buf[0..n]) catch return null;
    }

    var diags: qdiag.Diagnostics = .init(gpa);
    defer diags.deinit();

    const maybe_inner = qmath.typeset(gpa, c, utf8.items, .{
        .style = if (display) .display else .text,
        .font = active_font,
        .size = size,
        .color = default_fg,
        .macros = if (active_macros) |*m| m else null,
        .diagnostics = &diags,
        .ignore_print_only = true,
    }) catch |err| blk: {
        if (diags.count() == 0) diags.add(.syntax, .unknown, "failed to typeset ({s})", .{@errorName(err)});
        break :blk null;
    };

    var formula: ?*Formula = null;
    if (maybe_inner) |inner_val| {
        var inner = inner_val;
        errdefer inner.deinit();

        var default_cmds: std.ArrayList(u32) = .empty;
        errdefer default_cmds.deinit(gpa);
        for (inner.drawing.commands.items, 0..) |cmd, idx| {
            const paint = switch (cmd) {
                .fill => |x| x.paint,
                .stroke => |x| x.paint,
                .glyphs => |x| x.paint,
                else => continue,
            };
            switch (paint) {
                .solid => |col| if (col.r < 0) default_cmds.append(gpa, @intCast(idx)) catch return null,
                else => {},
            }
        }

        const f = gpa.create(Formula) catch return null;
        f.* = .{
            .inner = inner,
            .default_cmds = default_cmds.toOwnedSlice(gpa) catch {
                gpa.destroy(f);
                return null;
            },
            .width = inner.width,
            .ascent = inner.ascent,
            .depth = inner.descent,
        };
        formula = f;
    }

    const entry = gpa.create(CacheEntry) catch {
        if (formula) |f| f.deinit();
        return null;
    };
    entry.* = .{
        .formula = formula,
        .diags = copyDiags(&diags),
    };
    return entry;
}

// ---------------------------------------------------------------- drawing

fn deviceContext(rt: *d2d.RenderTarget) ?*qwin.d2d.DeviceContext {
    var out: ?*anyopaque = null;
    const vt = @as(*const *const qwin.base.IUnknownVtbl, @ptrCast(@alignCast(rt))).*;
    if (!qwin.base.succeeded(vt.QueryInterface(@ptrCast(rt), &IID_ID2D1DeviceContext, &out))) return null;
    return @ptrCast(@alignCast(out));
}

/// Draws `f` with its top-left corner at the origin of `base` (a full render-target
/// transform). `fg` is the colour for default-coloured parts.
pub fn draw(f: *Formula, rt: *d2d.RenderTarget, base: d2d.Matrix3x2F, _: *d2d.SolidColorBrush, fg: d2d.ColorF) void {
    const cached_dc: ?*qwin.d2d.DeviceContext = if (paint_ctx) |c| (if (c.rt == rt) c.dc else null) else null;
    const dc = cached_dc orelse (deviceContext(rt) orelse return);
    defer if (cached_dc == null) qwin.release(dc);

    const qfg: qdraw.Color = .{ .r = fg.r, .g = fg.g, .b = fg.b, .a = fg.a };
    if (!std.meta.eql(f.last_fg, qfg)) {
        for (f.default_cmds) |idx| switch (f.inner.drawing.commands.items[idx]) {
            .fill => |*cmd| cmd.paint = .{ .solid = qfg },
            .stroke => |*cmd| cmd.paint = .{ .solid = qfg },
            .glyphs => |*cmd| cmd.paint = .{ .solid = qfg },
            else => {},
        };
        f.last_fg = qfg;
    }

    const m: qdraw.Matrix = .{ .a = base.m11, .b = base.m12, .c = base.m21, .d = base.m22, .e = base.dx, .f = base.dy };
    f.inner.drawing.draw(dc, m) catch {};
}

/// What inline formulas draw with; set before painting text that may contain them.
pub const PaintContext = struct {
    rt: *d2d.RenderTarget,
    dc: ?*qwin.d2d.DeviceContext = null,
    brush: *d2d.SolidColorBrush,
    fg: d2d.ColorF,
};
pub var paint_ctx: ?PaintContext = null;

pub fn beginPaint(rt: *d2d.RenderTarget, brush: *d2d.SolidColorBrush, fg: d2d.ColorF) void {
    paint_ctx = .{ .rt = rt, .dc = deviceContext(rt), .brush = brush, .fg = fg };
}

pub fn endPaint() void {
    if (paint_ctx) |c| if (c.dc) |dc| qwin.release(dc);
    paint_ctx = null;
}

// ---------------------------------------------------------------- IDWriteInlineObject

const inline_vtbl: d2d.InlineObject.Vtbl = .{
    .unk = .{ .QueryInterface = ioQuery, .AddRef = ioAddRef, .Release = ioRelease },
    .Draw = ioDraw,
    .GetMetrics = ioMetrics,
    .GetOverhangMetrics = ioOverhang,
    .GetBreakConditions = ioBreak,
};

fn formulaOf(obj: *d2d.InlineObject) *Formula {
    return @fieldParentPtr("obj", obj);
}

fn ioQuery(self: *anyopaque, iid: *const d2d.GUID, out: *?*anyopaque) callconv(.winapi) w.HRESULT {
    const eq = std.mem.eql;
    if (eq(u8, std.mem.asBytes(iid), std.mem.asBytes(&d2d.InlineObject.iid)) or eq(u8, std.mem.asBytes(iid), std.mem.asBytes(&d2d.IID_IUnknown))) {
        out.* = self;
        return 0;
    }
    out.* = null;
    return @bitCast(@as(u32, 0x80004002)); // E_NOINTERFACE
}
// Lifetime is owned by the formula cache, not by COM reference counts.
fn ioAddRef(_: *anyopaque) callconv(.winapi) u32 {
    return 1;
}
fn ioRelease(_: *anyopaque) callconv(.winapi) u32 {
    return 1;
}

fn ioDraw(obj: *d2d.InlineObject, _: ?*anyopaque, _: ?*anyopaque, x: f32, y: f32, _: w.BOOL, _: w.BOOL, _: ?*anyopaque) callconv(.winapi) w.HRESULT {
    const c = paint_ctx orelse return 0;
    const base = d2d.Matrix3x2F.mul(.translation(x, y), c.rt.getTransform());
    draw(formulaOf(obj), c.rt, base, c.brush, c.fg);
    return 0;
}

fn ioMetrics(obj: *d2d.InlineObject, m: *d2d.InlineObjectMetrics) callconv(.winapi) w.HRESULT {
    const f = formulaOf(obj);
    m.* = .{ .width = f.width, .height = f.height(), .baseline = f.ascent, .supports_sideways = w.FALSE };
    return 0;
}

fn ioOverhang(_: *d2d.InlineObject, m: *d2d.OverhangMetrics) callconv(.winapi) w.HRESULT {
    m.* = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
    return 0;
}

fn ioBreak(_: *d2d.InlineObject, before: *u32, after: *u32) callconv(.winapi) w.HRESULT {
    before.* = 0; // DWRITE_BREAK_CONDITION_NEUTRAL
    after.* = 0;
    return 0;
}

test "qwire math typesets, collects diagnostics, recolours default fg, and draws onto RenderTarget" {
    var d2f: ?*d2d.Factory = null;
    var dw: ?*d2d.DWriteFactory = null;
    try std.testing.expect(d2d.succeeded(d2d.D2D1CreateFactory(0, &d2d.Factory.iid, null, &d2f)));
    defer d2d.release(d2f.?);
    try std.testing.expect(d2d.succeeded(d2d.DWriteCreateFactory(0, &d2d.DWriteFactory.iid, &dw)));
    defer d2d.release(dw.?);

    setup(dw.?, w.L("Consolas"));
    beginBuild();

    setBlock(1);
    const f_euler = get(w.L("e^{i\\pi} + 1 = 0"), 17.6, false) orelse return error.TestUnexpectedResult;
    try std.testing.expect(f_euler.width > 10 and f_euler.height() > 5);

    setBlock(2);
    const f_color = get(w.L("\\textcolor{red}{x} + y"), 17.6, false) orelse return error.TestUnexpectedResult;
    try std.testing.expect(f_color.default_cmds.len > 0);
    try std.testing.expect(f_color.default_cmds.len < f_color.inner.drawing.commands.items.len);

    setBlock(3);
    const f_cd = get(w.L("\\begin{CD} A @>f>> B \\end{CD}"), 17.6, true) orelse return error.TestUnexpectedResult;
    try std.testing.expect(f_cd.width > 20 and f_cd.height() > 8);

    // Invalid formulas fail closed and record diagnostics with block indices.
    setBlock(10);
    try std.testing.expectEqual(@as(?*Formula, null), get(w.L("\\begin{matrix} a & b \\end{matrx}"), 17.6, true));
    setBlock(11);
    try std.testing.expectEqual(@as(?*Formula, null), get(w.L("a}b"), 17.6, false));
    setBlock(null);

    var wlist: warnings.List = .init(std.testing.allocator);
    defer wlist.deinit();
    collectWarnings(null, &wlist);
    try std.testing.expect(wlist.items.items.len >= 2);
    var saw_b10 = false;
    var saw_b11 = false;
    for (wlist.items.items) |it| {
        if (it.block == 10) saw_b10 = true;
        if (it.block == 11) saw_b11 = true;
    }
    try std.testing.expect(saw_b10 and saw_b11);

    // Verify RenderTarget -> ID2D1DeviceContext QI & EndDraw S_OK in both GPU (0) and software (1) modes.
    const hwnd = w.CreateWindowExW(0, w.L("STATIC"), w.L(""), 0, 0, 0, 200, 100, null, null, null, null) orelse return error.TestUnexpectedResult;
    defer _ = w.DestroyWindow(hwnd);

    for ([_]u32{ 0, 1 }) |rt_type| {
        var rt: ?*d2d.RenderTarget = null;
        const hr = d2f.?.vtbl.CreateHwndRenderTarget(d2f.?, &.{ .type = rt_type, .dpi_x = 96, .dpi_y = 96 }, &.{
            .hwnd = hwnd,
            .size = .{ .width = 200, .height = 100 },
        }, &rt);
        try std.testing.expect(d2d.succeeded(hr));
        defer d2d.release(rt.?);

        const brush = rt.?.createBrush(.{ .r = 0, .g = 0, .b = 0 }) orelse return error.TestUnexpectedResult;
        defer d2d.release(brush);

        beginPaint(rt.?, brush, .{ .r = 0.1, .g = 0.2, .b = 0.3 });
        defer endPaint();
        rt.?.beginDraw();
        rt.?.clear(.{ .r = 1, .g = 1, .b = 1 });
        draw(f_euler, rt.?, .translation(10, 10), brush, .{ .r = 0.1, .g = 0.2, .b = 0.3 });
        draw(f_color, rt.?, .translation(10, 40), brush, .{ .r = 0.9, .g = 0.9, .b = 0.9 });
        draw(f_cd, rt.?, .translation(10, 70), brush, .{ .r = 0.2, .g = 0.2, .b = 0.2 });
        try std.testing.expect(d2d.succeeded(rt.?.endDraw()));
    }

    var saw_red = false;
    var saw_fg = false;
    for (f_color.inner.drawing.commands.items) |cmd| {
        const paint = switch (cmd) {
            .fill => |x| x.paint,
            .stroke => |x| x.paint,
            .glyphs => |x| x.paint,
            else => continue,
        };
        switch (paint) {
            .solid => |c| {
                if (c.r > 0.99 and c.g < 0.01 and c.b < 0.01) saw_red = true;
                if (@abs(c.r - 0.9) < 0.01 and @abs(c.g - 0.9) < 0.01 and @abs(c.b - 0.9) < 0.01) saw_fg = true;
            },
            else => {},
        }
    }
    try std.testing.expect(saw_red and saw_fg);

    // Document config: layered macros.tex + header-includes + missing file + missing math-font fallback.
    setDocumentConfig(
        "NonExistent Math Font",
        &.{
            .{
                .name = "macros.tex",
                .bytes = "% Project macros\n\\usepackage{amsmath}\n\\newcommand{\\R}{\\mathbb{R}}\n\\newcommand{\\ip}[2]{\n  \\langle #1, #2 \\rangle\n}\n\\DeclareMathOperator{\\Tr}{Tr}",
            },
            .{
                .name = "header-includes",
                .bytes = "\\renewcommand{\\R}{\\mathbf{R}}\n\\newcommand{\\norm}[1]{\\left\\|#1\\right\\|}",
            },
        },
        &.{"missing-macros.tex"},
    );
    beginBuild();
    setBlock(20);
    const f_macro = get(w.L("\\Tr(A) + \\ip{u}{v} + \\norm{x} \\in \\R^n"), 17.6, false) orelse return error.TestUnexpectedResult;
    try std.testing.expect(f_macro.width > 10);
    setBlock(null);
    wlist.clear();
    collectWarnings(null, &wlist);
    var saw_missing_font = false;
    var saw_missing_macros = false;
    for (wlist.items.items) |it| {
        if (it.kind == .missing_font) saw_missing_font = true;
        if (it.kind == .reference and std.mem.eql(u8, it.origin, "missing-macros.tex")) saw_missing_macros = true;
    }
    try std.testing.expect(saw_missing_font);
    try std.testing.expect(saw_missing_macros);

    // Sample project macros.tex + extra-macros.tex + header-includes override parse with zero warnings.
    setDocumentConfig(
        null,
        &.{
            .{ .name = "macros.tex", .bytes = @embedFile("sample_macros.tex") },
            .{ .name = "../extra-macros.tex", .bytes = @embedFile("sample_extra_macros.tex") },
            .{ .name = "header-includes", .bytes = "\\renewcommand{\\vecb}[1]{\\vec{#1}}\n\\newcommand{\\F}{\\mathbb{F}}" },
        },
        &.{},
    );
    beginBuild();
    setBlock(25);
    const f_sample = get(
        w.L("\\proj_{\\vecb{v}}(\\vecb{u}) = \\frac{\\ip{\\vecb{u}}{\\vecb{v}}}{\\norm{\\vecb{v}}^2}\\vecb{v} + \\dv[2]{f}{x} + \\pdv{u}{t} + \\Tr(\\diag(\\lambda_1)) \\in \\Mat{n}{n} \\subset \\F"),
        17.6,
        true,
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expect(f_sample.width > 50);
    setBlock(null);
    wlist.clear();
    collectWarnings(null, &wlist);
    try std.testing.expectEqual(@as(usize, 0), wlist.items.items.len);
    setDocumentConfig(null, &.{}, &.{});

    // End-to-end Markdown source-location mapping: 6 distinct broken formulas (matching samples/math.md)
    // plus a repeated identical broken formula and a multi-line fenced math block inside a blockquote,
    // and front-matter header-includes error line mapping.
    {
        const md_src =
            "---\n" ++ // 1
            "title: Math errors\n" ++ // 2
            "header-includes: |\n" ++ // 3
            "  \\newcommand{\\ok}{x}\n" ++ // 4
            "  \\newcommand{\\bad}{\\frac{1}{\n" ++ // 5 (unclosed brace in header-includes)
            "---\n" ++ // 6
            "\n" ++ // 7
            "Formulas that can't be parsed (missing arguments like $\\frac{1}{$, unknown commands, unclosed\n" ++ // 8
            "groups like $x^{2$ or $\\left( \\frac{a}{b}$, or mismatched braces like $a}b$) fail closed:\n" ++ // 9
            "\n" ++ // 10
            "$$\\begin{matrix} a & b \\end{matrx}$$\n" ++ // 11
            "\n" ++ // 12
            "$$\\frac{1}{2}}$$\n" ++ // 13
            "\n" ++ // 14
            "Repeat identical broken formula: $a}b$.\n" ++ // 15
            "\n" ++ // 16
            "> ```math\n" ++ // 17
            "> a + b\n" ++ // 18
            "> \\frac{1}{\n" ++ // 19
            "> ```\n"; // 20
        const md_doc = try dm.parse(std.testing.allocator, md_src, .github);
        defer md_doc.deinit();

        setDocumentConfig(null, &.{.{
            .name = "header-includes",
            .path = "D:\\docs\\math.md",
            .bytes = md_doc.meta.header_includes,
            .line_numbers = md_doc.meta.header_includes_lines,
        }}, &.{});
        beginBuild();
        for (md_doc.blocks.items, 0..) |b, bi| {
            setBlock(@intCast(bi));
            if (b.kind == .math) {
                _ = getAt(md_doc.slice(b.text), 17.6, true, b.text.start);
            } else {
                for (md_doc.runsOf(b.runs)) |r| {
                    if (r.style.math) _ = getAt(md_doc.text.items[r.start..][0..r.len], 17.6, r.style.display, r.start);
                }
            }
        }
        setBlock(null);
        wlist.clear();
        collectWarnings(md_doc, &wlist);

        // Expect exact Markdown line & column for every broken formula in document order:
        // line 8 ($\frac{1}{$, col 65), line 9 ($x^{2$, col 18; $\left(...$, col 42; $a}b$, col 73),
        // line 11 (\end{matrx}, col 24), line 13 (\frac{1}{2}}, col 14),
        // line 15 (repeated $a}b$, col 36), line 19 (blockquoted fenced math, col 12).
        const expected_lines = [_]u32{ 8, 9, 9, 9, 11, 13, 15, 19 };
        const expected_cols = [_]u32{ 65, 18, 42, 73, 24, 14, 36, 12 };
        var found_formula: usize = 0;
        var saw_header_line5 = false;
        for (wlist.items.items) |it| {
            if (std.mem.eql(u8, it.origin, "header-includes")) {
                if (it.location.line == 5) saw_header_line5 = true;
                continue;
            }
            try std.testing.expect(found_formula < expected_lines.len);
            try std.testing.expectEqual(expected_lines[found_formula], it.location.line);
            try std.testing.expectEqual(expected_cols[found_formula], it.location.column);
            try std.testing.expectEqual(@as(u32, 1), it.count);
            try std.testing.expect(it.block != null);
            found_formula += 1;
        }
        try std.testing.expectEqual(expected_lines.len, found_formula);
        try std.testing.expect(saw_header_line5);
        setDocumentConfig(null, &.{}, &.{});
    }

    // `\let\origboxed\boxed` + `\renewcommand{\boxed}` and geometry helpers expand with zero warnings.
    {
        @setEvalBranchQuota(10000);
        const sol_macros =
            "\\let\\origboxed\\boxed\n" ++
            "\\renewcommand{\\boxed}[1]{\\textcolor[HTML]{1F8A62}{\\origboxed{#1}}}\n" ++
            "\\newcommand{\\ans}[1]{\\boxed{#1}}\n" ++
            "\\newcommand{\\seg}[1]{\\overline{#1}}\n" ++
            "\\newcommand{\\mang}[1]{m\\angle #1}\n" ++
            "\\newcommand{\\tri}[1]{\\triangle #1}\n" ++
            "\\newcommand{\\degval}[1]{#1^\\circ}\n" ++
            "\\newcommand{\\unit}[1]{\\,\\text{#1}}\n" ++
            "\\newcommand{\\reason}[1]{\\quad\\textcolor[HTML]{45665A}{{\\small\\text{(#1)}}}}\n";
        setDocumentConfig(null, &.{.{ .name = "macros.tex", .bytes = sol_macros }}, &.{});
        beginBuild();
        const f_box = get(w.L("\\boxed{x = 75} + \\ans{\\degval{90}} + \\mang{ABC} + \\seg{AB} = 5\\unit{cm}\\reason{linear pair}"), 17.6, false) orelse return error.TestUnexpectedResult;
        try std.testing.expect(f_box.width > 10);
        wlist.clear();
        collectWarnings(null, &wlist);
        try std.testing.expectEqual(@as(usize, 0), wlist.items.items.len);
        setDocumentConfig(null, &.{}, &.{});
    }

    beginBuild();
    endBuild();
    if (ctx) |*c| {
        c.deinit();
        ctx = null;
    }
}
