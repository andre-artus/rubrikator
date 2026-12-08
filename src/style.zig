//! Document and project styling (`rubrikator.css` + front-matter `css:`) using `qwire`'s shared
//! CSS engine (cascade, specificity, `@media (prefers-color-scheme)`, `light-dark()`, custom
//! properties with `var()`, and `:root` variables forwarded to SVG diagrams).
//!
//! Pure Zig with no Windows dependencies so cascade, theming, variables, and diagnostics are
//! unit-tested directly.

const std = @import("std");
const qcss = @import("qcss");
const qdiag = @import("qdiag");
const theme = @import("theme.zig");
const d2d = @import("d2d.zig");
const warnings = @import("warnings.zig");

pub const SourceSheet = struct {
    /// Display name for diagnostics (e.g. "rubrikator.css" or "textbook.css").
    name: []const u8,
    /// Optional resolved full path for clipboard copy.
    path: []const u8 = "",
    bytes: []const u8,
};

pub const SvgVar = struct {
    name: []const u8,
    value: []const u8,
};

pub const DiagItem = struct {
    origin: []const u8,
    file: []const u8 = "",
    kind: qdiag.Kind,
    location: qdiag.Location,
    message: []const u8,
    fallback: []const u8,
};

/// Computed document style for one colour scheme (`light` or `dark`).
pub const Computed = struct {
    palette: theme.Palette = theme.light,
    /// Ordered candidate font families from CSS (empty = use built-in default).
    body_fonts: []const []const u8 = &.{},
    heading_fonts: []const []const u8 = &.{},
    code_fonts: []const []const u8 = &.{},
    math_font: ?[]const u8 = null,
    body_size: f32 = theme.body_size,
    line_height: f32 = theme.line_height,
    code_scale: f32 = theme.code_scale,
    math_scale: f32 = theme.math_scale,
    max_width: f32 = theme.max_width,
    heading_scale: [6]f32 = theme.heading_scale,
    heading_weight: [6]u32 = @splat(d2d.FONT_WEIGHT_SEMIBOLD),
    /// True when a loaded stylesheet explicitly set `math { color: ... }`; when false,
    /// math formulas inherit the enclosing block's foreground colour rather than `palette.math`.
    has_math_color: bool = false,
    /// `:root` custom properties forwarded to SVG diagrams as host variables.
    svg_vars: []const SvgVar = &.{},
};

/// Owned set of parsed stylesheets + computed style for the current theme.
pub const DocumentStyle = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    sources: std.ArrayList(SourceSheet) = .empty,
    diags: std.ArrayList(DiagItem) = .empty,
    computed: Computed = .{},
    dark: bool = false,

    pub fn init(gpa: std.mem.Allocator) DocumentStyle {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(self: *DocumentStyle) void {
        self.sources.deinit(self.gpa);
        self.diags.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    /// Resets to the built-in theme (no external stylesheets).
    pub fn reset(self: *DocumentStyle, dark: bool) void {
        self.sources.clearRetainingCapacity();
        self.diags.clearRetainingCapacity();
        _ = self.arena.reset(.retain_capacity);
        self.dark = dark;
        self.computed = .{ .palette = if (dark) theme.dark else theme.light };
    }

    /// Loads `sheets` (in ascending precedence order: `rubrikator.css`, then front-matter `css:`)
    /// and evaluates them for `dark`.
    pub fn load(self: *DocumentStyle, sheets: []const SourceSheet, missing_files: []const []const u8, dark: bool) void {
        self.reset(dark);
        const a = self.arena.allocator();
        for (missing_files) |path| {
            const name = a.dupe(u8, path) catch continue;
            self.diags.append(self.gpa, .{
                .origin = name,
                .kind = .reference,
                .location = .unknown,
                .message = "stylesheet not found",
                .fallback = "ignored",
            }) catch {};
        }
        for (sheets) |s| {
            const name = a.dupe(u8, s.name) catch continue;
            const path = if (s.path.len > 0) (a.dupe(u8, s.path) catch "") else "";
            const bytes = a.dupe(u8, s.bytes) catch continue;
            self.sources.append(self.gpa, .{ .name = name, .path = path, .bytes = bytes }) catch {};
        }
        self.evaluate(dark);
    }

    /// Re-evaluates already-loaded stylesheets for a new light/dark scheme (no disk I/O).
    pub fn setDark(self: *DocumentStyle, dark: bool) void {
        if (self.dark == dark and self.sources.items.len == 0) return;
        self.dark = dark;
        self.evaluate(dark);
    }

    pub fn collectWarnings(self: *const DocumentStyle, out: *warnings.List) void {
        for (self.diags.items) |d| {
            out.add(.{
                .source = .css,
                .kind = d.kind,
                .origin = d.origin,
                .file = d.file,
                .location = d.location,
                .message = d.message,
                .fallback = d.fallback,
                .block = null,
            });
        }
    }

    fn evaluate(self: *DocumentStyle, dark: bool) void {
        // Preserve any "stylesheet not found" reference diagnostics across theme switches,
        // and replace parse/evaluation diagnostics cleanly.
        var kept: usize = 0;
        for (self.diags.items) |d| {
            if (d.kind == .reference and std.mem.eql(u8, d.message, "stylesheet not found")) {
                self.diags.items[kept] = d;
                kept += 1;
            }
        }
        self.diags.items.len = kept;

        const base_pal = if (dark) theme.dark else theme.light;
        self.computed = .{ .palette = base_pal };
        if (self.sources.items.len == 0) return;

        const a = self.arena.allocator();
        const scheme: qcss.ColorScheme = if (dark) .dark else .light;

        var parsed: std.ArrayList(qcss.Stylesheet) = .empty;
        defer parsed.deinit(self.gpa);
        var origin_by_sheet: std.ArrayList([]const u8) = .empty;
        defer origin_by_sheet.deinit(self.gpa);

        for (self.sources.items) |src| {
            var qd: qdiag.Diagnostics = .init(self.gpa);
            defer qd.deinit();
            const sheet = qcss.parseStylesheet(a, src.bytes, .{ .diagnostics = &qd }) catch continue;
            parsed.append(self.gpa, sheet) catch continue;
            origin_by_sheet.append(self.gpa, src.name) catch continue;
            self.appendDiags(a, src.name, src.path, &qd);
        }
        if (parsed.items.len == 0) return;

        const rules = qcss.RuleSet.init(a, parsed.items, .{ .color_scheme = scheme, .width = 1200, .height = 900 }) catch return;
        const origin_label = self.sources.items[self.sources.items.len - 1].name;
        const file_label = self.sources.items[self.sources.items.len - 1].path;

        var scratch: std.ArrayList(qcss.cascade.Applied) = .empty;
        defer scratch.deinit(self.gpa);

        // 1. Collect `:root` custom properties.
        qcss.cascade.collect(self.gpa, &rules, DocTree{}, El.root, &.{}, &scratch) catch return;
        var root_custom: std.ArrayList(*const qcss.Declaration) = .empty;
        defer root_custom.deinit(self.gpa);
        for (scratch.items) |ap| {
            if (ap.declaration.isCustom()) root_custom.append(self.gpa, ap.declaration) catch {};
        }
        const root_vars = qcss.cascade.Variables.derive(a, null, root_custom.items, .{}) catch return;

        // Export `:root` custom properties for SVG diagrams.
        var svg_vars: std.ArrayList(SvgVar) = .empty;
        var vit = root_vars.map.iterator();
        while (vit.next()) |kv| {
            const val_str = serializeTokens(a, kv.value_ptr.*) catch continue;
            if (val_str.len > 0) svg_vars.append(a, .{ .name = kv.key_ptr.*, .value = val_str }) catch {};
        }
        self.computed.svg_vars = svg_vars.items;

        var eval_diags: qdiag.Diagnostics = .init(self.gpa);
        defer eval_diags.deinit();

        // 2. Apply rules for each Markdown element role in inheritance order.
        self.applyRole(a, &rules, root_vars, scheme, El.body, &scratch, &eval_diags);
        self.applyRole(a, &rules, root_vars, scheme, El.p, &scratch, &eval_diags);
        inline for (0..6) |lvl| {
            self.applyRole(a, &rules, root_vars, scheme, El.h1 + lvl, &scratch, &eval_diags);
        }
        self.applyRole(a, &rules, root_vars, scheme, El.a, &scratch, &eval_diags);
        self.applyRole(a, &rules, root_vars, scheme, El.pre, &scratch, &eval_diags);
        self.applyRole(a, &rules, root_vars, scheme, El.code, &scratch, &eval_diags);
        self.applyRole(a, &rules, root_vars, scheme, El.blockquote, &scratch, &eval_diags);
        self.applyRole(a, &rules, root_vars, scheme, El.table, &scratch, &eval_diags);
        self.applyRole(a, &rules, root_vars, scheme, El.th, &scratch, &eval_diags);
        self.applyRole(a, &rules, root_vars, scheme, El.td, &scratch, &eval_diags);
        self.applyRole(a, &rules, root_vars, scheme, El.hr, &scratch, &eval_diags);
        self.applyRole(a, &rules, root_vars, scheme, El.math, &scratch, &eval_diags);

        self.appendDiags(a, origin_label, file_label, &eval_diags);
    }

    fn appendDiags(self: *DocumentStyle, a: std.mem.Allocator, origin: []const u8, file: []const u8, qd: *const qdiag.Diagnostics) void {
        for (qd.items.items) |d| {
            const msg = a.dupe(u8, d.message) catch continue;
            const fb = if (d.fallback.len > 0) (a.dupe(u8, d.fallback) catch "") else "";
            self.diags.append(self.gpa, .{
                .origin = origin,
                .file = file,
                .kind = d.kind,
                .location = d.location,
                .message = msg,
                .fallback = fb,
            }) catch {};
        }
    }

    fn applyRole(
        self: *DocumentStyle,
        a: std.mem.Allocator,
        rules: *const qcss.RuleSet,
        root_vars: *const qcss.Variables,
        scheme: qcss.ColorScheme,
        el: u32,
        scratch: *std.ArrayList(qcss.cascade.Applied),
        diags: *qdiag.Diagnostics,
    ) void {
        qcss.cascade.collect(self.gpa, rules, DocTree{}, el, &.{}, scratch) catch return;
        // Derive element-local custom properties on top of :root.
        var custom: std.ArrayList(*const qcss.Declaration) = .empty;
        defer custom.deinit(self.gpa);
        for (scratch.items) |ap| {
            if (ap.declaration.isCustom()) custom.append(self.gpa, ap.declaration) catch {};
        }
        const vars = qcss.cascade.Variables.derive(a, root_vars, custom.items, .{}) catch root_vars;

        for (scratch.items) |ap| {
            const decl = ap.declaration;
            if (decl.isCustom()) continue;
            const toks = if (qcss.cascade.hasVar(decl.value))
                (qcss.cascade.substitute(a, decl.value, vars, .{}) catch null) orelse {
                    diags.add(.invalid_value, decl.location, "unresolved var() in '{s}'", .{decl.name});
                    continue;
                }
            else
                decl.value;
            self.applyDecl(a, el, decl.name, toks, decl.location, scheme, diags);
        }
    }

    fn applyDecl(
        self: *DocumentStyle,
        a: std.mem.Allocator,
        el: u32,
        name: []const u8,
        toks: []const qcss.Token,
        loc: qdiag.Location,
        scheme: qcss.ColorScheme,
        diags: *qdiag.Diagnostics,
    ) void {
        if (std.mem.eql(u8, name, "color")) {
            const c = parseColor(toks, scheme) orelse {
                diags.add(.invalid_value, loc, "invalid color for 'color'", .{});
                return;
            };
            switch (el) {
                El.body, El.p => self.computed.palette.set(.text, c),
                El.h1, El.h2, El.h3, El.h4, El.h5, El.h6 => self.computed.palette.set(.heading, c),
                El.a => self.computed.palette.set(.link, c),
                El.code, El.pre => self.computed.palette.set(.code, c),
                El.blockquote => self.computed.palette.set(.muted, c),
                El.hr => self.computed.palette.set(.rule, c),
                El.math => {
                    self.computed.palette.set(.math, c);
                    self.computed.has_math_color = true;
                },
                else => {},
            }
        } else if (std.mem.eql(u8, name, "background-color") or std.mem.eql(u8, name, "background")) {
            const c = parseColor(toks, scheme) orelse {
                diags.add(.invalid_value, loc, "invalid color for '{s}'", .{name});
                return;
            };
            switch (el) {
                El.body => self.computed.palette.set(.bg, c),
                El.code => self.computed.palette.set(.inline_bg, c),
                El.pre => self.computed.palette.set(.code_bg, c),
                El.th => self.computed.palette.set(.table_head, c),
                El.hr => self.computed.palette.set(.rule, c),
                else => {},
            }
        } else if (std.mem.eql(u8, name, "border-color")) {
            const c = parseColor(toks, scheme) orelse {
                diags.add(.invalid_value, loc, "invalid color for 'border-color'", .{});
                return;
            };
            switch (el) {
                El.blockquote => self.computed.palette.set(.quote_bar, c),
                El.table, El.th, El.td => self.computed.palette.set(.table_border, c),
                El.hr => self.computed.palette.set(.rule, c),
                else => {},
            }
        } else if (std.mem.eql(u8, name, "font-family")) {
            const fams = parseFontFamilies(a, toks) catch return;
            if (fams.len == 0) {
                diags.add(.invalid_value, loc, "invalid 'font-family'", .{});
                return;
            }
            switch (el) {
                El.body, El.p => self.computed.body_fonts = fams,
                El.h1, El.h2, El.h3, El.h4, El.h5, El.h6 => self.computed.heading_fonts = fams,
                El.code, El.pre => self.computed.code_fonts = fams,
                El.math => self.computed.math_font = fams[0],
                else => {},
            }
        } else if (std.mem.eql(u8, name, "font-size")) {
            const px = resolveLength(toks, self.computed.body_size) orelse {
                diags.add(.invalid_value, loc, "invalid 'font-size'", .{});
                return;
            };
            const clamped = std.math.clamp(px, 8, 96);
            switch (el) {
                El.body, El.p => self.computed.body_size = clamped,
                El.h1...El.h6 => self.computed.heading_scale[el - El.h1] = clamped / self.computed.body_size,
                El.code, El.pre => self.computed.code_scale = std.math.clamp(clamped / self.computed.body_size, 0.5, 2.0),
                El.math => self.computed.math_scale = std.math.clamp(clamped / self.computed.body_size, 0.6, 2.5),
                else => {},
            }
        } else if (std.mem.eql(u8, name, "line-height")) {
            const lh = parseLineHeight(toks, self.computed.body_size) orelse {
                diags.add(.invalid_value, loc, "invalid 'line-height'", .{});
                return;
            };
            if (el == El.body or el == El.p) self.computed.line_height = std.math.clamp(lh, 1.0, 3.0);
        } else if (std.mem.eql(u8, name, "font-weight")) {
            const w = parseFontWeight(toks) orelse {
                diags.add(.invalid_value, loc, "invalid 'font-weight'", .{});
                return;
            };
            if (el >= El.h1 and el <= El.h6) self.computed.heading_weight[el - El.h1] = w;
        } else if (std.mem.eql(u8, name, "max-width")) {
            const px = resolveLength(toks, self.computed.body_size) orelse {
                diags.add(.invalid_value, loc, "invalid 'max-width'", .{});
                return;
            };
            if (el == El.body) self.computed.max_width = std.math.clamp(px, 320, 2400);
        } else if (std.mem.eql(u8, name, "color-scheme")) {
            // Accepted without warning (standard CSS companion to light-dark()).
        } else {
            diags.add(.unsupported, loc, "unsupported CSS property '{s}'", .{name});
        }
    }
};

// ---------------------------------------------------------------- static element tree

const El = struct {
    const root: u32 = 0;
    const body: u32 = 1;
    const p: u32 = 2;
    const h1: u32 = 3;
    const h2: u32 = 4;
    const h3: u32 = 5;
    const h4: u32 = 6;
    const h5: u32 = 7;
    const h6: u32 = 8;
    const a: u32 = 9;
    const code: u32 = 10;
    const pre: u32 = 11;
    const blockquote: u32 = 12;
    const table: u32 = 13;
    const th: u32 = 14;
    const td: u32 = 15;
    const hr: u32 = 16;
    const math: u32 = 17;
};

const DocTree = struct {
    const names = [_][]const u8{
        "html", "body", "p",          "h1",    "h2", "h3", "h4", "h5", "h6",
        "a",    "code", "pre",        "blockquote", "table", "th", "td", "hr", "math",
    };
    const parents = [_]?u32{
        null,    El.root, El.body, El.body, El.body, El.body, El.body, El.body, El.body,
        El.p,    El.p,    El.body, El.body, El.body, El.table, El.table, El.body, El.p,
    };

    pub fn localName(_: DocTree, el: u32) []const u8 {
        return names[el];
    }
    pub fn id(_: DocTree, _: u32) ?[]const u8 {
        return null;
    }
    pub fn hasClass(_: DocTree, _: u32, _: []const u8) bool {
        return false;
    }
    pub fn attribute(_: DocTree, _: u32, _: []const u8) ?[]const u8 {
        return null;
    }
    pub fn parent(_: DocTree, el: u32) ?u32 {
        return parents[el];
    }
    pub fn previousSibling(_: DocTree, _: u32) ?u32 {
        return null;
    }
    pub fn nextSibling(_: DocTree, _: u32) ?u32 {
        return null;
    }
    pub fn isEmpty(_: DocTree, _: u32) bool {
        return false;
    }
};

// ---------------------------------------------------------------- value helpers

fn parseColor(toks: []const qcss.Token, scheme: qcss.ColorScheme) ?d2d.ColorF {
    const col = qcss.values.parseColor(toks, scheme) orelse return null;
    return switch (col) {
        .rgba => |r| .{ .r = r.r, .g = r.g, .b = r.b, .a = r.a },
        .current_color => null,
    };
}

fn resolveLength(toks: []const qcss.Token, em_px: f32) ?f32 {
    const l = qcss.values.parseLength(toks) orelse return null;
    if (!(l.value > 0)) return null;
    return switch (l.unit) {
        .px, .none => l.value,
        .pt => l.value * 4.0 / 3.0,
        .pc => l.value * 16.0,
        .in => l.value * 96.0,
        .cm => l.value * 96.0 / 2.54,
        .mm => l.value * 96.0 / 25.4,
        .q => l.value * 96.0 / 101.6,
        .em, .rem => l.value * em_px,
        .ex => l.value * em_px * 0.5,
        .ch => l.value * em_px * 0.55,
        .percent => l.value / 100.0 * em_px,
        else => null,
    };
}

fn parseLineHeight(toks: []const qcss.Token, em_px: f32) ?f32 {
    if (qcss.values.parseNumber(toks)) |n| return if (n > 0) n else null;
    if (qcss.values.parseIdent(toks)) |id| if (std.ascii.eqlIgnoreCase(id, "normal")) return theme.line_height;
    const px = resolveLength(toks, em_px) orelse return null;
    return px / em_px;
}

fn parseFontWeight(toks: []const qcss.Token) ?u32 {
    if (qcss.values.parseNumber(toks)) |n| {
        if (n >= 100 and n <= 900) return @intFromFloat(@round(n));
        return null;
    }
    const id = qcss.values.parseIdent(toks) orelse return null;
    if (std.ascii.eqlIgnoreCase(id, "normal")) return d2d.FONT_WEIGHT_NORMAL;
    if (std.ascii.eqlIgnoreCase(id, "bold")) return d2d.FONT_WEIGHT_BOLD;
    if (std.ascii.eqlIgnoreCase(id, "semibold")) return d2d.FONT_WEIGHT_SEMIBOLD;
    return null;
}

/// Parses a CSS `font-family` list (`"Georgia", 'Times New Roman', serif`) into family names.
fn parseFontFamilies(a: std.mem.Allocator, toks: []const qcss.Token) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    defer cur.deinit(a);
    for (toks) |t| {
        switch (t.kind) {
            .comma => {
                const s = std.mem.trim(u8, cur.items, " \t");
                if (s.len > 0) try out.append(a, try a.dupe(u8, s));
                cur.clearRetainingCapacity();
            },
            .string => {
                if (cur.items.len > 0) try cur.append(a, ' ');
                try cur.appendSlice(a, t.text);
            },
            .ident => {
                if (cur.items.len > 0) try cur.append(a, ' ');
                try cur.appendSlice(a, t.text);
            },
            .whitespace => {},
            else => return &.{},
        }
    }
    const s = std.mem.trim(u8, cur.items, " \t");
    if (s.len > 0) try out.append(a, try a.dupe(u8, s));
    return out.toOwnedSlice(a);
}

/// Re-serializes a custom property's token slice back into valid CSS text so it can be passed
/// to `qsvg.Theme.Variable`.
fn serializeTokens(a: std.mem.Allocator, toks: []const qcss.Token) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (toks) |t| switch (t.kind) {
        .whitespace => try out.append(a, ' '),
        .ident => try out.appendSlice(a, t.text),
        .hash => {
            try out.append(a, '#');
            try out.appendSlice(a, t.text);
        },
        .string => {
            try out.append(a, '"');
            try out.appendSlice(a, t.text);
            try out.append(a, '"');
        },
        .number => {
            var nbuf: [64]u8 = undefined;
            const s = std.fmt.bufPrint(&nbuf, "{d}", .{t.number}) catch "";
            try out.appendSlice(a, s);
        },
        .percentage => {
            var nbuf: [64]u8 = undefined;
            const s = std.fmt.bufPrint(&nbuf, "{d}%", .{t.number}) catch "";
            try out.appendSlice(a, s);
        },
        .dimension => {
            var nbuf: [64]u8 = undefined;
            const s = std.fmt.bufPrint(&nbuf, "{d}{s}", .{ t.number, t.text }) catch "";
            try out.appendSlice(a, s);
        },
        .function => {
            try out.appendSlice(a, t.text);
            try out.append(a, '(');
        },
        .comma => try out.append(a, ','),
        .lparen => try out.append(a, '('),
        .rparen => try out.append(a, ')'),
        .delim => try out.appendSlice(a, t.text),
        else => {},
    };
    const trimmed = std.mem.trim(u8, out.items, " \t");
    return a.dupe(u8, trimmed);
}

// ---------------------------------------------------------------- tests

test "cascade, light-dark, @media, var(), and SVG host variables" {
    var ds: DocumentStyle = .init(std.testing.allocator);
    defer ds.deinit();

    const project_css =
        \\:root {
        \\  --accent: light-dark(#145da0, #58a6ff);
        \\  --ink: #222222;
        \\}
        \\body {
        \\  font-family: Georgia, serif;
        \\  font-size: 18px;
        \\  line-height: 1.6;
        \\  max-width: 720px;
        \\  color: var(--ink);
        \\}
        \\a { color: var(--accent); }
        \\h1 { font-size: 2.25em; font-weight: bold; }
        \\math { font-family: "STIX Two Math"; font-size: 1.05em; }
        \\@media (prefers-color-scheme: dark) {
        \\  body { color: #eeeeee; }
        \\}
    ;
    const doc_css =
        \\body { max-width: 800px; }
    ;

    ds.load(&.{
        .{ .name = "rubrikator.css", .bytes = project_css },
        .{ .name = "doc.css", .bytes = doc_css },
    }, &.{}, false);

    try std.testing.expectEqual(@as(usize, 0), ds.diags.items.len);
    try std.testing.expectEqual(@as(f32, 18), ds.computed.body_size);
    try std.testing.expectApproxEqAbs(@as(f32, 1.6), ds.computed.line_height, 0.001);
    try std.testing.expectEqual(@as(f32, 800), ds.computed.max_width); // doc_css overrides project_css
    try std.testing.expectEqualStrings("Georgia", ds.computed.body_fonts[0]);
    try std.testing.expectEqualStrings("STIX Two Math", ds.computed.math_font.?);
    try std.testing.expectApproxEqAbs(@as(f32, 1.05), ds.computed.math_scale, 0.001);
    try std.testing.expectEqual(@as(u32, d2d.FONT_WEIGHT_BOLD), ds.computed.heading_weight[0]);

    // Light link colour from light-dark(#145da0, #58a6ff)
    const link_light = ds.computed.palette.get(.link);
    try std.testing.expectApproxEqAbs(@as(f32, 0x14) / 255.0, link_light.r, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0xa0) / 255.0, link_light.b, 0.01);

    // Exported :root SVG variable
    try std.testing.expectEqual(@as(usize, 2), ds.computed.svg_vars.len);

    // Switch to dark without re-reading disk: @media and light-dark() update!
    ds.setDark(true);
    const link_dark = ds.computed.palette.get(.link);
    try std.testing.expectApproxEqAbs(@as(f32, 0x58) / 255.0, link_dark.r, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0xff) / 255.0, link_dark.b, 0.01);
    const text_dark = ds.computed.palette.get(.text);
    try std.testing.expectApproxEqAbs(@as(f32, 0xee) / 255.0, text_dark.r, 0.01);
}

test "reports missing stylesheet and unsupported CSS property" {
    var ds: DocumentStyle = .init(std.testing.allocator);
    defer ds.deinit();

    ds.load(&.{.{ .name = "bad.css", .bytes = "body { display: flex; color: notacolor; }" }}, &.{"missing.css"}, false);
    try std.testing.expect(ds.diags.items.len >= 3);
    var wl: warnings.List = .init(std.testing.allocator);
    defer wl.deinit();
    ds.collectWarnings(&wl);
    try std.testing.expect(wl.items.items.len >= 3);
}

test "samples/project/rubrikator.css and extra.css evaluate cleanly in light and dark mode" {
    var ds: DocumentStyle = .init(std.testing.allocator);
    defer ds.deinit();

    const base_css = @embedFile("sample_rubrikator.css");
    const extra_css = @embedFile("sample_extra.css");

    ds.load(&.{.{ .name = "rubrikator.css", .bytes = base_css }}, &.{}, false);
    try std.testing.expectEqual(@as(usize, 0), ds.diags.items.len);
    try std.testing.expectEqualStrings("Cambria", ds.computed.body_fonts[0]);
    try std.testing.expectEqualStrings("Cambria Math", ds.computed.math_font.?);
    try std.testing.expectEqual(@as(f32, 780), ds.computed.max_width);
    const blue_accent = ds.computed.palette.get(.link);
    try std.testing.expect(blue_accent.b > blue_accent.r);

    // Layering extra.css overrides --accent to purple with zero warnings.
    ds.load(&.{
        .{ .name = "rubrikator.css", .bytes = base_css },
        .{ .name = "../extra.css", .bytes = extra_css },
    }, &.{}, false);
    try std.testing.expectEqual(@as(usize, 0), ds.diags.items.len);
    const purple_accent = ds.computed.palette.get(.link);
    try std.testing.expect(purple_accent.r > blue_accent.r);

    ds.setDark(true);
    try std.testing.expectEqual(@as(usize, 0), ds.diags.items.len);
    try std.testing.expect(ds.computed.svg_vars.len >= 3);
    try std.testing.expect(!ds.computed.has_math_color);

    // Explicit `math { color: light-dark(...) }` sets `has_math_color` and updates per theme.
    ds.load(&.{.{ .name = "solutions.css", .bytes = "math { color: light-dark(#145c43, #7ce0b6); }" }}, &.{}, false);
    try std.testing.expectEqual(@as(usize, 0), ds.diags.items.len);
    try std.testing.expect(ds.computed.has_math_color);
    try std.testing.expectApproxEqAbs(@as(f32, 0x14) / 255.0, ds.computed.palette.get(.math).r, 0.01);
    ds.setDark(true);
    try std.testing.expect(ds.computed.has_math_color);
    try std.testing.expectApproxEqAbs(@as(f32, 0x7c) / 255.0, ds.computed.palette.get(.math).r, 0.01);
}
