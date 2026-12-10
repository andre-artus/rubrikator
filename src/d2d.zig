//! Minimal hand-written Direct2D / DirectWrite COM bindings.
//! Vtable slots we don't call are padded; slot numbers are noted for reference.

const std = @import("std");
const w = @import("win32.zig");
const HRESULT = w.HRESULT;
const BOOL = w.BOOL;

pub const GUID = extern struct { a: u32, b: u16, c: u16, d: [8]u8 };

pub fn succeeded(hr: HRESULT) bool {
    return hr >= 0;
}
pub const RECREATE_TARGET: HRESULT = @bitCast(@as(u32, 0x8899000C));

const Pad = ?*const anyopaque;
const Self = *anyopaque;

pub const IUnknownVtbl = extern struct {
    QueryInterface: *const fn (Self, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (Self) callconv(.winapi) u32,
    Release: *const fn (Self) callconv(.winapi) u32,
};

pub fn release(obj: anytype) void {
    _ = @as(*const *const IUnknownVtbl, @ptrCast(@alignCast(obj))).*.Release(@ptrCast(obj));
}

// ---------------------------------------------------------------- D2D types
pub const ColorF = extern struct { r: f32, g: f32, b: f32, a: f32 = 1 };
pub const Point2F = extern struct { x: f32, y: f32 };
pub const RectF = extern struct { left: f32, top: f32, right: f32, bottom: f32 };
pub const RoundedRect = extern struct { rect: RectF, rx: f32, ry: f32 };
pub const SizeU = extern struct { width: u32, height: u32 };
pub const Matrix3x2F = extern struct {
    m11: f32 = 1, m12: f32 = 0, m21: f32 = 0, m22: f32 = 1, dx: f32 = 0, dy: f32 = 0,
    pub fn translation(x: f32, y: f32) Matrix3x2F {
        return .{ .dx = x, .dy = y };
    }
    pub fn scaling(x: f32, y: f32) Matrix3x2F {
        return .{ .m11 = x, .m22 = y };
    }
    pub fn rotation(radians: f32) Matrix3x2F {
        const c = @cos(radians);
        const s = @sin(radians);
        return .{ .m11 = c, .m12 = s, .m21 = -s, .m22 = c };
    }
    /// a then b (row vectors: p * a * b).
    pub fn mul(a: Matrix3x2F, b: Matrix3x2F) Matrix3x2F {
        return .{
            .m11 = a.m11 * b.m11 + a.m12 * b.m21,
            .m12 = a.m11 * b.m12 + a.m12 * b.m22,
            .m21 = a.m21 * b.m11 + a.m22 * b.m21,
            .m22 = a.m21 * b.m12 + a.m22 * b.m22,
            .dx = a.dx * b.m11 + a.dy * b.m21 + b.dx,
            .dy = a.dx * b.m12 + a.dy * b.m22 + b.dy,
        };
    }
};
pub const RenderTargetProperties = extern struct {
    type: u32 = 0,
    format: u32 = 0,
    alpha_mode: u32 = 0,
    dpi_x: f32 = 0,
    dpi_y: f32 = 0,
    usage: u32 = 0,
    min_level: u32 = 0,
};
pub const HwndRenderTargetProperties = extern struct {
    hwnd: w.HWND,
    size: SizeU,
    present_options: u32 = 0,
};
pub const BitmapProperties = extern struct {
    format: u32 = 87, // DXGI_FORMAT_B8G8R8A8_UNORM
    alpha_mode: u32 = 1, // D2D1_ALPHA_MODE_PREMULTIPLIED
    dpi_x: f32 = 96,
    dpi_y: f32 = 96,
};
pub const Bitmap = extern struct { vtbl: *const IUnknownVtbl };
pub const BITMAP_INTERPOLATION_NEAREST_NEIGHBOR = 0;
pub const BITMAP_INTERPOLATION_LINEAR = 1;
pub const DRAW_TEXT_OPTIONS_CLIP = 0x2;
pub const DRAW_TEXT_OPTIONS_ENABLE_COLOR_FONT = 0x4;
pub const ANTIALIAS_MODE_ALIASED = 1;

pub const Factory = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [7]Pad, // 3..9
        CreatePathGeometry: *const fn (Self, *?*PathGeometry) callconv(.winapi) HRESULT, // 10
        CreateStrokeStyle: *const fn (Self, *const StrokeStyleProperties, ?[*]const f32, u32, *?*StrokeStyle) callconv(.winapi) HRESULT, // 11
        _p12: [2]Pad, // 12..13
        CreateHwndRenderTarget: *const fn (Self, *const RenderTargetProperties, *const HwndRenderTargetProperties, *?*RenderTarget) callconv(.winapi) HRESULT, // 14
    },
    pub fn createPath(self: *Factory) ?*PathGeometry {
        var out: ?*PathGeometry = null;
        _ = self.vtbl.CreatePathGeometry(self, &out);
        return out;
    }
    pub fn createRoundStrokeStyle(self: *Factory) ?*StrokeStyle {
        var out: ?*StrokeStyle = null;
        const props: StrokeStyleProperties = .{
            .start_cap = CAP_STYLE_ROUND,
            .end_cap = CAP_STYLE_ROUND,
            .dash_cap = CAP_STYLE_ROUND,
            .line_join = LINE_JOIN_ROUND,
        };
        _ = self.vtbl.CreateStrokeStyle(self, &props, null, 0, &out);
        return out;
    }
    /// ID2D1Factory1 IID (inherits all ID2D1Factory slots 0..16, and lets qwire's Direct2D
    /// player call Factory1 methods on the factory returned by RenderTarget::GetFactory).
    pub const iid = GUID{ .a = 0xbb12d362, .b = 0xdaee, .c = 0x4b9a, .d = .{ 0xaa, 0x1d, 0x14, 0xba, 0x40, 0x1c, 0xfa, 0x1f } };
};

pub extern "d2d1" fn D2D1CreateFactory(factory_type: u32, riid: *const GUID, options: ?*const anyopaque, out: *?*Factory) callconv(.winapi) HRESULT;

pub const SolidColorBrush = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [5]Pad, // 3..7
        SetColor: *const fn (Self, *const ColorF) callconv(.winapi) void, // 8
    },
    pub fn setColor(self: *SolidColorBrush, c: ColorF) void {
        self.vtbl.SetColor(self, &c);
    }
};

pub const RenderTarget = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        GetFactory: *const fn (Self, *?*Factory) callconv(.winapi) void, // 3
        CreateBitmap: *const fn (Self, SizeU, ?*const anyopaque, u32, *const BitmapProperties, *?*Bitmap) callconv(.winapi) HRESULT, // 4
        _p5: [3]Pad, // 5..7
        CreateSolidColorBrush: *const fn (Self, *const ColorF, ?*const anyopaque, *?*SolidColorBrush) callconv(.winapi) HRESULT, // 8
        _p9: [6]Pad, // 9..14
        DrawLine: *const fn (Self, Point2F, Point2F, *SolidColorBrush, f32, ?*anyopaque) callconv(.winapi) void, // 15
        DrawRectangle: *const fn (Self, *const RectF, *SolidColorBrush, f32, ?*anyopaque) callconv(.winapi) void, // 16
        FillRectangle: *const fn (Self, *const RectF, *SolidColorBrush) callconv(.winapi) void, // 17
        DrawRoundedRectangle: *const fn (Self, *const RoundedRect, *SolidColorBrush, f32, ?*anyopaque) callconv(.winapi) void, // 18
        FillRoundedRectangle: *const fn (Self, *const RoundedRect, *SolidColorBrush) callconv(.winapi) void, // 19
        _p20: [2]Pad, // 20..21
        DrawGeometry: *const fn (Self, *PathGeometry, *SolidColorBrush, f32, ?*StrokeStyle) callconv(.winapi) void, // 22
        FillGeometry: *const fn (Self, *PathGeometry, *SolidColorBrush, ?*anyopaque) callconv(.winapi) void, // 23
        _p24: [2]Pad, // 24..25
        DrawBitmap: *const fn (Self, *Bitmap, ?*const RectF, f32, u32, ?*const RectF) callconv(.winapi) void, // 26
        _p27: Pad, // 27 DrawText
        DrawTextLayout: *const fn (Self, Point2F, *TextLayout, *SolidColorBrush, u32) callconv(.winapi) void, // 28
        _p29: Pad, // 29
        SetTransform: *const fn (Self, *const Matrix3x2F) callconv(.winapi) void, // 30
        GetTransform: *const fn (Self, *Matrix3x2F) callconv(.winapi) void, // 31
        _p32: [13]Pad, // 32..44
        PushAxisAlignedClip: *const fn (Self, *const RectF, u32) callconv(.winapi) void, // 45
        PopAxisAlignedClip: *const fn (Self) callconv(.winapi) void, // 46
        Clear: *const fn (Self, ?*const ColorF) callconv(.winapi) void, // 47
        BeginDraw: *const fn (Self) callconv(.winapi) void, // 48
        EndDraw: *const fn (Self, ?*u64, ?*u64) callconv(.winapi) HRESULT, // 49
        _p50: Pad, // 50
        SetDpi: *const fn (Self, f32, f32) callconv(.winapi) void, // 51
        _p52: [6]Pad, // 52..57
        Resize: *const fn (Self, *const SizeU) callconv(.winapi) HRESULT, // 58
    },

    /// Bitmap from premultiplied BGRA pixels (rows of `width * 4` bytes).
    pub fn createBitmap(self: *RenderTarget, width: u32, height: u32, pixels: []const u8) ?*Bitmap {
        var out: ?*Bitmap = null;
        _ = self.vtbl.CreateBitmap(self, .{ .width = width, .height = height }, pixels.ptr, width * 4, &.{}, &out);
        return out;
    }
    pub fn drawBitmap(self: *RenderTarget, b: *Bitmap, dest: RectF) void {
        self.vtbl.DrawBitmap(self, b, &dest, 1, BITMAP_INTERPOLATION_LINEAR, null);
    }
    /// `drawBitmap` with a chosen interpolation (`BITMAP_INTERPOLATION_*`).
    pub fn drawBitmapInterp(self: *RenderTarget, b: *Bitmap, dest: RectF, interp: u32) void {
        self.vtbl.DrawBitmap(self, b, &dest, 1, interp, null);
    }
    pub fn createBrush(self: *RenderTarget, c: ColorF) ?*SolidColorBrush {
        var out: ?*SolidColorBrush = null;
        _ = self.vtbl.CreateSolidColorBrush(self, &c, null, &out);
        return out;
    }
    pub fn fillRect(self: *RenderTarget, r: RectF, b: *SolidColorBrush) void {
        self.vtbl.FillRectangle(self, &r, b);
    }
    pub fn fillRoundedRect(self: *RenderTarget, r: RectF, radius: f32, b: *SolidColorBrush) void {
        self.vtbl.FillRoundedRectangle(self, &.{ .rect = r, .rx = radius, .ry = radius }, b);
    }
    pub fn drawRoundedRect(self: *RenderTarget, r: RectF, radius: f32, b: *SolidColorBrush, width: f32) void {
        self.vtbl.DrawRoundedRectangle(self, &.{ .rect = r, .rx = radius, .ry = radius }, b, width, null);
    }
    pub fn getFactory(self: *RenderTarget) ?*Factory {
        var out: ?*Factory = null;
        self.vtbl.GetFactory(self, &out);
        return out;
    }
    pub fn drawLine(self: *RenderTarget, a: Point2F, b_: Point2F, b: *SolidColorBrush, width: f32) void {
        self.vtbl.DrawLine(self, a, b_, b, width, null);
    }
    pub fn drawStyledLine(self: *RenderTarget, a: Point2F, b_: Point2F, b: *SolidColorBrush, width: f32, style: ?*StrokeStyle) void {
        self.vtbl.DrawLine(self, a, b_, b, width, style);
    }
    pub fn drawText(self: *RenderTarget, x: f32, y: f32, layout: *TextLayout, b: *SolidColorBrush) void {
        self.vtbl.DrawTextLayout(self, .{ .x = x, .y = y }, layout, b, DRAW_TEXT_OPTIONS_ENABLE_COLOR_FONT);
    }
    pub fn drawGeometry(self: *RenderTarget, g: *PathGeometry, b: *SolidColorBrush, width: f32, style: ?*StrokeStyle) void {
        self.vtbl.DrawGeometry(self, g, b, width, style);
    }
    pub fn fillGeometry(self: *RenderTarget, g: *PathGeometry, b: *SolidColorBrush) void {
        self.vtbl.FillGeometry(self, g, b, null);
    }
    pub fn drawRect(self: *RenderTarget, r: RectF, b: *SolidColorBrush, width: f32) void {
        self.vtbl.DrawRectangle(self, &r, b, width, null);
    }
    pub fn getTransform(self: *RenderTarget) Matrix3x2F {
        var m: Matrix3x2F = .{};
        self.vtbl.GetTransform(self, &m);
        return m;
    }
    pub fn setTransform(self: *RenderTarget, m: Matrix3x2F) void {
        self.vtbl.SetTransform(self, &m);
    }
    pub fn pushClip(self: *RenderTarget, r: RectF) void {
        self.vtbl.PushAxisAlignedClip(self, &r, ANTIALIAS_MODE_ALIASED);
    }
    pub fn popClip(self: *RenderTarget) void {
        self.vtbl.PopAxisAlignedClip(self);
    }
    pub fn clear(self: *RenderTarget, c: ColorF) void {
        self.vtbl.Clear(self, &c);
    }
    pub fn beginDraw(self: *RenderTarget) void {
        self.vtbl.BeginDraw(self);
    }
    pub fn endDraw(self: *RenderTarget) HRESULT {
        return self.vtbl.EndDraw(self, null, null);
    }
    pub fn setDpi(self: *RenderTarget, dpi: f32) void {
        self.vtbl.SetDpi(self, dpi, dpi);
    }
    pub fn resize(self: *RenderTarget, width: u32, height: u32) void {
        _ = self.vtbl.Resize(self, &.{ .width = width, .height = height });
    }
};

pub const FILL_MODE_WINDING = 1;
pub const FIGURE_BEGIN_FILLED = 0;
pub const FIGURE_BEGIN_HOLLOW = 1;
pub const FIGURE_END_OPEN = 0;
pub const FIGURE_END_CLOSED = 1;
pub const CAP_STYLE_ROUND = 2;
pub const LINE_JOIN_ROUND = 2;
pub const DASH_STYLE_SOLID = 0;
pub const StrokeStyle = extern struct { vtbl: *const IUnknownVtbl };
pub const StrokeStyleProperties = extern struct {
    start_cap: u32 = 0,
    end_cap: u32 = 0,
    dash_cap: u32 = 0,
    line_join: u32 = 0,
    miter_limit: f32 = 10,
    dash_style: u32 = DASH_STYLE_SOLID,
    dash_offset: f32 = 0,
};
pub const BezierSegment = extern struct { p1: Point2F, p2: Point2F, p3: Point2F };
pub const QuadraticBezierSegment = extern struct { p1: Point2F, p2: Point2F };

pub const PathGeometry = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [14]Pad, // 3..16 (resource + geometry methods)
        Open: *const fn (Self, *?*GeometrySink) callconv(.winapi) HRESULT, // 17
    },
    pub fn open(self: *PathGeometry) ?*GeometrySink {
        var out: ?*GeometrySink = null;
        _ = self.vtbl.Open(self, &out);
        return out;
    }
};

pub const GeometrySink = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        SetFillMode: *const fn (Self, u32) callconv(.winapi) void, // 3
        _p4: Pad, // 4 SetSegmentFlags
        BeginFigure: *const fn (Self, Point2F, u32) callconv(.winapi) void, // 5
        _p6: [2]Pad, // 6..7 AddLines, AddBeziers
        EndFigure: *const fn (Self, u32) callconv(.winapi) void, // 8
        Close: *const fn (Self) callconv(.winapi) HRESULT, // 9
        AddLine: *const fn (Self, Point2F) callconv(.winapi) void, // 10
        AddBezier: *const fn (Self, *const BezierSegment) callconv(.winapi) void, // 11
        AddQuadraticBezier: *const fn (Self, *const QuadraticBezierSegment) callconv(.winapi) void, // 12
    },
};

// ---------------------------------------------------------------- DirectWrite
pub const FONT_WEIGHT_NORMAL = 400;
pub const FONT_WEIGHT_SEMIBOLD = 600;
pub const FONT_WEIGHT_BOLD = 700;
pub const FONT_STYLE_NORMAL = 0;
pub const FONT_STYLE_ITALIC = 2;
pub const FONT_STRETCH_NORMAL = 5;
pub const TEXT_ALIGNMENT_LEADING = 0;
pub const TEXT_ALIGNMENT_TRAILING = 1;
pub const TEXT_ALIGNMENT_CENTER = 2;
pub const WORD_WRAPPING_WRAP = 0;
pub const WORD_WRAPPING_NO_WRAP = 1;
pub const LINE_SPACING_METHOD_UNIFORM = 1;

pub const TextRange = extern struct { start: u32, length: u32 };
pub const LineMetrics = extern struct {
    length: u32,
    trailing_whitespace_length: u32,
    newline_length: u32,
    height: f32,
    baseline: f32,
    is_trimmed: BOOL,
};

/// IDWriteInlineObject, implemented in Zig: an object (e.g. a formula) that sits in the
/// text flow. DirectWrite asks for its metrics during layout and calls Draw when painting.
pub const InlineObject = extern struct {
    vtbl: *const Vtbl,
    pub const Vtbl = extern struct {
        unk: IUnknownVtbl,
        Draw: *const fn (*InlineObject, ?*anyopaque, ?*anyopaque, f32, f32, BOOL, BOOL, ?*anyopaque) callconv(.winapi) HRESULT,
        GetMetrics: *const fn (*InlineObject, *InlineObjectMetrics) callconv(.winapi) HRESULT,
        GetOverhangMetrics: *const fn (*InlineObject, *OverhangMetrics) callconv(.winapi) HRESULT,
        GetBreakConditions: *const fn (*InlineObject, *u32, *u32) callconv(.winapi) HRESULT,
    };
    pub const iid = GUID{ .a = 0x8339FDE3, .b = 0x106F, .c = 0x47ab, .d = .{ 0x83, 0x73, 0x1C, 0x62, 0x95, 0xEB, 0x10, 0xB3 } };
};
pub const InlineObjectMetrics = extern struct { width: f32, height: f32, baseline: f32, supports_sideways: BOOL };
pub const OverhangMetrics = extern struct { left: f32, top: f32, right: f32, bottom: f32 };
pub const IID_IUnknown = GUID{ .a = 0, .b = 0, .c = 0, .d = .{ 0xC0, 0, 0, 0, 0, 0, 0, 0x46 } };
pub const TextMetrics = extern struct {
    left: f32,
    top: f32,
    width: f32,
    width_incl_trailing: f32,
    height: f32,
    layout_width: f32,
    layout_height: f32,
    max_bidi_depth: u32,
    line_count: u32,
};
pub const HitTestMetrics = extern struct {
    text_position: u32,
    length: u32,
    left: f32,
    top: f32,
    width: f32,
    height: f32,
    bidi_level: u32,
    is_text: BOOL,
    is_trimmed: BOOL,
};

pub const DWriteFactory = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        GetSystemFontCollection: *const fn (Self, *?*FontCollection, BOOL) callconv(.winapi) HRESULT, // 3
        _p4: [11]Pad, // 4..14
        CreateTextFormat: *const fn (Self, w.WSTR, ?*anyopaque, u32, u32, u32, f32, w.WSTR, *?*TextFormat) callconv(.winapi) HRESULT, // 15
        _p16: [2]Pad, // 16..17
        CreateTextLayout: *const fn (Self, [*]const u16, u32, *TextFormat, f32, f32, *?*TextLayout) callconv(.winapi) HRESULT, // 18
    },
    pub const iid = GUID{ .a = 0xb859ee5a, .b = 0xd838, .c = 0x4b5b, .d = .{ 0xa2, 0xe8, 0x1a, 0xdc, 0x7d, 0x93, 0xdb, 0x48 } };

    pub fn createTextFormat(self: *DWriteFactory, family: w.WSTR, weight: u32, style: u32, size: f32) ?*TextFormat {
        var out: ?*TextFormat = null;
        _ = self.vtbl.CreateTextFormat(self, family, null, weight, style, FONT_STRETCH_NORMAL, size, w.L("en-us"), &out);
        return out;
    }
    pub fn createTextLayout(self: *DWriteFactory, text: []const u16, format: *TextFormat, max_w: f32) ?*TextLayout {
        var out: ?*TextLayout = null;
        _ = self.vtbl.CreateTextLayout(self, text.ptr, @intCast(text.len), format, max_w, 1e6, &out);
        return out;
    }
    pub fn hasFamily(self: *DWriteFactory, name: w.WSTR) bool {
        var coll: ?*FontCollection = null;
        if (!succeeded(self.vtbl.GetSystemFontCollection(self, &coll, w.FALSE))) return false;
        const c = coll orelse return false;
        defer release(c);
        var index: u32 = 0;
        var exists: BOOL = 0;
        _ = c.vtbl.FindFamilyName(c, name, &index, &exists);
        return exists != 0;
    }
};

pub extern "dwrite" fn DWriteCreateFactory(factory_type: u32, iid: *const GUID, out: *?*DWriteFactory) callconv(.winapi) HRESULT;

pub const FontCollection = extern struct {
    vtbl: *const extern struct {
        unk: IUnknownVtbl,
        _p3: [2]Pad, // 3..4
        FindFamilyName: *const fn (Self, w.WSTR, *u32, *BOOL) callconv(.winapi) HRESULT, // 5
    },
};

/// IDWriteTextFormat slots 3..27 (shared by IDWriteTextLayout).
const TextFormatVtbl = extern struct {
    unk: IUnknownVtbl,
    SetTextAlignment: *const fn (Self, u32) callconv(.winapi) HRESULT, // 3
    SetParagraphAlignment: *const fn (Self, u32) callconv(.winapi) HRESULT, // 4
    SetWordWrapping: *const fn (Self, u32) callconv(.winapi) HRESULT, // 5
    _p6: [2]Pad, // 6..7
    SetIncrementalTabStop: *const fn (Self, f32) callconv(.winapi) HRESULT, // 8
    _p9: Pad, // 9
    SetLineSpacing: *const fn (Self, u32, f32, f32) callconv(.winapi) HRESULT, // 10
    _p11: [17]Pad, // 11..27
};

pub const LINE_SPACING_METHOD_PROPORTIONAL = 2;
pub const LineSpacing = extern struct {
    method: u32,
    height: f32,
    baseline: f32,
    leading_before: f32,
    font_line_gap_usage: u32 = 0,
};

/// IDWriteTextFormat2 (Windows 10): line spacing with a struct (needed for proportional spacing).
const TextFormat2 = extern struct {
    vtbl: *const extern struct {
        fmt: TextFormatVtbl, // 0..27
        _p28: [8]Pad, // 28..35 (IDWriteTextFormat1)
        SetLineSpacing: *const fn (Self, *const LineSpacing) callconv(.winapi) HRESULT, // 36
    },
    const iid = GUID{ .a = 0xF67E0EDD, .b = 0x9E3D, .c = 0x4ECC, .d = .{ 0x8C, 0x32, 0x41, 0x83, 0x25, 0x3D, 0xFE, 0x70 } };
};

pub const TextFormat = extern struct {
    vtbl: *const TextFormatVtbl,
    /// Proportional line spacing: lines grow with tall content (inline formulas), unlike
    /// uniform spacing. Returns false if IDWriteTextFormat2 isn't available.
    pub fn setProportionalSpacing(self: *TextFormat, factor: f32) bool {
        var f2: ?*anyopaque = null;
        if (!succeeded(self.vtbl.unk.QueryInterface(self, &TextFormat2.iid, &f2))) return false;
        const fmt2: *TextFormat2 = @ptrCast(@alignCast(f2.?));
        defer release(fmt2);
        return succeeded(fmt2.vtbl.SetLineSpacing(fmt2, &.{
            .method = LINE_SPACING_METHOD_PROPORTIONAL,
            .height = factor,
            .baseline = factor,
            .leading_before = 0,
        }));
    }
    pub fn setAlignment(self: *TextFormat, a: u32) void {
        _ = self.vtbl.SetTextAlignment(self, a);
    }
    pub fn setWrapping(self: *TextFormat, wrap: u32) void {
        _ = self.vtbl.SetWordWrapping(self, wrap);
    }
    pub fn setTabStop(self: *TextFormat, v: f32) void {
        _ = self.vtbl.SetIncrementalTabStop(self, v);
    }
    pub fn setLineSpacing(self: *TextFormat, spacing: f32, baseline: f32) void {
        _ = self.vtbl.SetLineSpacing(self, LINE_SPACING_METHOD_UNIFORM, spacing, baseline);
    }
};

pub const TextLayout = extern struct {
    vtbl: *const extern struct {
        fmt: TextFormatVtbl, // 0..27
        SetMaxWidth: *const fn (Self, f32) callconv(.winapi) HRESULT, // 28
        SetMaxHeight: *const fn (Self, f32) callconv(.winapi) HRESULT, // 29
        _p30: Pad, // 30
        SetFontFamilyName: *const fn (Self, w.WSTR, TextRange) callconv(.winapi) HRESULT, // 31
        SetFontWeight: *const fn (Self, u32, TextRange) callconv(.winapi) HRESULT, // 32
        SetFontStyle: *const fn (Self, u32, TextRange) callconv(.winapi) HRESULT, // 33
        _p34: Pad, // 34
        SetFontSize: *const fn (Self, f32, TextRange) callconv(.winapi) HRESULT, // 35
        SetUnderline: *const fn (Self, BOOL, TextRange) callconv(.winapi) HRESULT, // 36
        SetStrikethrough: *const fn (Self, BOOL, TextRange) callconv(.winapi) HRESULT, // 37
        SetDrawingEffect: *const fn (Self, ?*anyopaque, TextRange) callconv(.winapi) HRESULT, // 38
        SetInlineObject: *const fn (Self, ?*InlineObject, TextRange) callconv(.winapi) HRESULT, // 39
        _p40: [19]Pad, // 40..58
        GetLineMetrics: *const fn (Self, ?[*]LineMetrics, u32, *u32) callconv(.winapi) HRESULT, // 59
        GetMetrics: *const fn (Self, *TextMetrics) callconv(.winapi) HRESULT, // 60
        _p61: [2]Pad, // 61..62
        DetermineMinWidth: *const fn (Self, *f32) callconv(.winapi) HRESULT, // 63
        HitTestPoint: *const fn (Self, f32, f32, *BOOL, *BOOL, *HitTestMetrics) callconv(.winapi) HRESULT, // 64
        HitTestTextPosition: *const fn (Self, u32, BOOL, *f32, *f32, *HitTestMetrics) callconv(.winapi) HRESULT, // 65
        HitTestTextRange: *const fn (Self, u32, u32, f32, f32, ?[*]HitTestMetrics, u32, *u32) callconv(.winapi) HRESULT, // 66
    },

    pub fn setAlignment(self: *TextLayout, a: u32) void {
        _ = self.vtbl.fmt.SetTextAlignment(self, a);
    }
    pub fn setMaxWidth(self: *TextLayout, v: f32) void {
        _ = self.vtbl.SetMaxWidth(self, v);
    }
    pub fn setFamily(self: *TextLayout, name: w.WSTR, r: TextRange) void {
        _ = self.vtbl.SetFontFamilyName(self, name, r);
    }
    pub fn setWeight(self: *TextLayout, weight: u32, r: TextRange) void {
        _ = self.vtbl.SetFontWeight(self, weight, r);
    }
    pub fn setItalic(self: *TextLayout, r: TextRange) void {
        _ = self.vtbl.SetFontStyle(self, FONT_STYLE_ITALIC, r);
    }
    pub fn setSize(self: *TextLayout, size: f32, r: TextRange) void {
        _ = self.vtbl.SetFontSize(self, size, r);
    }
    pub fn setUnderline(self: *TextLayout, r: TextRange) void {
        _ = self.vtbl.SetUnderline(self, w.TRUE, r);
    }
    pub fn setStrike(self: *TextLayout, r: TextRange) void {
        _ = self.vtbl.SetStrikethrough(self, w.TRUE, r);
    }
    pub fn setBrush(self: *TextLayout, brush: *SolidColorBrush, r: TextRange) void {
        _ = self.vtbl.SetDrawingEffect(self, brush, r);
    }
    pub fn setInline(self: *TextLayout, obj: *InlineObject, r: TextRange) void {
        _ = self.vtbl.SetInlineObject(self, obj, r);
    }
    pub fn setWrapping(self: *TextLayout, wrap: u32) void {
        _ = self.vtbl.fmt.SetWordWrapping(@ptrCast(self), wrap);
    }
    /// Baseline of the first line (distance from the top).
    pub fn firstBaseline(self: *TextLayout) f32 {
        // GetLineMetrics fills nothing unless the buffer holds every line.
        var lm: [1024]LineMetrics = undefined;
        var n: u32 = 0;
        if (self.vtbl.GetLineMetrics(self, &lm, lm.len, &n) < 0 or n == 0) return 0;
        return lm[0].baseline;
    }
    /// Fills `buf` with visual line metrics. Returns false (with `actual` set) if `buf` is too small.
    pub fn getLineMetrics(self: *TextLayout, buf: []LineMetrics, actual: *u32) bool {
        return succeeded(self.vtbl.GetLineMetrics(self, buf.ptr, @intCast(buf.len), actual));
    }
    pub fn metrics(self: *TextLayout) TextMetrics {
        var m: TextMetrics = undefined;
        _ = self.vtbl.GetMetrics(self, &m);
        return m;
    }
    pub fn minWidth(self: *TextLayout) f32 {
        var v: f32 = 0;
        _ = self.vtbl.DetermineMinWidth(self, &v);
        return v;
    }
    /// Returns the text position under (x, y) if the point is inside the text.
    pub fn hitTest(self: *TextLayout, x: f32, y: f32) ?u32 {
        var trailing: BOOL = 0;
        var inside: BOOL = 0;
        var m: HitTestMetrics = undefined;
        if (!succeeded(self.vtbl.HitTestPoint(self, x, y, &trailing, &inside, &m))) return null;
        return if (inside != 0) m.text_position else null;
    }
    /// Returns the caret position under (x, y) only if the point is directly inside the text.
    pub fn hitTestCaret(self: *TextLayout, x: f32, y: f32) ?u32 {
        var trailing: BOOL = 0;
        var inside: BOOL = 0;
        var m: HitTestMetrics = undefined;
        if (!succeeded(self.vtbl.HitTestPoint(self, x, y, &trailing, &inside, &m))) return null;
        if (inside == 0) return null;
        return m.text_position + (if (trailing != 0) m.length else 0);
    }
    /// The caret position nearest to (x, y), even outside the text (for selecting).
    pub fn positionAt(self: *TextLayout, x: f32, y: f32) u32 {
        var trailing: BOOL = 0;
        var inside: BOOL = 0;
        var m: HitTestMetrics = undefined;
        if (!succeeded(self.vtbl.HitTestPoint(self, x, y, &trailing, &inside, &m))) return 0;
        return m.text_position + (if (trailing != 0) m.length else 0);
    }
    pub const CaretPos = struct { x: f32, y: f32, h: f32 };
    /// Caret coordinates (relative to layout origin) for `pos`.
    pub fn caretPos(self: *TextLayout, pos: u32) ?CaretPos {
        var px: f32 = 0;
        var py: f32 = 0;
        var m: HitTestMetrics = undefined;
        if (!succeeded(self.vtbl.HitTestTextPosition(self, pos, w.FALSE, &px, &py, &m))) return null;
        return .{ .x = px, .y = m.top, .h = m.height };
    }
    pub const RangeRects = struct {
        items: []HitTestMetrics,
        owned: ?[]HitTestMetrics = null,

        pub fn deinit(self: RangeRects, alloc: std.mem.Allocator) void {
            if (self.owned) |b| alloc.free(b);
        }
    };

    /// Fills `out` with the rectangles covering a text range; returns how many.
    pub fn rangeRects(self: *TextLayout, start: u32, len: u32, out: []HitTestMetrics) []HitTestMetrics {
        var n: u32 = 0;
        if (!succeeded(self.vtbl.HitTestTextRange(self, start, len, 0, 0, out.ptr, @intCast(out.len), &n))) return out[0..0];
        return out[0..@min(n, out.len)];
    }

    /// Like `rangeRects`, retrying with a heap allocation if the range spans more rectangles
    /// than `out` can hold (`E_NOT_SUFFICIENT_BUFFER`).
    pub fn rangeRectsAlloc(self: *TextLayout, alloc: std.mem.Allocator, start: u32, len: u32, out: []HitTestMetrics) RangeRects {
        var n: u32 = 0;
        if (succeeded(self.vtbl.HitTestTextRange(self, start, len, 0, 0, out.ptr, @intCast(out.len), &n))) {
            return .{ .items = out[0..@min(n, out.len)] };
        }
        if (n <= out.len) return .{ .items = out[0..0] };
        const buf = alloc.alloc(HitTestMetrics, n) catch return .{ .items = out[0..0] };
        var got: u32 = 0;
        if (!succeeded(self.vtbl.HitTestTextRange(self, start, len, 0, 0, buf.ptr, @intCast(buf.len), &got))) {
            alloc.free(buf);
            return .{ .items = out[0..0] };
        }
        return .{ .items = buf[0..@min(got, buf.len)], .owned = buf };
    }
};
