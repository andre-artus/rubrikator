//! Minimal hand-written Windows Imaging Component bindings: decode a file to
//! premultiplied BGRA pixels, optionally scaled and rotated (EXIF orientation).

const std = @import("std");
const w = @import("win32.zig");
const d2d = @import("d2d.zig");
const util = @import("util.zig");
const GUID = d2d.GUID;
const HRESULT = w.HRESULT;
const Pad = ?*const anyopaque;
const Self = *anyopaque;

pub const CLSID_ImagingFactory = GUID{ .a = 0xcacaf262, .b = 0x9370, .c = 0x4615, .d = .{ 0xa1, 0x3b, 0x9f, 0x55, 0x39, 0xda, 0x4c, 0x0a } };
pub const IID_ImagingFactory = GUID{ .a = 0xec5ec8a9, .b = 0xc395, .c = 0x4314, .d = .{ 0x9c, 0x77, 0x54, 0xd7, 0xa9, 0x35, 0xff, 0x70 } };
pub const PixelFormat32bppPBGRA = GUID{ .a = 0x6fddc324, .b = 0x4e03, .c = 0x4bfe, .d = .{ 0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x10 } };

const DecodeMetadataCacheOnDemand = 0;
const BitmapDitherTypeNone = 0;
const BitmapPaletteTypeCustom = 0;
const BitmapInterpolationModeFant = 3;

pub const TransformRotate90 = 0x1;
pub const TransformRotate180 = 0x2;
pub const TransformRotate270 = 0x3;
pub const TransformFlipHorizontal = 0x8;
pub const TransformFlipVertical = 0x10;

/// IWICBitmapSource slots 3..7, shared by frames, scalers, rotators and converters.
const SourceVtbl = extern struct {
    unk: d2d.IUnknownVtbl,
    GetSize: *const fn (Self, *u32, *u32) callconv(.winapi) HRESULT, // 3
    _p4: [2]Pad, // 4..5 GetPixelFormat, GetResolution
    _p6: Pad, // 6 CopyPalette
    CopyPixels: *const fn (Self, ?*const anyopaque, u32, u32, [*]u8) callconv(.winapi) HRESULT, // 7
};

pub const Source = extern struct {
    vtbl: *const SourceVtbl,
    pub fn size(self: *Source) ?[2]u32 {
        var cx: u32 = 0;
        var cy: u32 = 0;
        if (!d2d.succeeded(self.vtbl.GetSize(self, &cx, &cy))) return null;
        return .{ cx, cy };
    }
    pub fn copyPixels(self: *Source, stride: u32, buf: []u8) bool {
        return d2d.succeeded(self.vtbl.CopyPixels(self, null, stride, @intCast(buf.len), buf.ptr));
    }
};

pub const Factory = extern struct {
    vtbl: *const extern struct {
        unk: d2d.IUnknownVtbl,
        CreateDecoderFromFilename: *const fn (Self, w.WSTR, ?*const GUID, u32, u32, *?*Decoder) callconv(.winapi) HRESULT, // 3
        _p4: [6]Pad, // 4..9
        CreateFormatConverter: *const fn (Self, *?*Converter) callconv(.winapi) HRESULT, // 10
        CreateBitmapScaler: *const fn (Self, *?*Scaler) callconv(.winapi) HRESULT, // 11
        _p12: Pad, // 12 CreateBitmapClipper
        CreateBitmapFlipRotator: *const fn (Self, *?*FlipRotator) callconv(.winapi) HRESULT, // 13
    },
};

pub const Decoder = extern struct {
    vtbl: *const extern struct {
        unk: d2d.IUnknownVtbl,
        _p3: [10]Pad, // 3..12
        GetFrame: *const fn (Self, u32, *?*Frame) callconv(.winapi) HRESULT, // 13
    },
};

pub const Frame = extern struct {
    vtbl: *const extern struct {
        src: SourceVtbl, // 0..7
        GetMetadataQueryReader: *const fn (Self, *?*QueryReader) callconv(.winapi) HRESULT, // 8
    },
    pub fn source(self: *Frame) *Source {
        return @ptrCast(self);
    }
};

pub const QueryReader = extern struct {
    vtbl: *const extern struct {
        unk: d2d.IUnknownVtbl,
        _p3: [2]Pad, // 3..4
        GetMetadataByName: *const fn (Self, w.WSTR, *PropVariant) callconv(.winapi) HRESULT, // 5
    },
};

pub const PropVariant = extern struct {
    vt: u16 = 0,
    reserved: [3]u16 = .{ 0, 0, 0 },
    data: [2]u64 = .{ 0, 0 },
};
pub const VT_UI2 = 18;
pub extern "ole32" fn PropVariantClear(*PropVariant) callconv(.winapi) HRESULT;

pub const Converter = extern struct {
    vtbl: *const extern struct {
        src: SourceVtbl,
        Initialize: *const fn (Self, *Source, *const GUID, u32, ?*anyopaque, f64, u32) callconv(.winapi) HRESULT, // 8
    },
    pub fn source(self: *Converter) *Source {
        return @ptrCast(self);
    }
};

pub const Scaler = extern struct {
    vtbl: *const extern struct {
        src: SourceVtbl,
        Initialize: *const fn (Self, *Source, u32, u32, u32) callconv(.winapi) HRESULT, // 8
    },
    pub fn source(self: *Scaler) *Source {
        return @ptrCast(self);
    }
};

pub const FlipRotator = extern struct {
    vtbl: *const extern struct {
        src: SourceVtbl,
        Initialize: *const fn (Self, *Source, u32) callconv(.winapi) HRESULT, // 8
    },
    pub fn source(self: *FlipRotator) *Source {
        return @ptrCast(self);
    }
};

pub extern "ole32" fn CoCreateInstance(clsid: *const GUID, outer: ?*anyopaque, ctx: u32, iid: *const GUID, out: *?*anyopaque) callconv(.winapi) HRESULT;
pub const CLSCTX_INPROC_SERVER = 0x1;

pub fn createFactory() ?*Factory {
    var out: ?*anyopaque = null;
    if (!d2d.succeeded(CoCreateInstance(&CLSID_ImagingFactory, null, CLSCTX_INPROC_SERVER, &IID_ImagingFactory, &out))) return null;
    return @ptrCast(@alignCast(out));
}

pub const Info = struct {
    w: u32, // size as displayed (after orientation)
    h: u32,
    orient: u8, // EXIF orientation 1..8
};

fn openFrame(f: *Factory, path: []const u8, decoder: *?*Decoder) ?*Frame {
    var wp = util.WidePath.init(std.heap.smp_allocator, path) catch return null;
    defer wp.deinit(std.heap.smp_allocator);
    if (!d2d.succeeded(f.vtbl.CreateDecoderFromFilename(f, wp.slice(), null, w.GENERIC_READ, DecodeMetadataCacheOnDemand, decoder))) return null;
    var frame: ?*Frame = null;
    if (!d2d.succeeded(decoder.*.?.vtbl.GetFrame(decoder.*.?, 0, &frame))) return null;
    return frame;
}

/// EXIF orientation (1 if absent): JPEG stores it under /app1/ifd, TIFF under /ifd.
fn orientation(frame: *Frame) u8 {
    var reader: ?*QueryReader = null;
    if (!d2d.succeeded(frame.vtbl.GetMetadataQueryReader(frame, &reader))) return 1;
    const r = reader orelse return 1;
    defer d2d.release(r);
    for ([_]w.WSTR{ w.L("/app1/ifd/{ushort=274}"), w.L("/ifd/{ushort=274}") }) |q| {
        var pv: PropVariant = .{};
        if (d2d.succeeded(r.vtbl.GetMetadataByName(r, q, &pv))) {
            defer _ = PropVariantClear(&pv);
            if (pv.vt == VT_UI2) {
                const v: u16 = @truncate(pv.data[0]);
                if (v >= 1 and v <= 8) return @intCast(v);
            }
        }
    }
    return 1;
}

/// Reads just the header: displayed size and orientation.
pub fn probe(f: *Factory, path: []const u8) ?Info {
    var decoder: ?*Decoder = null;
    defer if (decoder) |dec| d2d.release(dec);
    const frame = openFrame(f, path, &decoder) orelse return null;
    defer d2d.release(frame);
    const sz = frame.source().size() orelse return null;
    const o = orientation(frame);
    const swap = o >= 5; // 5..8 rotate by 90 or 270 degrees
    return .{ .w = if (swap) sz[1] else sz[0], .h = if (swap) sz[0] else sz[1], .orient = o };
}

pub const Pixels = struct { data: []u8, w: u32, h: u32 };

/// Decodes to premultiplied BGRA, downscaled so the longest side is at most `max_side`,
/// and rotated/flipped upright. `alloc` must be thread-safe if called off the UI thread.
pub fn decode(f: *Factory, path: []const u8, max_side: u32, alloc: std.mem.Allocator) ?Pixels {
    var decoder: ?*Decoder = null;
    defer if (decoder) |dec| d2d.release(dec);
    const frame = openFrame(f, path, &decoder) orelse return null;
    defer d2d.release(frame);
    var src: *Source = frame.source();
    const sz = src.size() orelse return null;
    const o = orientation(frame);

    // Scale first (in stored orientation), then rotate.
    var scaler: ?*Scaler = null;
    defer if (scaler) |x| d2d.release(x);
    const longest = @max(sz[0], sz[1]);
    if (longest > max_side) {
        const k = @as(f64, @floatFromInt(max_side)) / @as(f64, @floatFromInt(longest));
        const nw: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(sz[0])) * k))));
        const nh: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(sz[1])) * k))));
        if (!d2d.succeeded(f.vtbl.CreateBitmapScaler(f, &scaler))) return null;
        if (!d2d.succeeded(scaler.?.vtbl.Initialize(scaler.?, src, nw, nh, BitmapInterpolationModeFant))) return null;
        src = scaler.?.source();
    }

    var rot: ?*FlipRotator = null;
    defer if (rot) |x| d2d.release(x);
    const transform: u32 = switch (o) {
        2 => TransformFlipHorizontal,
        3 => TransformRotate180,
        4 => TransformFlipVertical,
        // IWICBitmapFlipRotator applies flip first, then rotation.
        5 => TransformRotate270 | TransformFlipHorizontal,
        6 => TransformRotate90,
        7 => TransformRotate90 | TransformFlipHorizontal,
        8 => TransformRotate270,
        else => 0,
    };
    if (transform != 0) {
        if (!d2d.succeeded(f.vtbl.CreateBitmapFlipRotator(f, &rot))) return null;
        if (!d2d.succeeded(rot.?.vtbl.Initialize(rot.?, src, transform))) return null;
        src = rot.?.source();
    }

    var conv: ?*Converter = null;
    defer if (conv) |x| d2d.release(x);
    if (!d2d.succeeded(f.vtbl.CreateFormatConverter(f, &conv))) return null;
    if (!d2d.succeeded(conv.?.vtbl.Initialize(conv.?, src, &PixelFormat32bppPBGRA, BitmapDitherTypeNone, null, 0, BitmapPaletteTypeCustom))) return null;
    const out = conv.?.source();
    const osz = out.size() orelse return null;
    const stride = osz[0] * 4;
    const data = alloc.alloc(u8, @as(usize, stride) * osz[1]) catch return null;
    if (!out.copyPixels(stride, data)) {
        alloc.free(data);
        return null;
    }
    return .{ .data = data, .w = osz[0], .h = osz[1] };
}
