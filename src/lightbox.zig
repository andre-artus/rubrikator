//! Full-window image lightbox / zoom inspector.
//! Double-clicking a block-level SVG, or a raster image shrunk to fit its column, opens it
//! fitted to the window; wheel / +/- zoom anchored to the pointer (SVGs stay razor-sharp via
//! Direct2D vector playback), drag / arrows pan, PgUp / PgDn / [ / ] / buttons step through
//! all such images in the document, and Esc or clicking the dimmed backdrop closes it.

const std = @import("std");
const d2d = @import("d2d.zig");
const dm = @import("doc.zig");
const images = @import("images.zig");
const view = @import("view.zig");
const w = @import("win32.zig");
const L = std.unicode.utf8ToUtf16LeStringLiteral;

const gpa = std.heap.smp_allocator;

pub const Button = enum { close, prev, next, zoom_out, zoom_fit, zoom_actual, zoom_in };

pub const Hit = union(enum) {
    backdrop,
    image,
    hud,
    button: Button,
};

const close_size: f32 = 34;
const nav_w: f32 = 38;
const nav_h: f32 = 56;
const edge_pad: f32 = 16;
const hud_h: f32 = 34;
const hud_btn_w: f32 = 28;
const hud_fit_w: f32 = 34;
const hud_btn_h: f32 = 26;
const hud_pad_x: f32 = 12;
const hud_gap: f32 = 4;
const hud_controls_w: f32 = 10 + hud_btn_w + hud_gap + hud_fit_w + hud_gap + hud_fit_w + hud_gap + hud_btn_w;
const pan_pad: f32 = 40;
const stage_top: f32 = 48;
const stage_bot: f32 = 66;

fn glyphText(b: Button) []const u16 {
    return switch (b) {
        .close => L("\u{E711}"), // Cancel
        .prev => L("\u{E76B}"), // ChevronLeft
        .next => L("\u{E76C}"), // ChevronRight
        .zoom_out => L("\u{E738}"), // Remove (-)
        .zoom_in => L("\u{E710}"), // Add (+)
        .zoom_fit => L("Fit"),
        .zoom_actual => L("1:1"),
    };
}

pub const Lightbox = struct {
    open: bool = false,
    img: u32 = 0, // current doc.images index
    items: std.ArrayList(u32) = .empty, // the zoomable doc.images indices, in document order
    pos: usize = 0, // index into `items`

    raster: bool = false, // `img` is a bitmap (1:1 means one image pixel per screen pixel)
    dpi: f32 = 96, // of the window, kept current by the caller (and by `paint`)

    scale: f32 = 1.0, // DIPs per SVG CSS px / image pixel
    pan_x: f32 = 0, // image centre offset from viewport centre (DIPs)
    pan_y: f32 = 0,
    fitted: bool = true,

    // Interaction state:
    hover: ?Button = null,
    pressed: ?Button = null,
    dragging: bool = false,
    drag_moved: bool = false,
    drag_x: f32 = 0,
    drag_y: f32 = 0,
    backdrop_down: bool = false,
    hud_w: f32 = 280,

    // Cached device-independent DirectWrite layouts for button icons:
    glyphs: [std.enums.values(Button).len]?*d2d.TextLayout = @splat(null),

    /// Creates button glyph layouts once (device-independent, no brushes).
    pub fn init(lb: *Lightbox, dw: *d2d.DWriteFactory) void {
        const icon_fmt = dw.createTextFormat(L("Segoe MDL2 Assets"), d2d.FONT_WEIGHT_NORMAL, d2d.FONT_STYLE_NORMAL, 14);
        defer if (icon_fmt) |f| d2d.release(f);
        if (icon_fmt) |f| f.setAlignment(d2d.TEXT_ALIGNMENT_CENTER);

        const nav_fmt = dw.createTextFormat(L("Segoe MDL2 Assets"), d2d.FONT_WEIGHT_NORMAL, d2d.FONT_STYLE_NORMAL, 18);
        defer if (nav_fmt) |f| d2d.release(f);
        if (nav_fmt) |f| f.setAlignment(d2d.TEXT_ALIGNMENT_CENTER);

        const fit_fmt = dw.createTextFormat(L("Segoe UI"), d2d.FONT_WEIGHT_NORMAL, d2d.FONT_STYLE_NORMAL, 12.5);
        defer if (fit_fmt) |f| d2d.release(f);
        if (fit_fmt) |f| f.setAlignment(d2d.TEXT_ALIGNMENT_CENTER);

        for (std.enums.values(Button), &lb.glyphs) |b, *slot| {
            const fmt = switch (b) {
                .prev, .next => nav_fmt,
                .zoom_fit, .zoom_actual => fit_fmt,
                else => icon_fmt,
            } orelse continue;
            const bw: f32 = switch (b) {
                .close => close_size,
                .prev, .next => nav_w,
                .zoom_fit, .zoom_actual => hud_fit_w,
                .zoom_out, .zoom_in => hud_btn_w,
            };
            slot.* = dw.createTextLayout(glyphText(b), fmt, bw);
        }
    }

    pub fn deinit(lb: *Lightbox) void {
        for (&lb.glyphs) |*g| {
            if (g.*) |l| d2d.release(l);
            g.* = null;
        }
        lb.items.deinit(gpa);
        lb.open = false;
    }

    /// Opens the lightbox on `img_index`, one of `items` (the document's zoomable images, in
    /// order, as `View.zoomableImages` lists them) so the user can step through them.
    /// Returns true if opened.
    pub fn openImage(lb: *Lightbox, items: []const u32, imgs: *const images.Store, img_index: u32, vw: f32, vh: f32) bool {
        const found = std.mem.indexOfScalar(u32, items, img_index) orelse return false;
        lb.items.clearRetainingCapacity();
        lb.items.appendSlice(gpa, items) catch return false;
        lb.pos = found;
        lb.setImage(imgs, img_index);
        lb.open = true;
        lb.clearInput();
        const lk = imgs.look(img_index);
        lb.resetFit(vw, vh, lk.w, lk.h);
        return true;
    }

    /// Refreshes the image list (`items`, as for `openImage`) after a live reload of the same
    /// document. Closes if no image is left.
    pub fn syncDocument(lb: *Lightbox, items: []const u32, imgs: *const images.Store, vw: f32, vh: f32) void {
        if (!lb.open) return;
        lb.items.clearRetainingCapacity();
        lb.items.appendSlice(gpa, items) catch {};
        if (lb.items.items.len == 0) {
            lb.close();
            return;
        }
        if (lb.pos >= lb.items.items.len) lb.pos = lb.items.items.len - 1;
        lb.setImage(imgs, lb.items.items[lb.pos]);
        const lk = imgs.look(lb.img);
        lb.onResize(vw, vh, lk.w, lk.h);
    }

    fn setImage(lb: *Lightbox, imgs: *const images.Store, img_index: u32) void {
        lb.img = img_index;
        lb.raster = !imgs.isSvgImage(img_index);
    }

    pub fn close(lb: *Lightbox) void {
        lb.open = false;
        lb.clearInput();
    }

    pub fn clearInput(lb: *Lightbox) void {
        lb.hover = null;
        lb.pressed = null;
        lb.dragging = false;
        lb.drag_moved = false;
        lb.backdrop_down = false;
    }

    pub fn hasMultiple(lb: *const Lightbox) bool {
        return lb.items.items.len > 1;
    }

    /// Steps to the previous (`dir < 0`) or next (`dir > 0`) image in the list.
    pub fn step(lb: *Lightbox, dir: i32, imgs: *const images.Store, vw: f32, vh: f32) bool {
        const n = lb.items.items.len;
        if (n <= 1) return false;
        const next: usize = @intCast(@mod(@as(i64, @intCast(lb.pos)) + dir, @as(i64, @intCast(n))));
        lb.pos = next;
        lb.setImage(imgs, lb.items.items[next]);
        lb.dragging = false;
        lb.drag_moved = false;
        const lk = imgs.look(lb.img);
        lb.resetFit(vw, vh, lk.w, lk.h);
        return true;
    }

    // ---------------------------------------------------------------- geometry & zoom math

    pub fn fitScale(lb: *const Lightbox, vw: f32, vh: f32, img_w: f32, img_h: f32) f32 {
        if (!(img_w > 0) or !(img_h > 0)) return 1.0;
        const pad_x: f32 = if (lb.hasMultiple()) edge_pad + nav_w + 18 else 36;
        const avail_w = @max(64.0, vw - 2 * pad_x);
        const avail_h = @max(64.0, vh - stage_top - stage_bot);
        const raw = @min(avail_w / img_w, avail_h / img_h);
        return std.math.clamp(raw, 0.1, 4.0);
    }

    fn minScale(fit: f32) f32 {
        return @min(0.25, fit * 0.5);
    }

    fn maxScale(fit: f32) f32 {
        return @max(16.0, fit * 16.0);
    }

    pub fn resetFit(lb: *Lightbox, vw: f32, vh: f32, img_w: f32, img_h: f32) void {
        lb.scale = lb.fitScale(vw, vh, img_w, img_h);
        lb.pan_x = 0;
        lb.pan_y = 0;
        lb.fitted = true;
    }

    /// The scale for "actual size": one image pixel per screen pixel for a bitmap (so
    /// independent of display scaling), one DIP per CSS px for an SVG.
    pub fn naturalScale(lb: *const Lightbox) f32 {
        return if (lb.raster and lb.dpi > 0) 96.0 / lb.dpi else 1.0;
    }

    pub fn atNatural(lb: *const Lightbox) bool {
        return @abs(lb.scale - lb.naturalScale()) <= lb.naturalScale() * 1e-3;
    }

    /// Actual size, centred.
    pub fn setNaturalScale(lb: *Lightbox, vw: f32, vh: f32, img_w: f32, img_h: f32) void {
        lb.scale = lb.naturalScale();
        lb.pan_x = 0;
        lb.pan_y = 0;
        lb.fitted = false;
        lb.clampPan(vw, vh, img_w, img_h);
    }

    /// Zooms by `factor` keeping the SVG point under `(ax, ay)` fixed on screen.
    pub fn zoomAt(lb: *Lightbox, vw: f32, vh: f32, img_w: f32, img_h: f32, ax: f32, ay: f32, factor: f32) void {
        if (!(img_w > 0) or !(img_h > 0)) return;
        const fit = lb.fitScale(vw, vh, img_w, img_h);
        const old_scale = lb.scale;
        const new_scale = std.math.clamp(old_scale * factor, minScale(fit), maxScale(fit));
        if (@abs(new_scale - old_scale) < 1e-5) return;
        const ratio = new_scale / old_scale;
        const cx = vw * 0.5 + lb.pan_x;
        const cy = vh * 0.5 + lb.pan_y;
        const dx = ax - cx;
        const dy = ay - cy;
        lb.scale = new_scale;
        lb.pan_x = ax - vw * 0.5 - dx * ratio;
        lb.pan_y = ay - vh * 0.5 - dy * ratio;
        lb.fitted = false;
        lb.clampPan(vw, vh, img_w, img_h);
    }

    /// Double-click toggle: if currently at fit scale, zoom in at `(ax, ay)` (a bitmap to
    /// actual size, if that is a real change, else 2.5×); otherwise reset to fit.
    pub fn toggleZoomAt(lb: *Lightbox, vw: f32, vh: f32, img_w: f32, img_h: f32, ax: f32, ay: f32) void {
        const fit = lb.fitScale(vw, vh, img_w, img_h);
        if (lb.fitted or @abs(lb.scale - fit) <= fit * 0.05) {
            const to_natural = lb.naturalScale() / lb.scale;
            const factor: f32 = if (lb.raster and @abs(to_natural - 1) > 0.05) to_natural else 2.5;
            lb.zoomAt(vw, vh, img_w, img_h, ax, ay, factor);
        } else {
            lb.resetFit(vw, vh, img_w, img_h);
        }
    }

    pub fn canPanX(lb: *const Lightbox, vw: f32, img_w: f32) bool {
        return img_w * lb.scale > vw - 2 * pan_pad;
    }

    pub fn canPanY(lb: *const Lightbox, vh: f32, img_h: f32) bool {
        return img_h * lb.scale > vh - 2 * pan_pad;
    }

    pub fn panBy(lb: *Lightbox, vw: f32, vh: f32, img_w: f32, img_h: f32, dx: f32, dy: f32) void {
        lb.pan_x += dx;
        lb.pan_y += dy;
        lb.fitted = false;
        lb.clampPan(vw, vh, img_w, img_h);
    }

    pub fn onResize(lb: *Lightbox, vw: f32, vh: f32, img_w: f32, img_h: f32) void {
        if (lb.fitted) {
            lb.resetFit(vw, vh, img_w, img_h);
        } else {
            lb.clampPan(vw, vh, img_w, img_h);
        }
    }

    pub fn clampPan(lb: *Lightbox, vw: f32, vh: f32, img_w: f32, img_h: f32) void {
        const w_scaled = img_w * lb.scale;
        const h_scaled = img_h * lb.scale;
        const avail_w = @max(0.0, vw - 2 * pan_pad);
        const avail_h = @max(0.0, vh - 2 * pan_pad);
        const max_x = @max(0.0, (w_scaled - avail_w) * 0.5);
        const max_y = @max(0.0, (h_scaled - avail_h) * 0.5);
        lb.pan_x = std.math.clamp(lb.pan_x, -max_x, max_x);
        lb.pan_y = std.math.clamp(lb.pan_y, -max_y, max_y);
    }

    pub fn imageRect(lb: *const Lightbox, vw: f32, vh: f32, img_w: f32, img_h: f32) d2d.RectF {
        const sw = img_w * lb.scale;
        const sh = img_h * lb.scale;
        const cx = vw * 0.5 + lb.pan_x;
        const cy = vh * 0.5 + lb.pan_y;
        return .{
            .left = cx - sw * 0.5,
            .top = cy - sh * 0.5,
            .right = cx + sw * 0.5,
            .bottom = cy + sh * 0.5,
        };
    }

    fn hudRect(lb: *const Lightbox, vw: f32, vh: f32) d2d.RectF {
        const pw = @min(lb.hud_w, @max(180.0, vw - 32));
        const left = (vw - pw) * 0.5;
        const top = vh - edge_pad - hud_h;
        return .{ .left = left, .top = top, .right = left + pw, .bottom = top + hud_h };
    }

    pub fn buttonRect(lb: *const Lightbox, b: Button, vw: f32, vh: f32) d2d.RectF {
        switch (b) {
            .close => return .{
                .left = vw - edge_pad - close_size,
                .top = 14,
                .right = vw - edge_pad,
                .bottom = 14 + close_size,
            },
            .prev => {
                const top = (vh - nav_h) * 0.5;
                return .{ .left = edge_pad, .top = top, .right = edge_pad + nav_w, .bottom = top + nav_h };
            },
            .next => {
                const top = (vh - nav_h) * 0.5;
                return .{ .left = vw - edge_pad - nav_w, .top = top, .right = vw - edge_pad, .bottom = top + nav_h };
            },
            .zoom_out, .zoom_fit, .zoom_actual, .zoom_in => {
                const hr = lb.hudRect(vw, vh);
                const top = hr.top + (hud_h - hud_btn_h) * 0.5;
                const right_in = hr.right - 6;
                const left_in = right_in - hud_btn_w;
                const left_actual = left_in - hud_gap - hud_fit_w;
                const left_fit = left_actual - hud_gap - hud_fit_w;
                const left_out = left_fit - hud_gap - hud_btn_w;
                return switch (b) {
                    .zoom_out => .{ .left = left_out, .top = top, .right = left_out + hud_btn_w, .bottom = top + hud_btn_h },
                    .zoom_fit => .{ .left = left_fit, .top = top, .right = left_fit + hud_fit_w, .bottom = top + hud_btn_h },
                    .zoom_actual => .{ .left = left_actual, .top = top, .right = left_actual + hud_fit_w, .bottom = top + hud_btn_h },
                    .zoom_in => .{ .left = left_in, .top = top, .right = left_in + hud_btn_w, .bottom = top + hud_btn_h },
                    else => unreachable,
                };
            },
        }
    }

    pub fn hitTest(lb: *const Lightbox, vw: f32, vh: f32, img_w: f32, img_h: f32, x: f32, y: f32) Hit {
        for (std.enums.values(Button)) |b| {
            if ((b == .prev or b == .next) and !lb.hasMultiple()) continue;
            if (inRect(lb.buttonRect(b, vw, vh), x, y)) return .{ .button = b };
        }
        if (inRect(lb.hudRect(vw, vh), x, y)) return .hud;
        if (inRect(lb.imageRect(vw, vh, img_w, img_h), x, y)) return .image;
        return .backdrop;
    }

    // ---------------------------------------------------------------- painting

    pub fn paint(
        lb: *Lightbox,
        rt: *d2d.RenderTarget,
        res: *const view.Res,
        imgs: *images.Store,
        pill_fmt: ?*d2d.TextFormat,
        vw: f32,
        vh: f32,
        dpi: f32,
        dark: bool,
    ) void {
        if (!lb.open) return;
        lb.dpi = dpi;
        const scratch = res.scratch orelse return;
        // Drawn under the caller's transform: (0, 0) is the top-left of the area it covers.

        // 1. Dimmed full-window backdrop.
        scratch.setColor(if (dark)
            .{ .r = 0.0, .g = 0.0, .b = 0.0, .a = 0.82 }
        else
            .{ .r = 0.06, .g = 0.09, .b = 0.16, .a = 0.72 });
        rt.fillRect(.{ .left = 0, .top = 0, .right = vw, .bottom = vh }, scratch);

        // 2. Image card (SVG: direct vector playback; raster: its bitmap), clipped to the window.
        const lk = imgs.look(lb.img);
        if (lk.w > 0 and lk.h > 0) {
            const ir = lb.imageRect(vw, vh, lk.w, lk.h);
            const vp: d2d.RectF = .{ .left = 0, .top = 0, .right = vw, .bottom = vh };
            rt.pushClip(vp);
            rt.fillRect(ir, res.brush(.bg));
            if (lk.svg) {
                imgs.beginPaint(rt, dpi);
                imgs.drawSvgVector(lb.img, rt, ir, vp);
                imgs.endPaint();
            } else if (lk.bitmap) |bm| {
                // Snapped to whole screen pixels so 1:1 is exact; magnified past actual size,
                // pixels stay square rather than smoothed.
                const sr = snapToDevice(ir, rt.getTransform(), dpi);
                const magnified = lb.scale > lb.naturalScale() * 1.001;
                rt.drawBitmapInterp(bm, sr, if (magnified) d2d.BITMAP_INTERPOLATION_NEAREST_NEIGHBOR else d2d.BITMAP_INTERPOLATION_LINEAR);
            } else {
                rt.fillRect(ir, res.brush(.code_bg));
            }
            rt.drawRect(ir, res.brush(.rule), 1);
            rt.popClip();
        }

        // 3. Top-right Close button and optional left/right Prev/Next buttons.
        lb.paintStandaloneButton(rt, res, .close, vw, vh);
        if (lb.hasMultiple()) {
            lb.paintStandaloneButton(rt, res, .prev, vw, vh);
            lb.paintStandaloneButton(rt, res, .next, vw, vh);
        }

        // 4. Bottom-center HUD pill (filename · counter · zoom% | − Fit +).
        lb.paintHud(rt, res, imgs, pill_fmt, vw, vh);
    }

    fn paintStandaloneButton(lb: *const Lightbox, rt: *d2d.RenderTarget, res: *const view.Res, b: Button, vw: f32, vh: f32) void {
        const r = lb.buttonRect(b, vw, vh);
        const lit = lb.hover == b or lb.pressed == b;
        const bg_ink: @import("theme.zig").Ink = if (lb.pressed == b) .rule else if (lit) .inline_bg else .code_bg;
        rt.fillRoundedRect(r, 6, res.brush(bg_ink));
        rt.drawRoundedRect(r, 6, res.brush(.rule), 1);
        if (lb.glyphs[@intFromEnum(b)]) |lay| {
            const m = lay.metrics();
            rt.drawText(r.left, r.top + (r.bottom - r.top - m.height) * 0.5, lay, res.brush(.text));
        }
    }

    fn paintHud(lb: *Lightbox, rt: *d2d.RenderTarget, res: *const view.Res, imgs: *const images.Store, pill_fmt: ?*d2d.TextFormat, vw: f32, vh: f32) void {
        const fmt = pill_fmt orelse res.body orelse return;
        var name_buf: [260]u8 = undefined;
        const name = imgs.nameUtf8(lb.img, &name_buf);
        // Relative to actual size, so 1:1 reads 100% (for a bitmap: on any display scaling).
        const pct: u32 = @max(1, @as(u32, @intFromFloat(@round(lb.scale / lb.naturalScale() * 100.0))));

        var txt_buf: [360]u8 = undefined;
        const label = if (lb.hasMultiple())
            std.fmt.bufPrint(&txt_buf, "{s}  \u{00b7}  {d} / {d}  \u{00b7}  {d}%", .{ name, lb.pos + 1, lb.items.items.len, pct }) catch name
        else
            std.fmt.bufPrint(&txt_buf, "{s}  \u{00b7}  {d}%", .{ name, pct }) catch name;

        var wbuf: [360]u16 = undefined;
        const n = w.MultiByteToWideChar(w.CP_UTF8, 0, label.ptr, @intCast(label.len), &wbuf, wbuf.len);
        const max_label_w = @max(80.0, vw - 32 - hud_pad_x * 2 - hud_controls_w - 8);
        const lay = if (n > 0) res.dw.createTextLayout(wbuf[0..@intCast(n)], fmt, max_label_w) else null;
        defer if (lay) |l| d2d.release(l);

        const label_w = if (lay) |l| @min(l.metrics().width, max_label_w) else 80.0;
        lb.hud_w = hud_pad_x + label_w + hud_controls_w + 14;
        const hr = lb.hudRect(vw, vh);

        rt.fillRoundedRect(hr, 6, res.brush(.code_bg));
        rt.drawRoundedRect(hr, 6, res.brush(.rule), 1);

        if (lay) |l| {
            const m = l.metrics();
            const text_right = lb.buttonRect(.zoom_out, vw, vh).left - 10;
            rt.pushClip(.{ .left = hr.left + hud_pad_x, .top = hr.top, .right = text_right, .bottom = hr.bottom });
            rt.drawText(hr.left + hud_pad_x, hr.top + (hud_h - m.height) * 0.5, l, res.brush(.text));
            rt.popClip();
        }

        // Vertical divider before the zoom buttons.
        const div_x = lb.buttonRect(.zoom_out, vw, vh).left - 6;
        rt.fillRect(.{ .left = div_x, .top = hr.top + 6, .right = div_x + 1, .bottom = hr.bottom - 6 }, res.brush(.rule));

        for ([_]Button{ .zoom_out, .zoom_fit, .zoom_actual, .zoom_in }) |b| {
            const r = lb.buttonRect(b, vw, vh);
            if (lb.pressed == b) {
                rt.fillRoundedRect(r, 4, res.brush(.rule));
            } else if (lb.hover == b) {
                rt.fillRoundedRect(r, 4, res.brush(.inline_bg));
            }
            if (lb.glyphs[@intFromEnum(b)]) |gl| {
                const m = gl.metrics();
                const current = (b == .zoom_fit and lb.fitted) or (b == .zoom_actual and lb.atNatural());
                const ink: @import("theme.zig").Ink = if (current) .muted else .text;
                rt.drawText(r.left, r.top + (r.bottom - r.top - m.height) * 0.5, gl, res.brush(ink));
            }
        }
    }
};

/// Moves `r`'s top-left corner onto a whole device pixel (under translation `m`), keeping its
/// size in device pixels whole too.
fn snapToDevice(r: d2d.RectF, m: d2d.Matrix3x2F, dpi: f32) d2d.RectF {
    const k = if (dpi > 0) dpi / 96.0 else 1.0;
    const left = @round((r.left + m.dx) * k) / k - m.dx;
    const top = @round((r.top + m.dy) * k) / k - m.dy;
    return .{
        .left = left,
        .top = top,
        .right = left + @round((r.right - r.left) * k) / k,
        .bottom = top + @round((r.bottom - r.top) * k) / k,
    };
}

fn inRect(r: d2d.RectF, x: f32, y: f32) bool {
    return x >= r.left and x < r.right and y >= r.top and y < r.bottom;
}

// ---------------------------------------------------------------- tests

test "lightbox fit scale, cursor-anchored zoom, pan clamp, and double-click toggle" {
    var lb: Lightbox = .{ .open = true };
    defer lb.items.deinit(gpa);
    try lb.items.appendSlice(gpa, &.{ 0, 1, 2 });

    const vw: f32 = 1000;
    const vh: f32 = 700;
    const iw: f32 = 800;
    const ih: f32 = 500;

    lb.resetFit(vw, vh, iw, ih);
    try std.testing.expect(lb.fitted);
    try std.testing.expect(lb.scale > 1.0 and lb.scale < 1.25);
    try std.testing.expectEqual(@as(f32, 0), lb.pan_x);
    try std.testing.expectEqual(@as(f32, 0), lb.pan_y);

    // Zoom 3× anchored at off-center point (650, 420): the SVG point under (650, 420) must stay fixed.
    const ax: f32 = 650;
    const ay: f32 = 420;
    const before_r = lb.imageRect(vw, vh, iw, ih);
    const svg_u = (ax - before_r.left) / (before_r.right - before_r.left);
    const svg_v = (ay - before_r.top) / (before_r.bottom - before_r.top);

    lb.zoomAt(vw, vh, iw, ih, ax, ay, 3.0);
    try std.testing.expect(!lb.fitted);
    const after_r = lb.imageRect(vw, vh, iw, ih);
    const after_u = (ax - after_r.left) / (after_r.right - after_r.left);
    const after_v = (ay - after_r.top) / (after_r.bottom - after_r.top);
    try std.testing.expectApproxEqAbs(svg_u, after_u, 1e-4);
    try std.testing.expectApproxEqAbs(svg_v, after_v, 1e-4);

    // Extreme pan is clamped so the diagram never leaves the viewport.
    lb.panBy(vw, vh, iw, ih, 100_000, -100_000);
    const clamped_r = lb.imageRect(vw, vh, iw, ih);
    try std.testing.expect(clamped_r.left <= pan_pad + 0.5);
    try std.testing.expect(clamped_r.bottom >= vh - pan_pad - 0.5);

    // Double-click while zoomed resets to fit; double-click at fit zooms 2.5×.
    lb.toggleZoomAt(vw, vh, iw, ih, ax, ay);
    try std.testing.expect(lb.fitted);
    const fit = lb.scale;
    lb.toggleZoomAt(vw, vh, iw, ih, ax, ay);
    try std.testing.expect(!lb.fitted);
    try std.testing.expectApproxEqAbs(fit * 2.5, lb.scale, 0.01);

    // Hit-testing distinguishes buttons, HUD, image, and backdrop.
    const close_r = lb.buttonRect(.close, vw, vh);
    try std.testing.expectEqual(Hit{ .button = .close }, lb.hitTest(vw, vh, iw, ih, close_r.left + 5, close_r.top + 5));
    const prev_r = lb.buttonRect(.prev, vw, vh);
    try std.testing.expectEqual(Hit{ .button = .prev }, lb.hitTest(vw, vh, iw, ih, prev_r.left + 5, prev_r.top + 5));
    lb.resetFit(vw, vh, 200, 100);
    try std.testing.expectEqual(Hit.backdrop, lb.hitTest(vw, vh, 200, 100, 5, 5));
    try std.testing.expectEqual(Hit.image, lb.hitTest(vw, vh, 200, 100, vw * 0.5, vh * 0.5));
}

test "lightbox actual size: 1:1 screen pixels for bitmaps, double-click toggles fit and 1:1" {
    const vw: f32 = 1000;
    const vh: f32 = 700;
    const iw: f32 = 3000; // a bitmap bigger than the window
    const ih: f32 = 2000;

    // Bitmap on a 150% display: actual size is 2/3 DIP per image pixel, and reads 100%.
    var lb: Lightbox = .{ .open = true, .raster = true, .dpi = 144 };
    lb.resetFit(vw, vh, iw, ih);
    try std.testing.expect(!lb.atNatural());
    lb.setNaturalScale(vw, vh, iw, ih);
    try std.testing.expectApproxEqAbs(@as(f32, 96.0 / 144.0), lb.scale, 1e-6);
    try std.testing.expect(lb.atNatural() and !lb.fitted);

    // Double-click at fit goes straight to 1:1 (keeping the point under the pointer), and back.
    lb.resetFit(vw, vh, iw, ih);
    lb.toggleZoomAt(vw, vh, iw, ih, 300, 200);
    try std.testing.expect(lb.atNatural());
    lb.toggleZoomAt(vw, vh, iw, ih, 300, 200);
    try std.testing.expect(lb.fitted);

    // An SVG's actual size stays 1 DIP per CSS px, and double-click zooms 2.5×.
    var sv: Lightbox = .{ .open = true, .raster = false, .dpi = 144 };
    try std.testing.expectEqual(@as(f32, 1.0), sv.naturalScale());
    sv.resetFit(vw, vh, 800, 500);
    const fit = sv.scale;
    sv.toggleZoomAt(vw, vh, 800, 500, 500, 350);
    try std.testing.expectApproxEqAbs(fit * 2.5, sv.scale, 0.01);

    // The 1:1 button sits in the HUD between Fit and +.
    const r = lb.buttonRect(.zoom_actual, vw, vh);
    try std.testing.expectEqual(Hit{ .button = .zoom_actual }, lb.hitTest(vw, vh, iw, ih, r.left + 3, r.top + 3));
    try std.testing.expect(lb.buttonRect(.zoom_fit, vw, vh).right <= r.left);
    try std.testing.expect(r.right <= lb.buttonRect(.zoom_in, vw, vh).left);

    // Snapping lands corners and sizes on whole device pixels (at 150%, under an offset).
    const m: d2d.Matrix3x2F = .{ .dx = 10.3, .dy = 0.4 };
    const sr = snapToDevice(.{ .left = 3.1, .top = 7.7, .right = 203.5, .bottom = 107.2 }, m, 144);
    for ([_]f32{ (sr.left + m.dx) * 1.5, (sr.top + m.dy) * 1.5, (sr.right - sr.left) * 1.5, (sr.bottom - sr.top) * 1.5 }) |dev| {
        try std.testing.expectApproxEqAbs(@round(dev), dev, 1e-3);
    }
}

test "lightbox opens block SVGs and shrunk rasters, steps across them, and paints onto Direct2D" {
    var d2f: ?*d2d.Factory = null;
    try std.testing.expect(d2d.succeeded(d2d.D2D1CreateFactory(0, &d2d.Factory.iid, null, &d2f)));
    defer d2d.release(d2f.?);

    var dw: ?*d2d.DWriteFactory = null;
    try std.testing.expect(d2d.succeeded(d2d.DWriteCreateFactory(0, &d2d.DWriteFactory.iid, &dw)));
    defer d2d.release(dw.?);

    const src =
        \\Inline ![ok](samples/images/ok.svg) is not a block SVG.
        \\
        \\![Plate](samples/images/plate.png)
        \\
        \\![Logo](samples/images/logo.svg) ![Features](samples/images/features.svg)
        \\
        \\![Fractions](samples/images/fractions.svg)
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
    imgs.decodePendingRastersForTest();

    var res: view.Res = .{ .dw = dw.?, .mono = L("Consolas") };
    res.buildFormats();
    defer res.releaseFormats();

    var lb: Lightbox = .{};
    lb.init(dw.?);
    defer lb.deinit();

    var items: std.ArrayList(u32) = .empty;
    defer items.deinit(gpa);


    const pill_fmt = dw.?.createTextFormat(L("Segoe UI"), d2d.FONT_WEIGHT_NORMAL, d2d.FONT_STYLE_NORMAL, 12.5);
    defer if (pill_fmt) |pf| d2d.release(pf);

    const hwnd = w.CreateWindowExW(0, w.L("STATIC"), w.L(""), 0, 0, 0, 900, 650, null, null, null, null) orelse return error.TestUnexpectedResult;
    defer _ = w.DestroyWindow(hwnd);

    for ([_]u32{ 0, 1 }) |rt_type| {
        var rt: ?*d2d.RenderTarget = null;
        const hr = d2f.?.vtbl.CreateHwndRenderTarget(d2f.?, &.{ .type = rt_type, .dpi_x = 144, .dpi_y = 144 }, &.{
            .hwnd = hwnd,
            .size = .{ .width = 900, .height = 650 },
        }, &rt);
        try std.testing.expect(d2d.succeeded(hr));
        defer d2d.release(rt.?);

        res.createBrushes(rt.?, &@import("theme.zig").dark);
        defer res.releaseBrushes();
        imgs.decodePendingRastersForTest(); // releaseBitmaps sent the PNG back to pending
        imgs.realize(rt.?);
        try std.testing.expect(imgs.look(1).bitmap != null);

        // Wide column: plate.png (360 px) shows at natural size, so only the block SVGs zoom.
        {
            var v: view.View = .{};
            defer v.release();
            v.build(&res, doc, &imgs, 900, 0);
            v.zoomableImages(doc, &imgs, res.zoom, &items, gpa);
            try std.testing.expectEqualSlices(u32, &.{ 2, 3, 4 }, items.items);
        }
        // Image 0 is an inline SVG and image 1 the unshrunk PNG: both rejected.
        try std.testing.expect(!lb.openImage(items.items, &imgs, 0, 900, 650));
        try std.testing.expect(!lb.openImage(items.items, &imgs, 1, 900, 650));

        // Image 2 is logo.svg (first of 3 block SVGs: logo, features, fractions).
        try std.testing.expect(lb.openImage(items.items, &imgs, 2, 900, 650));
        try std.testing.expectEqual(@as(usize, 3), lb.items.items.len);
        try std.testing.expectEqual(@as(usize, 0), lb.pos);
        try std.testing.expect(lb.step(1, &imgs, 900, 650));
        try std.testing.expectEqual(@as(usize, 1), lb.pos);
        try std.testing.expectEqual(@as(u32, 3), lb.img);
        try std.testing.expect(lb.step(-1, &imgs, 900, 650));
        try std.testing.expectEqual(@as(usize, 0), lb.pos);
        try std.testing.expect(lb.step(-1, &imgs, 900, 650)); // wraps to last
        try std.testing.expectEqual(@as(usize, 2), lb.pos);

        // Narrow column: the PNG is shrunk to fit, so it joins the list (in document order) and opens.
        {
            var v: view.View = .{};
            defer v.release();
            v.build(&res, doc, &imgs, 200, 0);
            v.zoomableImages(doc, &imgs, res.zoom, &items, gpa);
            try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3, 4 }, items.items);
        }
        try std.testing.expect(lb.openImage(items.items, &imgs, 1, 900, 650));
        try std.testing.expectEqual(@as(usize, 0), lb.pos);
        try std.testing.expectEqual(@as(f32, 360), imgs.look(1).w);
        try std.testing.expectEqualStrings("plate.png", imgs.nameUtf8(1, &.{}));


        // Paint the PNG and an SVG at fit zoom and deeply zoomed (6×), on both GPU and
        // software render targets.
        for ([_]u32{ 1, 2 }) |img| {
            try std.testing.expect(lb.openImage(items.items, &imgs, img, 900, 650));
            for ([_]f32{ 1.0, 6.0 }) |factor| {
                if (factor > 1.0) {
                    const lk = imgs.look(lb.img);
                    lb.zoomAt(900, 650, lk.w, lk.h, 450, 325, factor);
                }
                rt.?.beginDraw();
                rt.?.clear(@import("theme.zig").dark.get(.bg));
                lb.paint(rt.?, &res, &imgs, pill_fmt, 900, 650, 144, true);
                try std.testing.expect(d2d.succeeded(rt.?.endDraw()));
            }
        }
        imgs.releaseBitmaps();
    }
}
