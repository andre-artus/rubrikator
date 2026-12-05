//! Callout boxes (GitHub alerts, Obsidian callouts, LaTeX tcolorbox): colours and drawing.
//! The blocks inside a box are laid out by view.zig as usual; this draws the box behind them.

const std = @import("std");
const d2d = @import("d2d.zig");
const theme = @import("theme.zig");
const dm = @import("doc.zig");
const math = @import("math.zig");
const L = std.unicode.utf8ToUtf16LeStringLiteral;
const ColorF = d2d.ColorF;

pub const pad: f32 = 12; // space inside the box above the first / below the last block
const border: f32 = 1;
const title_pad: f32 = 6;

/// A laid-out box: document coordinates, plus its title.
pub const Box = struct {
    callout: u16, // index + 1 into doc.callouts
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32 = 0,
    title: ?*d2d.TextLayout = null,
    title_h: f32 = 0, // space the title takes at the top of the box
};

pub const Colors = struct { back: ColorF, frame: ColorF, title: ColorF, title_bar: bool };

fn rgb(hex: u24) ColorF {
    return .{
        .r = @as(f32, @floatFromInt((hex >> 16) & 0xff)) / 255.0,
        .g = @as(f32, @floatFromInt((hex >> 8) & 0xff)) / 255.0,
        .b = @as(f32, @floatFromInt(hex & 0xff)) / 255.0,
    };
}

fn mix(a: ColorF, b: ColorF, t: f32) ColorF {
    return .{ .r = a.r * t + b.r * (1 - t), .g = a.g * t + b.g * (1 - t), .b = a.b * t + b.b * (1 - t) };
}

fn luma(c: ColorF) f32 {
    return 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b;
}

/// xcolor's base colours.
fn named(name: []const u8) ?ColorF {
    const table = [_]struct { []const u8, ColorF }{
        .{ "black", .{ .r = 0, .g = 0, .b = 0 } },       .{ "white", .{ .r = 1, .g = 1, .b = 1 } },
        .{ "gray", .{ .r = 0.5, .g = 0.5, .b = 0.5 } },  .{ "darkgray", .{ .r = 0.25, .g = 0.25, .b = 0.25 } },
        .{ "lightgray", .{ .r = 0.75, .g = 0.75, .b = 0.75 } }, .{ "red", .{ .r = 1, .g = 0, .b = 0 } },
        .{ "green", .{ .r = 0, .g = 1, .b = 0 } },       .{ "blue", .{ .r = 0, .g = 0, .b = 1 } },
        .{ "cyan", .{ .r = 0, .g = 1, .b = 1 } },        .{ "magenta", .{ .r = 1, .g = 0, .b = 1 } },
        .{ "yellow", .{ .r = 1, .g = 1, .b = 0 } },      .{ "orange", .{ .r = 1, .g = 0.5, .b = 0 } },
        .{ "brown", .{ .r = 0.75, .g = 0.5, .b = 0.25 } }, .{ "lime", .{ .r = 0.75, .g = 1, .b = 0 } },
        .{ "olive", .{ .r = 0.5, .g = 0.5, .b = 0 } },   .{ "pink", .{ .r = 1, .g = 0.75, .b = 0.75 } },
        .{ "purple", .{ .r = 0.75, .g = 0, .b = 0.25 } }, .{ "teal", .{ .r = 0, .g = 0.5, .b = 0.5 } },
        .{ "violet", .{ .r = 0.5, .g = 0, .b = 0.5 } },
    };
    for (table) |e| if (std.ascii.eqlIgnoreCase(name, e[0])) return e[1];
    return null;
}

/// xcolor expressions "name", "name!pct" and "name!pct!name2". The implicit second colour
/// of "name!pct" is `base` (white on paper; the page background in dark mode).
fn parse(spec: []const u8, base: ColorF) ?ColorF {
    var it = std.mem.splitScalar(u8, spec, '!');
    var c = named(std.mem.trim(u8, it.first(), " ")) orelse return null;
    while (it.next()) |pct_s| {
        const pct = std.fmt.parseFloat(f32, std.mem.trim(u8, pct_s, " ")) catch return c;
        const other = if (it.next()) |n| named(std.mem.trim(u8, n, " ")) orelse base else base;
        c = mix(c, other, std.math.clamp(pct / 100, 0, 1));
    }
    return c;
}

fn alertColor(kind: dm.CalloutKind, dark: bool) ColorF {
    return switch (kind) {
        .note, .box => rgb(if (dark) 0x4493f8 else 0x0969da),
        .tip => rgb(if (dark) 0x3fb950 else 0x1a7f37),
        .important => rgb(if (dark) 0xab7df8 else 0x8250df),
        .warning => rgb(if (dark) 0xd29922 else 0x9a6700),
        .caution => rgb(if (dark) 0xf85149 else 0xcf222e),
    };
}

pub fn colors(c: dm.Callout, pal: *const theme.Palette) Colors {
    const bg = pal.get(.bg);
    const dark = luma(bg) < 0.5;
    if (c.kind != .box) {
        const a = alertColor(c.kind, dark);
        return .{ .back = mix(a, bg, 0.08), .frame = a, .title = a, .title_bar = false };
    }
    // tcolorbox defaults: colback=black!5, colframe=black!75. Colours mix towards the page
    // background in dark mode, and dark frames are lightened so they stay visible.
    const paper: ColorF = if (dark) bg else .{ .r = 1, .g = 1, .b = 1 };
    var back = parse(if (c.back.len > 0) c.back else "black!5", paper) orelse mix(pal.get(.text), bg, 0.05);
    if (dark and std.mem.indexOfScalar(u8, c.back, '!') == null and c.back.len > 0) back = mix(back, bg, 0.25);
    if (dark and luma(back) > 0.5) back = mix(back, bg, 0.2);
    var frame = parse(if (c.frame.len > 0) c.frame else "black!75", .{ .r = 1, .g = 1, .b = 1 }) orelse pal.get(.rule);
    if (dark and luma(frame) < 0.45) frame = mix(frame, .{ .r = 1, .g = 1, .b = 1 }, 0.55);
    const title: ColorF = if (luma(frame) > 0.5) .{ .r = 0, .g = 0, .b = 0 } else .{ .r = 1, .g = 1, .b = 1 };
    return .{ .back = back, .frame = frame, .title = title, .title_bar = true };
}

/// Title text: the callout's own, or for alerts their type ("Note", "Tip", ...).
pub fn titleText(c: dm.Callout, doc: *const dm.Doc) []const u16 {
    if (c.title.len > 0) return doc.slice(c.title);
    return switch (c.kind) {
        .note => L("Note"),
        .tip => L("Tip"),
        .important => L("Important"),
        .warning => L("Warning"),
        .caution => L("Caution"),
        .box => &.{},
    };
}

/// Space the title needs at the top of the box.
pub fn titleHeight(c: dm.Callout, title: ?*d2d.TextLayout) f32 {
    const t = title orelse return 0;
    const h = t.metrics().height;
    return if (c.kind == .box) h + 2 * title_pad else h + 2;
}

pub fn paint(rt: *d2d.RenderTarget, brush: *d2d.SolidColorBrush, box: Box, c: dm.Callout, pal: *const theme.Palette) void {
    const col = colors(c, pal);
    const r: d2d.RectF = .{ .left = box.x0, .top = box.y0, .right = box.x1, .bottom = box.y1 };
    if (col.title_bar) {
        // tcolorbox: frame-coloured rounded box with the background inset, title in a bar.
        brush.setColor(col.frame);
        rt.fillRoundedRect(r, theme.radius, brush);
        const inner: d2d.RectF = .{ .left = r.left + border, .top = r.top + border, .right = r.right - border, .bottom = r.bottom - border };
        brush.setColor(col.back);
        rt.fillRoundedRect(inner, theme.radius - border, brush);
        if (box.title) |t| {
            brush.setColor(col.frame);
            rt.fillRoundedRect(.{ .left = r.left, .top = r.top, .right = r.right, .bottom = r.top + box.title_h }, theme.radius, brush);
            rt.fillRect(.{ .left = r.left, .top = r.top + box.title_h - theme.radius, .right = r.right, .bottom = r.top + box.title_h }, brush);
            brush.setColor(col.title);
            if (math.paint_ctx) |*ctx| ctx.fg = col.title; // inline formulas in the title
            rt.drawText(r.left + pad, r.top + title_pad, t, brush);
        }
    } else {
        // Alert: tinted background, accent bar on the left, title in the accent colour.
        brush.setColor(col.back);
        rt.fillRoundedRect(r, theme.radius, brush);
        brush.setColor(col.frame);
        rt.fillRect(.{ .left = r.left, .top = r.top, .right = r.left + 4, .bottom = r.bottom }, brush);
        if (box.title) |t| {
            brush.setColor(col.title);
            if (math.paint_ctx) |*ctx| ctx.fg = col.title; // inline formulas in the title
            rt.drawText(r.left + theme.quote_indent, r.top + pad, t, brush);
        }
    }
}
