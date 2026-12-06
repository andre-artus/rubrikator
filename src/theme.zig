//! Theme: colours and typography, defined in code.

const std = @import("std");
const L = std.unicode.utf8ToUtf16LeStringLiteral;
const ColorF = @import("d2d.zig").ColorF;

pub const Ink = enum {
    bg,
    text,
    muted,
    heading,
    link, // stays in rubrikator: anchors, local Markdown, local folders
    link_out, // leaves rubrikator: web, mail, other local files
    link_broken, // local target or anchor not found
    code,
    code_bg,
    inline_bg,
    rule,
    quote_bar,
    table_border,
    table_head,
    table_alt,
    math,
    warn_bg,
    warn_fg,
    selection,
    find_match,
    find_current,
    checkbox_bg,
    checkbox_border,
    checkbox_hover,
    checkbox_fill,
    checkbox_check,
};
pub const Palette = std.enums.EnumArray(Ink, ColorF);

fn rgb(hex: u24) ColorF {
    return .{
        .r = @as(f32, @floatFromInt((hex >> 16) & 0xff)) / 255.0,
        .g = @as(f32, @floatFromInt((hex >> 8) & 0xff)) / 255.0,
        .b = @as(f32, @floatFromInt(hex & 0xff)) / 255.0,
    };
}

pub const light = Palette.init(.{
    .bg = rgb(0xffffff),
    .text = rgb(0x1f2328),
    .muted = rgb(0x59636e),
    .heading = rgb(0x1f2328),
    .link = rgb(0x0969da),
    .link_out = rgb(0x1b7c83),
    .link_broken = rgb(0xcf222e),
    .code = rgb(0x1f2328),
    .code_bg = rgb(0xf6f8fa),
    .inline_bg = rgb(0xeceff2),
    .rule = rgb(0xd1d9e0),
    .quote_bar = rgb(0xd1d9e0),
    .table_border = rgb(0xd1d9e0),
    .table_head = rgb(0xf6f8fa),
    .table_alt = rgb(0xfafbfc),
    .math = rgb(0x6639ba),
    .warn_bg = rgb(0xfff8c5),
    .warn_fg = rgb(0x9a6700),
    .selection = rgb(0xb4d5fe),
    .find_match = rgb(0xfff1a8),
    .find_current = rgb(0xffb84d),
    .checkbox_bg = rgb(0xffffff),
    .checkbox_border = rgb(0x8c959f),
    .checkbox_hover = rgb(0xeef3f9),
    .checkbox_fill = rgb(0x0969da),
    .checkbox_check = rgb(0xffffff),
});

pub const dark = Palette.init(.{
    .bg = rgb(0x0d1117),
    .text = rgb(0xe6edf3),
    .muted = rgb(0x9198a1),
    .heading = rgb(0xf0f6fc),
    .link = rgb(0x4493f8),
    .link_out = rgb(0x56d4dd),
    .link_broken = rgb(0xff7b72),
    .code = rgb(0xe6edf3),
    .code_bg = rgb(0x161b22),
    .inline_bg = rgb(0x262c36),
    .rule = rgb(0x3d444d),
    .quote_bar = rgb(0x3d444d),
    .table_border = rgb(0x3d444d),
    .table_head = rgb(0x161b22),
    .table_alt = rgb(0x11161d),
    .math = rgb(0xd2a8ff),
    .warn_bg = rgb(0x2b2412),
    .warn_fg = rgb(0xd29922),
    .selection = rgb(0x264f78),
    .find_match = rgb(0x4d3f12),
    .find_current = rgb(0x9e6a03),
    .checkbox_bg = rgb(0x0d1117),
    .checkbox_border = rgb(0x6e7681),
    .checkbox_hover = rgb(0x1b2330),
    .checkbox_fill = rgb(0x1f6feb),
    .checkbox_check = rgb(0xffffff),
});

pub const body_font = L("Segoe UI");
/// First installed family wins.
pub const mono_fonts = [_][*:0]const u16{ L("JetBrains Mono"), L("Fira Code"), L("Cascadia Mono"), L("Consolas") };
pub const math_font = L("Cambria Math");

// Sizes in DIPs (scaled by zoom).
pub const body_size: f32 = 16;
pub const line_height: f32 = 1.5; // multiple of font size
pub const code_scale: f32 = 0.875;
pub const heading_scale = [6]f32{ 2.0, 1.5, 1.25, 1.0, 0.875, 0.85 };
/// Formulas relative to the surrounding text (Cambria Math's x-height is slightly smaller than Segoe UI).
pub const math_scale: f32 = 1.1;

pub const max_width: f32 = 880;
pub const margin: f32 = 32;
pub const indent: f32 = 28; // per list level
pub const quote_indent: f32 = 20; // per quote level
pub const code_pad: f32 = 14;
pub const cell_pad_x: f32 = 12;
pub const cell_pad_y: f32 = 6;
pub const radius: f32 = 6;

// Vertical gaps, in multiples of body size.
pub const para_gap: f32 = 0.9;
pub const tight_gap: f32 = 0.25;
pub const heading_gap: f32 = 1.5;
