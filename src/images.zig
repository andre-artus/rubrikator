//! Images in image blocks and inline runs: sizes are probed when a document loads (so layout
//! is final straight away), raster images are decoded on a background thread (WIC) and turned
//! into Direct2D bitmaps on the UI thread, and SVGs are parsed once into `qsvg.Document` and
//! built into vector `qdraw.Drawing`s on the background thread for direct Direct2D vector
//! playback at any zoom or DPI (cached in an `ID2D1CommandList`, with a device-local offscreen
//! `ID2D1Bitmap1` cache for filter-intensive or very high command-count SVGs).
//!
//! Entries are kept by path + modification time, so live reloads of Markdown or stylesheets
//! don't re-decode or flash unchanged images, and theme/CSS-variable switches rebuild SVGs
//! directly from their cached `qsvg.Document` without re-parsing XML.

const std = @import("std");
const w = @import("win32.zig");
const d2d = @import("d2d.zig");
const wic = @import("wic.zig");
const dm = @import("doc.zig");
const qsvg = @import("qsvg");
const qdraw = @import("qdraw");
const qdiag = @import("qdiag");
const qwin = @import("qwin");
const warnings = @import("warnings.zig");
const stylem = @import("style.zig");

/// Posted to the window when a decode or SVG build finishes; lParam is a *worker.Result.
/// How the decoding thread hands a finished result to the UI thread: `func(ctx, result)`
/// is called on the worker thread and must pass `result` on to `Store.onDecoded` on the UI
/// thread (rubrikator posts a lattice task). It returns false if it could not, and the
/// result is freed.
pub const Notify = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (ctx: ?*anyopaque, result: *DecodeResult) bool,
};

pub const DecodeResult = worker.Result;

/// Frees a result that will never reach `onDecoded` (the app is closing).
pub fn discardResult(r: *DecodeResult) void {
    r.deinit();
    gpa.destroy(r);
}
/// Longest side of a decoded raster image or heavy-SVG fallback bitmap, in physical pixels.
const max_side: u32 = 2048;
/// SVGs with filters or at least this many draw commands cache into an offscreen `ID2D1Bitmap1`
/// on the window's Direct2D device so scrolling/hovering never stalls UI paint.
const heavy_command_threshold: usize = 2000;
const gpa = std.heap.smp_allocator; // thread-safe pure-Zig allocator (also used from worker thread)

const IID_ID2D1DeviceContext = qwin.base.GUID.parse("e8f7fe7a-191c-466d-ad95-975678bda998");

pub const State = enum { pending, ready, missing, failed, remote };

pub const Decoded = enum { none, repaint, relayout };

/// What layout and painting need to know about one image reference.
pub const Look = struct {
    state: State,
    w: f32 = 0, // natural size in CSS px / image pixels (upright)
    h: f32 = 0,
    bitmap: ?*d2d.Bitmap = null,
    svg: bool = false, // ready for direct vector playback via Store.drawSvg
};

pub const Diag = struct {
    kind: qdiag.Kind,
    location: qdiag.Location,
    message: []const u8,
    fallback: []const u8,
};

fn freeDiags(diags: []Diag) void {
    for (diags) |d| {
        gpa.free(d.message);
        if (d.fallback.len > 0) gpa.free(d.fallback);
    }
    if (diags.len > 0) gpa.free(diags);
}

fn cloneDiags(src: []const Diag) []Diag {
    if (src.len == 0) return &.{};
    var list: std.ArrayList(Diag) = .empty;
    for (src) |d| {
        const msg = gpa.dupe(u8, d.message) catch continue;
        const fb = if (d.fallback.len > 0) (gpa.dupe(u8, d.fallback) catch &.{}) else &.{};
        list.append(gpa, .{ .kind = d.kind, .location = d.location, .message = msg, .fallback = fb }) catch {
            gpa.free(msg);
            if (fb.len > 0) gpa.free(fb);
            continue;
        };
    }
    return finishDiagList(&list);
}

fn copyDiags(diags: *const qdiag.Diagnostics) []Diag {
    if (diags.items.items.len == 0) return &.{};
    var list: std.ArrayList(Diag) = .empty;
    for (diags.items.items) |d| {
        const msg = gpa.dupe(u8, d.message) catch continue;
        const fb = if (d.fallback.len > 0) (gpa.dupe(u8, d.fallback) catch &.{}) else &.{};
        list.append(gpa, .{ .kind = d.kind, .location = d.location, .message = msg, .fallback = fb }) catch {
            gpa.free(msg);
            if (fb.len > 0) gpa.free(fb);
            continue;
        };
    }
    return finishDiagList(&list);
}

fn mergeDiags(prefix: []const Diag, extra: *const qdiag.Diagnostics) []Diag {
    if (prefix.len == 0) return copyDiags(extra);
    if (extra.items.items.len == 0) return cloneDiags(prefix);
    var list: std.ArrayList(Diag) = .empty;
    for (prefix) |d| {
        const msg = gpa.dupe(u8, d.message) catch continue;
        const fb = if (d.fallback.len > 0) (gpa.dupe(u8, d.fallback) catch &.{}) else &.{};
        list.append(gpa, .{ .kind = d.kind, .location = d.location, .message = msg, .fallback = fb }) catch {
            gpa.free(msg);
            if (fb.len > 0) gpa.free(fb);
            continue;
        };
    }
    for (extra.items.items) |d| {
        const msg = gpa.dupe(u8, d.message) catch continue;
        const fb = if (d.fallback.len > 0) (gpa.dupe(u8, d.fallback) catch &.{}) else &.{};
        list.append(gpa, .{ .kind = d.kind, .location = d.location, .message = msg, .fallback = fb }) catch {
            gpa.free(msg);
            if (fb.len > 0) gpa.free(fb);
            continue;
        };
    }
    return finishDiagList(&list);
}

fn finishDiagList(list: *std.ArrayList(Diag)) []Diag {
    return list.toOwnedSlice(gpa) catch {
        for (list.items) |d| {
            gpa.free(d.message);
            if (d.fallback.len > 0) gpa.free(d.fallback);
        }
        list.deinit(gpa);
        return &.{};
    };
}

/// Ref-counted immutable parsed SVG document + parse diagnostics, shared safely between the
/// UI-thread `Entry` and background-worker rebuild jobs so theme/variable switches never
/// re-read or re-parse XML.
const ParsedSvg = struct {
    refs: std.atomic.Value(u32) = .init(1),
    doc: qsvg.Document,
    parse_diags: []Diag = &.{},

    fn retain(p: *ParsedSvg) *ParsedSvg {
        _ = p.refs.fetchAdd(1, .monotonic);
        return p;
    }

    fn release(p: *ParsedSvg) void {
        if (p.refs.fetchSub(1, .acq_rel) == 1) {
            p.doc.deinit();
            freeDiags(p.parse_diags);
            gpa.destroy(p);
        }
    }
};

const Entry = struct {
    id: u32,
    path: [:0]u16, // owned
    mtime: u64,
    info: wic.Info = .{ .w = 0, .h = 0, .orient = 1 },
    state: State,
    // Raster images:
    pixels: ?wic.Pixels = null, // decoded, waiting for a render target
    bitmap: ?*d2d.Bitmap = null,
    // Vector SVGs:
    svg: bool = false,
    svg_doc: ?*ParsedSvg = null, // parsed once; reused across theme/CSS-variable changes
    svg_drawing: ?*qdraw.Drawing = null, // device-independent; survives D2DERR_RECREATE_TARGET
    svg_built_sig: ?u64 = null, // theme+fg+vars signature of `svg_drawing`
    svg_cmd_list: ?*qwin.d2d.CommandList = null, // cached vector CommandList (device-dependent)
    svg_bm: ?*qwin.d2d.Bitmap1 = null, // cached offscreen Bitmap1 for heavy/filter SVGs (device-dependent)
    svg_bm_w: u32 = 0,
    svg_bm_h: u32 = 0,
    svg_bm_gen: u32 = 0,
    diags: []Diag = &.{}, // qwire diagnostics from SVG parse + build
    taken: bool = false, // scratch flag while re-syncing

    fn releaseSvgDeviceCache(e: *Entry) void {
        if (e.svg_cmd_list) |cl| qwin.release(cl);
        if (e.svg_bm) |bm| qwin.release(bm);
        e.svg_cmd_list = null;
        e.svg_bm = null;
        e.svg_bm_w = 0;
        e.svg_bm_h = 0;
        e.svg_bm_gen = 0;
    }

    fn deinit(e: *Entry) void {
        if (e.bitmap) |b| d2d.release(b);
        if (e.pixels) |p| gpa.free(p.data);
        e.releaseSvgDeviceCache();
        if (e.svg_drawing) |d| {
            d.deinit();
            gpa.destroy(d);
        }
        if (e.svg_doc) |p| p.release();
        freeDiags(e.diags);
        gpa.free(e.path);
    }
};

const Ref = union(enum) { none, remote, missing, entry: u32 };

pub const Resolver = *const fn (src: []const u8, buf: *[w.MAX_PATH_W]u16) ?[:0]const u16;

pub const Store = struct {
    started: bool = false,
    factory: ?*wic.Factory = null,
    entries: std.ArrayList(Entry) = .empty,
    refs: std.ArrayList(Ref) = .empty, // parallel to doc.images
    next_id: u32 = 1,
    dark: bool = false,
    fg: d2d.ColorF = .{ .r = 0, .g = 0, .b = 0 },
    svg_vars: []qsvg.Theme.Variable = &.{},
    svg_vars_sig: u64 = 0,
    // Paint-pass D2D state (UI thread only):
    paint_rt: ?*d2d.RenderTarget = null,
    paint_dc: ?*qwin.d2d.DeviceContext = null,
    paint_dpi: f32 = 96,
    paint_gen: u32 = 0,
    // Cached auxiliary device context on `rec_rt`'s ID2D1Device for recording CommandLists / heavy Bitmaps:
    rec_rt: ?*d2d.RenderTarget = null,
    rec_dc: ?*qwin.d2d.DeviceContext = null,

    pub fn deinit(s: *Store) void {
        if (s.started) {
            worker.stop();
            s.started = false;
        }
        s.endPaint();
        s.releaseRecDc();
        for (s.entries.items) |*e| e.deinit();
        s.entries.deinit(gpa);
        s.refs.deinit(gpa);
        freeVars(s.svg_vars);
        s.svg_vars = &.{};
        if (s.factory) |f| d2d.release(f);
        s.factory = null;
    }

    /// Starts the decoding worker on `io`; results arrive through `notify`.
    pub fn start(s: *Store, io: std.Io, notify: Notify) void {
        s.started = true;
        worker.start(io, notify);
    }

    fn currentThemeSig(s: *const Store) u64 {
        return themeSig(s.dark, s.fg, s.svg_vars_sig);
    }

    /// Matches the store to a freshly loaded document. Cheap for documents without images.
    pub fn sync(s: *Store, doc: *const dm.Doc, resolve: Resolver) void {
        worker.cancelAll();
        s.refs.clearRetainingCapacity();
        s.refs.appendNTimes(gpa, .none, doc.images.items.len) catch return;

        var old = s.entries;
        s.entries = .empty;
        for (old.items) |*e| e.taken = false;

        // Every image: those in image-only paragraphs and those inside text.
        for (doc.images.items, 0..) |img, idx| s.refs.items[idx] = s.refFor(img.src, resolve, &old);

        for (old.items) |*e| if (!e.taken) e.deinit();
        old.deinit(gpa);

        // Queue any raster images still waiting for pixels, and any SVGs that haven't been
        // built yet or whose built drawing is for an older theme/CSS-variable palette.
        const want_sig = s.currentThemeSig();
        for (s.entries.items) |*e| {
            if (e.svg) {
                if (e.state != .failed and e.state != .missing and (e.svg_drawing == null or e.svg_built_sig != want_sig)) {
                    s.queue(e);
                }
            } else if (e.state == .pending and e.pixels == null and e.bitmap == null) {
                s.queue(e);
            }
        }
    }

    /// Theme changed: SVGs rebuild for `prefers-color-scheme` and `currentColor` (reusing
    /// their parsed `qsvg.Document` without re-reading or re-parsing XML).
    pub fn setTheme(s: *Store, dark: bool, fg: d2d.ColorF) void {
        s.setThemeVars(dark, fg, &.{});
    }

    /// Theme or `:root` CSS variables changed: SVGs rebuild with the new palette and host
    /// variables (`var(--accent)` etc.), keeping the previous drawing on screen until ready.
    pub fn setThemeVars(s: *Store, dark: bool, fg: d2d.ColorF, vars: []const stylem.SvgVar) void {
        const sig = hashVars(vars);
        if (s.dark == dark and sameColor(s.fg, fg) and s.svg_vars_sig == sig) return;
        s.dark = dark;
        s.fg = fg;
        if (s.svg_vars_sig != sig) {
            freeVars(s.svg_vars);
            s.svg_vars = dupeVars(vars);
            s.svg_vars_sig = sig;
        }
        const want_sig = s.currentThemeSig();
        for (s.entries.items) |*e| {
            if (e.svg and e.state != .failed and e.state != .missing and e.svg_built_sig != want_sig) {
                s.queue(e);
            }
        }
    }

    /// True if any loaded local image file's modification time changed on disk (for live reload).
    pub fn filesChanged(s: *const Store) bool {
        for (s.entries.items) |e| {
            var attrs: w.WIN32_FILE_ATTRIBUTE_DATA = undefined;
            const mt: u64 = if (w.GetFileAttributesExW(e.path, 0, &attrs) != 0)
                w.filetimeTicks(attrs.ftLastWriteTime)
            else
                0;
            if (mt != e.mtime) return true;
        }
        return false;
    }

    fn queue(s: *Store, e: *Entry) void {
        if (!e.svg) {
            worker.push(e.id, e.path, false, null, false, .{ .r = 0, .g = 0, .b = 0 }, &.{}, 0);
            return;
        }
        const doc_ref: ?*ParsedSvg = if (e.svg_doc) |p| p.retain() else null;
        worker.push(e.id, e.path, true, doc_ref, s.dark, s.fg, s.svg_vars, s.currentThemeSig());
    }

    fn refFor(s: *Store, src: []const u8, resolve: Resolver, old: *std.ArrayList(Entry)) Ref {
        if (dm.schemeOf(src) != null) return .remote;
        var buf: [w.MAX_PATH_W]u16 = undefined;
        const path = resolve(src, &buf) orelse return .missing;

        var attrs: w.WIN32_FILE_ATTRIBUTE_DATA = undefined;
        const exists = w.GetFileAttributesExW(path, 0, &attrs) != 0;
        const mtime = if (exists) w.filetimeTicks(attrs.ftLastWriteTime) else 0;

        // Same image used twice in this document?
        for (s.entries.items, 0..) |e, i| if (std.mem.eql(u16, e.path, path)) return .{ .entry = @intCast(i) };
        // Unchanged since the previous load? Keep it (and its bitmap / SVG document & drawing).
        for (old.items) |*e| {
            if (!e.taken and e.mtime == mtime and std.mem.eql(u16, e.path, path)) {
                e.taken = true;
                s.entries.append(gpa, e.*) catch {
                    e.taken = false;
                    return .missing;
                };
                return .{ .entry = @intCast(s.entries.items.len - 1) };
            }
        }

        var e: Entry = .{
            .id = s.next_id,
            .path = gpa.dupeSentinel(u16, path, 0) catch return .missing,
            .mtime = mtime,
            .state = .missing,
        };
        s.next_id +%= 1;
        if (exists and isSvg(path)) {
            // SVG: probe root element size from the file header now; qwire parses/builds on the worker thread.
            if (probeSvgSize(path)) |sz| {
                e.info = .{ .w = sz[0], .h = sz[1], .orient = 1 };
                e.svg = true;
                e.state = .pending;
            } else e.state = .failed;
        } else if (exists) {
            if (s.ensureFactory()) |f| {
                if (wic.probe(f, path)) |info| {
                    e.info = info;
                    e.state = .pending;
                } else e.state = .failed;
            } else e.state = .failed;
        }
        s.entries.append(gpa, e) catch {
            gpa.free(e.path);
            return .missing;
        };
        return .{ .entry = @intCast(s.entries.items.len - 1) };
    }

    fn ensureFactory(s: *Store) ?*wic.Factory {
        if (s.factory == null) {
            _ = w.CoInitializeEx(null, w.COINIT_APARTMENTTHREADED | w.COINIT_DISABLE_OLE1DDE);
            s.factory = wic.createFactory();
        }
        return s.factory;
    }

    /// Takes a worker result (on the UI thread). Returns `.repaint` when something new can be painted (or warnings
    /// changed), `.relayout` if an SVG's actual intrinsic size differed from header probing
    /// or a pending SVG failed, or `.none` for stale results.
    pub fn onDecoded(s: *Store, r: *worker.Result) Decoded {
        defer {
            r.deinit();
            gpa.destroy(r);
        }
        for (s.entries.items) |*e| {
            if (e.id != r.id) continue;
            if (e.svg) {
                if (r.parsed) |p| {
                    if (e.svg_doc) |old_p| old_p.release();
                    e.svg_doc = p;
                    r.parsed = null; // ownership transferred
                }
                freeDiags(e.diags);
                e.diags = r.diags;
                r.diags = &.{};
                if (r.drawing) |d| {
                    e.releaseSvgDeviceCache();
                    if (e.svg_drawing) |old_d| {
                        old_d.deinit();
                        gpa.destroy(old_d);
                    }
                    e.svg_drawing = d;
                    r.drawing = null; // ownership transferred
                    e.svg_built_sig = r.theme_sig;
                    e.state = .ready;

                    var resized = false;
                    if (d.width > 0 and d.height > 0) {
                        const nw = clampDim(d.width);
                        const nh = clampDim(d.height);
                        if (nw != e.info.w or nh != e.info.h) {
                            e.info.w = nw;
                            e.info.h = nh;
                            resized = true;
                        }
                    }
                    // If theme/variables changed while this build was in flight, rebuild now
                    // from the cached ParsedSvg without re-parsing XML.
                    if (r.theme_sig != s.currentThemeSig()) s.queue(e);
                    return if (resized) .relayout else .repaint;
                } else if (e.svg_drawing == null) {
                    const was_pending = e.state == .pending;
                    e.state = .failed;
                    return if (was_pending) .relayout else .repaint;
                }
                return .repaint;
            }
            if (e.state != .pending or e.pixels != null or e.bitmap != null) return .none; // duplicate result
            if (r.pixels) |p| {
                e.pixels = p;
                r.pixels = null; // ownership transferred
                e.state = .ready;
            } else e.state = .failed;
            return .repaint;
        }
        return .none; // stale: the document changed meanwhile
    }

    /// Appends qwire SVG diagnostics from all SVG entries to `out`.
    pub fn collectWarnings(s: *const Store, doc: *const dm.Doc, out: *warnings.List) void {
        for (s.entries.items, 0..) |e, entry_idx| {
            if (!e.svg or e.diags.len == 0) continue;
            var name_buf: [260]u8 = undefined;
            const origin = basenameUtf8(e.path, &name_buf);
            var full_buf: [1024]u8 = undefined;
            const full_path = utf16PathToUtf8(e.path, &full_buf);
            const block = firstBlockForEntry(s, doc, @intCast(entry_idx));
            for (e.diags) |d| {
                out.add(.{
                    .source = .svg,
                    .kind = d.kind,
                    .origin = origin,
                    .file = full_path,
                    .location = d.location,
                    .message = d.message,
                    .fallback = d.fallback,
                    .block = block,
                });
            }
        }
    }

    /// Turns decoded raster pixels into bitmaps for this render target (call before painting).
    pub fn realize(s: *Store, rt: *d2d.RenderTarget) void {
        for (s.entries.items) |*e| {
            const p = e.pixels orelse continue;
            const bm = rt.createBitmap(p.w, p.h, p.data);
            if (bm) |b| {
                if (e.bitmap) |old| d2d.release(old);
                e.bitmap = b;
            } else if (e.bitmap == null) e.state = .failed;
            gpa.free(p.data);
            e.pixels = null;
        }
    }

    /// Caches `ID2D1DeviceContext` for the duration of a paint pass so every SVG avoids per-call QI.
    pub fn beginPaint(s: *Store, rt: *d2d.RenderTarget, dpi: f32) void {
        s.endPaint();
        s.paint_rt = rt;
        s.paint_dc = queryDeviceContext(rt);
        s.paint_dpi = if (dpi > 0) dpi else 96;
        s.paint_gen +%= 1;
    }

    pub fn endPaint(s: *Store) void {
        if (s.paint_dc) |dc| qwin.release(dc);
        s.paint_dc = null;
        s.paint_rt = null;
    }

    fn releaseRecDc(s: *Store) void {
        if (s.rec_dc) |dc| qwin.release(dc);
        s.rec_dc = null;
        s.rec_rt = null;
    }

    fn ensureRecDc(s: *Store, rt: *d2d.RenderTarget, main_dc: *qwin.d2d.DeviceContext) ?*qwin.d2d.DeviceContext {
        if (s.rec_dc != null and s.rec_rt == rt) return s.rec_dc;
        s.releaseRecDc();
        var dev: ?*qwin.d2d.Device = null;
        main_dc.vtbl.GetDevice(main_dc, &dev);
        const device = dev orelse return null;
        defer qwin.release(device);
        const rec = device.createDeviceContext() catch return null;
        s.rec_dc = rec;
        s.rec_rt = rt;
        return rec;
    }

    /// Plays a vector SVG directly onto `rt` inside `r` (in `rt`'s current coordinate space),
    /// clipped to `r`. Uses a lazily recorded `ID2D1CommandList` for vector sharpness at every
    /// zoom/DPI, or a device-local offscreen `ID2D1Bitmap1` cache for heavy/filter SVGs.
    pub fn drawSvg(s: *Store, image_index: u32, rt: *d2d.RenderTarget, r: d2d.RectF) void {
        s.drawSvgImpl(image_index, rt, r, null, false);
    }

    /// Plays a vector SVG into `r`, clipped to the intersection of `r` and `viewport`, keeping
    /// full vector crispness even at very high lightbox zoom levels (bypassing the 2048 px
    /// bitmap cap on heavy/filter SVGs when zoomed past it).
    pub fn drawSvgVector(s: *Store, image_index: u32, rt: *d2d.RenderTarget, r: d2d.RectF, viewport: d2d.RectF) void {
        s.drawSvgImpl(image_index, rt, r, viewport, true);
    }

    fn drawSvgImpl(s: *Store, image_index: u32, rt: *d2d.RenderTarget, r: d2d.RectF, viewport: ?d2d.RectF, prefer_vector: bool) void {
        const e = s.entryMut(image_index) orelse return;
        const d = e.svg_drawing orelse return;
        const rw = r.right - r.left;
        const rh = r.bottom - r.top;
        if (!(rw > 0) or !(rh > 0) or !(d.width > 0) or !(d.height > 0)) return;

        const clip: d2d.RectF = if (viewport) |vp| .{
            .left = @max(r.left, vp.left),
            .top = @max(r.top, vp.top),
            .right = @min(r.right, vp.right),
            .bottom = @min(r.bottom, vp.bottom),
        } else r;
        if (!(clip.right > clip.left) or !(clip.bottom > clip.top)) return;

        const cached_dc: ?*qwin.d2d.DeviceContext = if (s.paint_rt == rt) s.paint_dc else null;
        const dc = cached_dc orelse (queryDeviceContext(rt) orelse return);
        defer if (cached_dc == null) qwin.release(dc);

        rt.pushClip(clip);
        defer rt.popClip();

        const prev = rt.getTransform();
        defer rt.setTransform(prev);

        const heavy = isHeavySvg(d);
        const fits_bitmap_cap = @max(rw, rh) * (s.paint_dpi / 96.0) <= @as(f32, @floatFromInt(max_side));
        if (heavy and (!prefer_vector or fits_bitmap_cap)) {
            if (s.ensureSvgBitmap(rt, dc, e, d, rw, rh)) |bm| {
                dc.drawBitmap(bm, .{ .left = r.left, .top = r.top, .right = r.right, .bottom = r.bottom }, 1, false);
                return;
            }
        } else if (!heavy) {
            if (s.ensureSvgCommandList(rt, dc, e, d)) |cl| {
                const local = d2d.Matrix3x2F.mul(
                    d2d.Matrix3x2F.scaling(rw / d.width, rh / d.height),
                    d2d.Matrix3x2F.translation(r.left, r.top),
                );
                rt.setTransform(d2d.Matrix3x2F.mul(local, prev));
                dc.drawImage(cl.image());
                return;
            }
        }

        // Direct vector playback (also used when heavy/filter SVGs are zoomed past max_side).
        const local = d2d.Matrix3x2F.mul(
            d2d.Matrix3x2F.scaling(rw / d.width, rh / d.height),
            d2d.Matrix3x2F.translation(r.left, r.top),
        );
        const full = d2d.Matrix3x2F.mul(local, prev);
        d.draw(dc, .{ .a = full.m11, .b = full.m12, .c = full.m21, .d = full.m22, .e = full.dx, .f = full.dy }) catch {};
    }

    fn ensureSvgCommandList(s: *Store, rt: *d2d.RenderTarget, main_dc: *qwin.d2d.DeviceContext, e: *Entry, d: *qdraw.Drawing) ?*qwin.d2d.CommandList {
        if (e.svg_cmd_list) |cl| return cl;
        const rec = s.ensureRecDc(rt, main_dc) orelse return null;
        const cl = d.record(rec, .identity) catch return null;
        e.svg_cmd_list = cl;
        return cl;
    }

    fn ensureSvgBitmap(s: *Store, rt: *d2d.RenderTarget, main_dc: *qwin.d2d.DeviceContext, e: *Entry, d: *qdraw.Drawing, dip_w: f32, dip_h: f32) ?*qwin.d2d.Bitmap1 {
        const dpi_scale = s.paint_dpi / 96.0;
        var fw = dip_w * dpi_scale;
        var fh = dip_h * dpi_scale;
        const longest = @max(fw, fh);
        const cap: f32 = @floatFromInt(max_side);
        if (longest > cap) {
            fw *= cap / longest;
            fh *= cap / longest;
        }
        const pw: u32 = @max(1, @as(u32, @intFromFloat(@round(fw))));
        const ph: u32 = @max(1, @as(u32, @intFromFloat(@round(fh))));

        if (e.svg_bm) |bm| {
            // Reuse if exact match, or already re-rendered this frame (prevents ping-pong if
            // the same heavy SVG appears at two sizes on one screen).
            if ((e.svg_bm_w == pw and e.svg_bm_h == ph) or e.svg_bm_gen == s.paint_gen) return bm;
        }

        const rec = s.ensureRecDc(rt, main_dc) orelse return e.svg_bm;
        const bm = rec.createBitmap(.{ .width = pw, .height = ph }, .{ .options = qwin.d2d.BITMAP_OPTIONS_TARGET }) catch return e.svg_bm;

        rec.setTarget(bm.image());
        defer rec.setTarget(null);
        rec.setDpi(96);
        rec.beginDraw();
        rec.clear(.{ .r = 0, .g = 0, .b = 0, .a = 0 });
        const draw_res = d.draw(rec, qdraw.Matrix.scale(@as(f32, @floatFromInt(pw)) / d.width, @as(f32, @floatFromInt(ph)) / d.height));
        const end_res = rec.endDraw();
        if (draw_res) |_| {} else |_| {
            qwin.release(bm);
            return e.svg_bm;
        }
        if (end_res) |_| {} else |_| {
            qwin.release(bm);
            return e.svg_bm;
        }

        if (e.svg_bm) |old| qwin.release(old);
        e.svg_bm = bm;
        e.svg_bm_w = pw;
        e.svg_bm_h = ph;
        e.svg_bm_gen = s.paint_gen;
        return bm;
    }

    /// The render target is going away (D2DERR_RECREATE_TARGET): drop all device-dependent
    /// resources. Raster images re-decode on the worker thread; SVGs keep their parsed
    /// `qsvg.Document` and `qdraw.Drawing` and lazily re-record on the new device.
    pub fn releaseBitmaps(s: *Store) void {
        s.endPaint();
        s.releaseRecDc();
        for (s.entries.items) |*e| {
            if (e.svg) {
                e.releaseSvgDeviceCache();
                continue;
            }
            const b = e.bitmap orelse continue;
            d2d.release(b);
            e.bitmap = null;
            e.state = .pending;
            s.queue(e);
        }
    }

    fn entryMut(s: *Store, image_index: u32) ?*Entry {
        if (image_index >= s.refs.items.len) return null;
        return switch (s.refs.items[image_index]) {
            .entry => |i| &s.entries.items[i],
            else => null,
        };
    }

    /// True if `image_index` is a valid local SVG (ready or still building on the worker).
    pub fn isSvgImage(s: *const Store, image_index: u32) bool {
        if (image_index >= s.refs.items.len) return false;
        return switch (s.refs.items[image_index]) {
            .entry => |i| blk: {
                const e = s.entries.items[i];
                break :blk e.svg and (e.state == .ready or e.state == .pending);
            },
            else => false,
        };
    }

    /// UTF-8 basename of `image_index` for display in UI chrome (e.g. the SVG lightbox).
    pub fn nameUtf8(s: *const Store, image_index: u32, buf: []u8) []const u8 {
        if (image_index >= s.refs.items.len) return "image.svg";
        return switch (s.refs.items[image_index]) {
            .entry => |i| basenameUtf8(s.entries.items[i].path, buf),
            else => "image.svg",
        };
    }

    pub fn look(s: *const Store, image_index: u32) Look {
        if (image_index >= s.refs.items.len) return .{ .state = .missing };
        return switch (s.refs.items[image_index]) {
            .none, .missing => .{ .state = .missing },
            .remote => .{ .state = .remote },
            .entry => |i| blk: {
                const e = s.entries.items[i];
                break :blk .{
                    .state = e.state,
                    .w = @floatFromInt(e.info.w),
                    .h = @floatFromInt(e.info.h),
                    .bitmap = e.bitmap,
                    .svg = e.svg and e.svg_drawing != null,
                };
            },
        };
    }

    /// Synchronously parses & builds all pending SVG entries (for unit/integration tests).
    pub fn buildPendingSvgsForTest(s: *Store) void {
        if (!@import("builtin").is_test) @compileError("test only");
        _ = w.CoInitializeEx(null, w.COINIT_MULTITHREADED);
        var sv: SvgWorker = .{};
        defer sv.deinit();
        const sig = s.currentThemeSig();
        for (s.entries.items) |*e| {
            if (!e.svg) continue;
            const built = buildSvg(&sv, e.path, e.svg_doc, s.dark, s.fg, s.svg_vars);
            if (built.parsed) |p| {
                if (e.svg_doc) |old| old.release();
                e.svg_doc = p;
            }
            freeDiags(e.diags);
            e.diags = built.diags;
            if (built.drawing) |d| {
                e.releaseSvgDeviceCache();
                if (e.svg_drawing) |old| {
                    old.deinit();
                    gpa.destroy(old);
                }
                e.svg_drawing = d;
                e.svg_built_sig = sig;
                e.state = .ready;
            } else e.state = .failed;
        }
    }
};

fn isHeavySvg(d: *const qdraw.Drawing) bool {
    return d.filters.items.len > 0 or d.commands.items.len >= heavy_command_threshold;
}

fn queryDeviceContext(rt: *d2d.RenderTarget) ?*qwin.d2d.DeviceContext {
    var out: ?*anyopaque = null;
    const vt = @as(*const *const qwin.base.IUnknownVtbl, @ptrCast(@alignCast(rt))).*;
    if (!qwin.base.succeeded(vt.QueryInterface(@ptrCast(rt), &IID_ID2D1DeviceContext, &out))) return null;
    return @ptrCast(@alignCast(out));
}

fn clampDim(v: f32) u32 {
    return @intFromFloat(@round(std.math.clamp(v, 1, 8192)));
}

fn sameColor(a: d2d.ColorF, b: d2d.ColorF) bool {
    return a.r == b.r and a.g == b.g and a.b == b.b and a.a == b.a;
}

fn themeSig(dark: bool, fg: d2d.ColorF, vars_sig: u64) u64 {
    var h = std.hash.Wyhash.init(if (dark) 0x9e3779b97f4a7c15 else 0x517cc1b727220a95);
    h.update(std.mem.asBytes(&fg));
    h.update(std.mem.asBytes(&vars_sig));
    return h.final();
}

fn hashVars(vars: []const stylem.SvgVar) u64 {
    if (vars.len == 0) return 0;
    var h = std.hash.Wyhash.init(vars.len);
    for (vars) |v| {
        h.update(v.name);
        h.update(&.{0});
        h.update(v.value);
        h.update(&.{0});
    }
    return h.final();
}

fn dupeVars(vars: []const stylem.SvgVar) []qsvg.Theme.Variable {
    if (vars.len == 0) return &.{};
    var list: std.ArrayList(qsvg.Theme.Variable) = .empty;
    for (vars) |v| {
        const n = gpa.dupe(u8, v.name) catch continue;
        const val = gpa.dupe(u8, v.value) catch {
            gpa.free(n);
            continue;
        };
        list.append(gpa, .{ .name = n, .value = val }) catch {
            gpa.free(n);
            gpa.free(val);
            continue;
        };
    }
    return list.toOwnedSlice(gpa) catch {
        for (list.items) |v| {
            gpa.free(v.name);
            gpa.free(v.value);
        }
        list.deinit(gpa);
        return &.{};
    };
}

fn cloneQVars(vars: []const qsvg.Theme.Variable) []qsvg.Theme.Variable {
    if (vars.len == 0) return &.{};
    var list: std.ArrayList(qsvg.Theme.Variable) = .empty;
    for (vars) |v| {
        const n = gpa.dupe(u8, v.name) catch continue;
        const val = gpa.dupe(u8, v.value) catch {
            gpa.free(n);
            continue;
        };
        list.append(gpa, .{ .name = n, .value = val }) catch {
            gpa.free(n);
            gpa.free(val);
            continue;
        };
    }
    return list.toOwnedSlice(gpa) catch {
        for (list.items) |v| {
            gpa.free(v.name);
            gpa.free(v.value);
        }
        list.deinit(gpa);
        return &.{};
    };
}

fn freeVars(vars: []qsvg.Theme.Variable) void {
    for (vars) |v| {
        gpa.free(v.name);
        gpa.free(v.value);
    }
    if (vars.len > 0) gpa.free(vars);
}

/// Worker-thread SVG state: DirectWrite font cache + WIC factory for embedded `<image>`.
/// No WARP D3D11 device is created — SVGs play directly on the window's Direct2D device.
const SvgWorker = struct {
    ctx: ?qsvg.Context = null,
    failed: bool = false,

    fn ensure(self: *SvgWorker) bool {
        if (self.ctx != null) return true;
        if (self.failed) return false;
        self.ctx = qsvg.Context.init(gpa, .{}) catch {
            self.failed = true;
            return false;
        };
        return true;
    }

    fn deinit(self: *SvgWorker) void {
        if (self.ctx) |*c| c.deinit();
        self.ctx = null;
    }
};

fn hasScheme(href: []const u8) bool {
    for (href, 0..) |c, i| {
        if (c == ':') return i > 0;
        if (c == '/' or c == '\\' or c == '?' or c == '#') return false;
    }
    return false;
}

/// Resolves relative `<image href="...">` references next to the SVG file (local files only).
const DirResolver = struct {
    dir: []const u16,

    fn read(ctx_ptr: ?*anyopaque, href: []const u8, alloc: std.mem.Allocator) ?[]u8 {
        const self: *const DirResolver = @ptrCast(@alignCast(ctx_ptr orelse return null));
        if (href.len == 0 or hasScheme(href)) return null;
        var buf: [w.MAX_PATH_W]u16 = undefined;
        if (self.dir.len + 1 >= buf.len) return null;
        @memcpy(buf[0..self.dir.len], self.dir);
        var n = self.dir.len;
        if (n > 0 and buf[n - 1] != '\\' and buf[n - 1] != '/') {
            buf[n] = '\\';
            n += 1;
        }
        const rem: c_int = @intCast(buf.len - n - 1);
        if (rem <= 0) return null;
        const added = w.MultiByteToWideChar(w.CP_UTF8, 0, href.ptr, @intCast(href.len), buf[n..].ptr, rem);
        if (added <= 0) return null;
        for (buf[n .. n + @as(usize, @intCast(added))]) |*ch| if (ch.* == '/') {
            ch.* = '\\';
        };
        const total = n + @as(usize, @intCast(added));
        buf[total] = 0;
        return readFileAlloc(buf[0..total :0], alloc);
    }
};

const SvgBuild = struct {
    parsed: ?*ParsedSvg = null, // non-null only when freshly parsed (ownership transferred to Result)
    drawing: ?*qdraw.Drawing = null,
    diags: []Diag = &.{},
};

/// Parses (unless `existing_doc` is supplied) and builds an SVG into a device-independent
/// vector `qdraw.Drawing` on the background worker thread.
fn buildSvg(
    sv: *SvgWorker,
    path: [:0]const u16,
    existing_doc: ?*const ParsedSvg,
    dark: bool,
    fg: d2d.ColorF,
    vars: []const qsvg.Theme.Variable,
) SvgBuild {
    if (!sv.ensure()) return .{};

    var fresh_parsed: ?*ParsedSvg = null;
    errdefer if (fresh_parsed) |p| p.release();

    const parsed: *const ParsedSvg = if (existing_doc) |p| p else blk: {
        const bytes = readFile(path) orelse return .{};
        defer gpa.free(bytes);

        var parse_diags: qdiag.Diagnostics = .init(gpa);
        defer parse_diags.deinit();

        var doc = qsvg.Document.parse(gpa, bytes, .{ .diagnostics = &parse_diags }) catch |err| {
            if (parse_diags.count() == 0) parse_diags.add(.syntax, .unknown, "failed to parse SVG ({s})", .{@errorName(err)});
            return .{ .diags = copyDiags(&parse_diags) };
        };

        const p = gpa.create(ParsedSvg) catch {
            doc.deinit();
            return .{};
        };
        p.* = .{
            .doc = doc,
            .parse_diags = copyDiags(&parse_diags),
        };
        fresh_parsed = p;
        break :blk p;
    };

    var build_diags: qdiag.Diagnostics = .init(gpa);
    defer build_diags.deinit();

    const dir_end = std.mem.lastIndexOfAny(u16, path, &.{ '\\', '/' }) orelse 0;
    var resolver_ctx: DirResolver = .{ .dir = path[0..dir_end] };
    const built = parsed.doc.build(gpa, &sv.ctx.?, .{
        .theme = .{
            .color_scheme = if (dark) .dark else .light,
            .current_color = .{ .r = fg.r, .g = fg.g, .b = fg.b, .a = fg.a },
            .variables = vars,
        },
        .diagnostics = &build_diags,
        .resolver = .{ .context = @ptrCast(&resolver_ctx), .read = DirResolver.read },
    }) catch |err| {
        if (build_diags.count() == 0) build_diags.add(.host, .unknown, "failed to build SVG ({s})", .{@errorName(err)});
        return .{
            .parsed = fresh_parsed,
            .drawing = null,
            .diags = mergeDiags(parsed.parse_diags, &build_diags),
        };
    };

    const d = gpa.create(qdraw.Drawing) catch {
        var tmp = built;
        tmp.deinit();
        return .{
            .parsed = fresh_parsed,
            .drawing = null,
            .diags = mergeDiags(parsed.parse_diags, &build_diags),
        };
    };
    d.* = built;

    return .{
        .parsed = fresh_parsed,
        .drawing = d,
        .diags = mergeDiags(parsed.parse_diags, &build_diags),
    };
}

/// One background thread decoding raster images (WIC) and parsing/building vector SVGs (qwire).
const worker = struct {
    const Job = struct {
        id: u32,
        path: [:0]u16,
        svg: bool = false,
        svg_doc: ?*ParsedSvg = null,
        dark: bool = false,
        fg: d2d.ColorF = .{ .r = 0, .g = 0, .b = 0 },
        vars: []qsvg.Theme.Variable = &.{},
        theme_sig: u64 = 0,

        fn deinit(j: Job) void {
            gpa.free(j.path);
            freeVars(j.vars);
            if (j.svg_doc) |p| p.release();
        }
    };

    pub const Result = struct {
        id: u32,
        pixels: ?wic.Pixels = null,
        parsed: ?*ParsedSvg = null,
        drawing: ?*qdraw.Drawing = null,
        theme_sig: u64 = 0,
        diags: []Diag = &.{},

        fn deinit(r: *Result) void {
            if (r.pixels) |p| gpa.free(p.data);
            if (r.parsed) |p| p.release();
            if (r.drawing) |d| {
                d.deinit();
                gpa.destroy(d);
            }
            freeDiags(r.diags);
            r.pixels = null;
            r.parsed = null;
            r.drawing = null;
            r.diags = &.{};
        }
    };

    // Persistent std.Io worker task + futex Mutex/Condition (replaces raw Win32 CreateThread/CreateEventW/SRWLOCK).
    var io_ctx: ?std.Io = null;
    var lock: std.Io.Mutex = .init;
    var wake: std.Io.Condition = .init;
    var jobs: std.ArrayList(Job) = .empty; // guarded by `lock`
    var future: ?std.Io.Future(void) = null;
    var target: ?Notify = null; // guarded by `lock`
    var quit: std.atomic.Value(bool) = .init(false);

    fn start(io: std.Io, notify: Notify) void {
        io_ctx = io;
        lock.lockUncancelable(io);
        target = notify;
        lock.unlock(io);
        if (future != null) return;
        quit.store(false, .release);
        future = io.concurrent(run, .{io}) catch null;
        // Wake in case jobs were queued before `start`.
        lock.lockUncancelable(io);
        wake.signal(io);
        lock.unlock(io);
    }

    fn stop() void {
        quit.store(true, .seq_cst);
        cancelAll();
        if (io_ctx) |io| {
            lock.lockUncancelable(io);
            wake.signal(io);
            lock.unlock(io);
            if (future) |*f| {
                f.cancel(io);
                future = null;
            }
            cancelAll();
            lock.lockUncancelable(io);
            jobs.deinit(gpa);
            jobs = .empty;
            target = null;
            lock.unlock(io);
            io_ctx = null;
        } else {
            for (jobs.items) |j| j.deinit();
            jobs.deinit(gpa);
            jobs = .empty;
            target = null;
        }
        quit.store(false, .release);
    }

    fn push(
        id: u32,
        path: [:0]const u16,
        svg: bool,
        svg_doc: ?*ParsedSvg,
        dark: bool,
        fg: d2d.ColorF,
        vars: []const qsvg.Theme.Variable,
        theme_sig: u64,
    ) void {
        const copy = gpa.dupeSentinel(u16, path, 0) catch {
            if (svg_doc) |p| p.release();
            return;
        };
        const vcopy = cloneQVars(vars);
        if (io_ctx) |io| lock.lockUncancelable(io);
        // A newer request for the same image replaces a queued one (e.g. rapid theme switch).
        for (jobs.items, 0..) |j, k| if (j.id == id) {
            j.deinit();
            _ = jobs.orderedRemove(k);
            break;
        };
        jobs.append(gpa, .{
            .id = id,
            .path = copy,
            .svg = svg,
            .svg_doc = svg_doc,
            .dark = dark,
            .fg = fg,
            .vars = vcopy,
            .theme_sig = theme_sig,
        }) catch {
            gpa.free(copy);
            freeVars(vcopy);
            if (svg_doc) |p| p.release();
        };
        if (io_ctx) |io| {
            wake.signal(io);
            lock.unlock(io);
        }
    }

    fn cancelAll() void {
        if (io_ctx) |io| lock.lockUncancelable(io);
        defer if (io_ctx) |io| lock.unlock(io);
        for (jobs.items) |j| j.deinit();
        jobs.clearRetainingCapacity();
    }

    fn run(io: std.Io) void {
        const com = w.CoInitializeEx(null, w.COINIT_MULTITHREADED) >= 0;
        defer if (com) w.CoUninitialize();
        const f = wic.createFactory();
        defer if (f) |fac| d2d.release(fac);
        var sv: SvgWorker = .{};
        defer sv.deinit();
        while (!quit.load(.acquire)) {
            lock.lockUncancelable(io);
            while (jobs.items.len == 0 and !quit.load(.acquire)) {
                wake.wait(io, &lock) catch {
                    lock.unlock(io);
                    return;
                };
            }
            if (quit.load(.acquire)) {
                lock.unlock(io);
                return;
            }
            const job = jobs.orderedRemove(0);
            lock.unlock(io);

            defer job.deinit();
            const r = gpa.create(Result) catch continue;
            if (job.svg) {
                const res = buildSvg(&sv, job.path, job.svg_doc, job.dark, job.fg, job.vars);
                r.* = .{
                    .id = job.id,
                    .parsed = res.parsed,
                    .drawing = res.drawing,
                    .theme_sig = job.theme_sig,
                    .diags = res.diags,
                };
            } else {
                r.* = .{
                    .id = job.id,
                    .pixels = if (f) |fac| wic.decode(fac, job.path, max_side, gpa) else null,
                };
            }
            lock.lockUncancelable(io);
            const notify = target;
            lock.unlock(io);
            if (quit.load(.acquire) or notify == null or !notify.?.func(notify.?.ctx, r)) {
                r.deinit();
                gpa.destroy(r);
            }
        }
    }
};

fn utf16PathToUtf8(path: []const u16, buf: []u8) []const u8 {
    var out_len: usize = 0;
    var it = std.unicode.Utf16LeIterator.init(path);
    while (it.nextCodepoint() catch null) |cp| {
        var tmp: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &tmp) catch continue;
        if (out_len + n > buf.len) break;
        @memcpy(buf[out_len..][0..n], tmp[0..n]);
        out_len += n;
    }
    return buf[0..out_len];
}

fn basenameUtf8(path: []const u16, buf: []u8) []const u8 {
    const start = if (std.mem.lastIndexOfAny(u16, path, &.{ '\\', '/' })) |i| i + 1 else 0;
    var out_len: usize = 0;
    var it = std.unicode.Utf16LeIterator.init(path[start..]);
    while (it.nextCodepoint() catch null) |cp| {
        var tmp: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &tmp) catch continue;
        if (out_len + n > buf.len) break;
        @memcpy(buf[out_len..][0..n], tmp[0..n]);
        out_len += n;
    }
    return if (out_len > 0) buf[0..out_len] else "image.svg";
}

fn firstBlockForEntry(s: *const Store, doc: *const dm.Doc, entry_idx: u32) ?u32 {
    for (s.refs.items, 0..) |ref, img_idx| {
        const ei = switch (ref) {
            .entry => |i| i,
            else => continue,
        };
        if (ei != entry_idx or img_idx >= doc.images.items.len) continue;
        const img = doc.images.items[img_idx];
        for (doc.blocks.items, 0..) |b, bi| {
            if (b.kind == .images and img_idx >= b.images.start and img_idx < b.images.start + b.images.len)
                return @intCast(bi);
            if (img.text.len > 0 and img.text.start >= b.text.start and img.text.start < b.text.start + b.text.len)
                return @intCast(bi);
        }
    }
    return null;
}

// ---------------------------------------------------------------- SVG helpers

fn isSvg(path: []const u16) bool {
    if (path.len < 4) return false;
    const ext = path[path.len - 4 ..];
    const want = [_]u16{ '.', 's', 'v', 'g' };
    for (ext, want) |c, x| if ((if (c >= 'A' and c <= 'Z') c + 32 else c) != x) return false;
    return true;
}

/// Reads just the first 4 KB of an SVG to probe its root `<svg>` dimensions without
/// reading multi-megabyte embedded images or paths on the UI thread; falls back to the
/// full file if `<svg ...>` extends past 4 KB (e.g. long XML comments or DOCTYPE).
fn probeSvgSize(path: [:0]const u16) ?[2]u32 {
    const h = w.CreateFileW(path, w.GENERIC_READ, w.FILE_SHARE_READ | w.FILE_SHARE_WRITE | w.FILE_SHARE_DELETE, null, w.OPEN_EXISTING, 0, null);
    if (h == w.INVALID_HANDLE_VALUE) return null;
    var head: [4096]u8 = undefined;
    var got: u32 = 0;
    const ok = w.ReadFile(h, &head, head.len, &got, null) != 0 and got > 0;
    _ = w.CloseHandle(h);
    if (!ok) return null;
    const slice = head[0..got];
    if (got < head.len or hasClosedSvgStartTag(slice)) return svgSize(slice);
    const full = readFile(path) orelse return null;
    defer gpa.free(full);
    return svgSize(full);
}

fn hasClosedSvgStartTag(bytes: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, bytes, i, "<svg")) |at| {
        const after = if (at + 4 < bytes.len) bytes[at + 4] else 0;
        if (after == ' ' or after == '\t' or after == '\r' or after == '\n' or after == '>') {
            return std.mem.indexOfScalarPos(u8, bytes, at, '>') != null;
        }
        i = at + 4;
    }
    return false;
}

fn readFile(path: [:0]const u16) ?[]u8 {
    return readFileAlloc(path, gpa);
}

fn readFileAlloc(path: [:0]const u16, alloc: std.mem.Allocator) ?[]u8 {
    const h = w.CreateFileW(path, w.GENERIC_READ, w.FILE_SHARE_READ | w.FILE_SHARE_WRITE | w.FILE_SHARE_DELETE, null, w.OPEN_EXISTING, 0, null);
    if (h == w.INVALID_HANDLE_VALUE) return null;
    defer _ = w.CloseHandle(h);
    var size: i64 = 0;
    if (w.GetFileSizeEx(h, &size) == 0 or size <= 0 or size > 64 * 1024 * 1024) return null;
    const buf = alloc.alloc(u8, @intCast(size)) catch return null;
    var got: u32 = 0;
    if (w.ReadFile(h, buf.ptr, @intCast(buf.len), &got, null) == 0 or got != buf.len) {
        alloc.free(buf);
        return null;
    }
    return buf;
}

/// Natural size of an SVG from its root element: width/height (with units), else the
/// viewBox, else SVG's default 300 x 150.
pub fn svgSize(bytes: []const u8) [2]u32 {
    var tag: []const u8 = "";
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, bytes, i, "<svg")) |at| {
        const after = if (at + 4 < bytes.len) bytes[at + 4] else 0;
        if (after == ' ' or after == '\t' or after == '\r' or after == '\n' or after == '>') {
            const end = std.mem.indexOfScalarPos(u8, bytes, at, '>') orelse bytes.len;
            tag = bytes[at..end];
            break;
        }
        i = at + 4;
    }
    var vb_w: f32 = 0;
    var vb_h: f32 = 0;
    if (attr(tag, "viewBox")) |vb| {
        var nums: [4]f32 = .{ 0, 0, 0, 0 };
        var it = std.mem.tokenizeAny(u8, vb, " ,\t\r\n");
        var n: usize = 0;
        while (it.next()) |t| : (n += 1) {
            if (n >= 4) break;
            nums[n] = std.fmt.parseFloat(f32, t) catch 0;
        }
        vb_w = nums[2];
        vb_h = nums[3];
    }
    var width = if (attr(tag, "width")) |v| length(v) else 0;
    var height = if (attr(tag, "height")) |v| length(v) else 0;
    if (width <= 0 and height <= 0) {
        width = if (vb_w > 0) vb_w else 300;
        height = if (vb_h > 0) vb_h else 150;
    } else if (width <= 0) {
        width = if (vb_h > 0) height * vb_w / vb_h else height;
    } else if (height <= 0) {
        height = if (vb_w > 0) width * vb_h / vb_w else width;
    }
    return .{ clampDim(width), clampDim(height) };
}

/// Value of a name="value" (or 'value') attribute in a start tag.
fn attr(tag: []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, tag, i, name)) |at| {
        i = at + name.len;
        const before = if (at > 0) tag[at - 1] else ' ';
        if (before != ' ' and before != '\t' and before != '\r' and before != '\n') continue;
        var k = at + name.len;
        while (k < tag.len and tag[k] == ' ') k += 1;
        if (k >= tag.len or tag[k] != '=') continue;
        k += 1;
        while (k < tag.len and tag[k] == ' ') k += 1;
        if (k >= tag.len or (tag[k] != '"' and tag[k] != '\'')) continue;
        const q = tag[k];
        const end = std.mem.indexOfScalarPos(u8, tag, k + 1, q) orelse continue;
        return tag[k + 1 .. end];
    }
    return null;
}

/// CSS length in px; percentages and unknown units give 0 (use the viewBox instead).
fn length(v: []const u8) f32 {
    const s = std.mem.trim(u8, v, " ");
    var n: usize = 0;
    while (n < s.len and (std.ascii.isDigit(s[n]) or s[n] == '.' or s[n] == '-' or s[n] == '+' or s[n] == 'e' or s[n] == 'E')) n += 1;
    // "e"/"E" may start a unit ("em", "ex") rather than an exponent.
    while (n > 0 and (s[n - 1] == 'e' or s[n - 1] == 'E')) n -= 1;
    const num = std.fmt.parseFloat(f32, s[0..n]) catch return 0;
    const unit = std.mem.trim(u8, s[n..], " ");
    const scale: f32 = if (unit.len == 0 or std.mem.eql(u8, unit, "px")) 1 else if (std.mem.eql(u8, unit, "pt")) 4.0 / 3.0 else if (std.mem.eql(u8, unit, "pc")) 16 else if (std.mem.eql(u8, unit, "in")) 96 else if (std.mem.eql(u8, unit, "cm")) 96.0 / 2.54 else if (std.mem.eql(u8, unit, "mm")) 96.0 / 25.4 else if (std.mem.eql(u8, unit, "em")) 16 else if (std.mem.eql(u8, unit, "ex")) 8 else 0;
    return num * scale;
}

test "svg size from width/height, units and viewBox" {
    try std.testing.expectEqual([2]u32{ 120, 80 }, svgSize("<?xml version=\"1.0\"?>\n<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"120\" height=\"80px\">"));
    try std.testing.expectEqual([2]u32{ 200, 100 }, svgSize("<svg viewBox=\"0 0 200 100\">"));
    try std.testing.expectEqual([2]u32{ 96, 48 }, svgSize("<svg width='1in' viewBox='0,0,2,1'>"));
    try std.testing.expectEqual([2]u32{ 300, 150 }, svgSize("<svg>"));
    try std.testing.expectEqual([2]u32{ 32, 16 }, svgSize("<svg width=\"2em\" height=\"1em\">"));
}

test "SVG parse once, rebuild on theme/variable change without re-parsing, and preserve parse diagnostics" {
    _ = w.CoInitializeEx(null, w.COINIT_MULTITHREADED);
    var sv: SvgWorker = .{};
    defer sv.deinit();
    try std.testing.expect(sv.ensure());

    // SVG with no xmlns (triggers a parse diagnostic), color-scheme + light-dark(),
    // currentColor, and a host CSS variable var(--accent).
    const src =
        \\<svg width="100" height="50" viewBox="0 0 100 50" style="color-scheme: light dark">
        \\  <rect width="100" height="50" fill="light-dark(#ffffff, #101010)"/>
        \\  <circle cx="25" cy="25" r="10" fill="currentColor"/>
        \\  <circle cx="75" cy="25" r="10" fill="var(--accent, #0000ff)"/>
        \\</svg>
    ;
    var parse_diags: qdiag.Diagnostics = .init(gpa);
    defer parse_diags.deinit();
    const doc = try qsvg.Document.parse(gpa, src, .{ .diagnostics = &parse_diags });
    const parsed = try gpa.create(ParsedSvg);
    parsed.* = .{ .doc = doc, .parse_diags = copyDiags(&parse_diags) };
    defer parsed.release();
    try std.testing.expect(parsed.parse_diags.len >= 1); // missing xmlns diagnostic

    const light_vars = [_]qsvg.Theme.Variable{.{ .name = "--accent", .value = "#ff0000" }};
    const dark_vars = [_]qsvg.Theme.Variable{.{ .name = "--accent", .value = "#00ff00" }};

    const res_light = buildSvg(&sv, w.L("inline.svg"), parsed, false, .{ .r = 0.1, .g = 0.1, .b = 0.1 }, &light_vars);
    defer freeDiags(res_light.diags);
    try std.testing.expectEqual(@as(?*ParsedSvg, null), res_light.parsed); // reused existing ParsedSvg
    const d_light = res_light.drawing orelse return error.TestUnexpectedResult;
    defer {
        d_light.deinit();
        gpa.destroy(d_light);
    }
    try std.testing.expect(res_light.diags.len >= 1); // parse diagnostic preserved on rebuild

    const res_dark = buildSvg(&sv, w.L("inline.svg"), parsed, true, .{ .r = 0.9, .g = 0.9, .b = 0.9 }, &dark_vars);
    defer freeDiags(res_dark.diags);
    const d_dark = res_dark.drawing orelse return error.TestUnexpectedResult;
    defer {
        d_dark.deinit();
        gpa.destroy(d_dark);
    }
    try std.testing.expect(res_dark.diags.len >= 1);

    // Verify light vs dark fills differ (bg white vs #101010, currentColor, and --accent red vs green).
    try std.testing.expectEqual(@as(usize, 3), d_light.commands.items.len);
    try std.testing.expectEqual(@as(usize, 3), d_dark.commands.items.len);
    const bg_l = d_light.commands.items[0].fill.paint.solid;
    const bg_d = d_dark.commands.items[0].fill.paint.solid;
    try std.testing.expect(bg_l.r > 0.95 and bg_d.r < 0.15);
    const cc_l = d_light.commands.items[1].fill.paint.solid;
    const cc_d = d_dark.commands.items[1].fill.paint.solid;
    try std.testing.expect(cc_l.r < 0.2 and cc_d.r > 0.8);
    const acc_l = d_light.commands.items[2].fill.paint.solid;
    const acc_d = d_dark.commands.items[2].fill.paint.solid;
    try std.testing.expect(acc_l.r > 0.95 and acc_l.g < 0.05);
    try std.testing.expect(acc_d.g > 0.95 and acc_d.r < 0.05);
}

test "build sample SVGs and play directly onto RenderTarget (GPU + software) with device-loss recovery" {
    _ = w.CoInitializeEx(null, w.COINIT_MULTITHREADED);
    var sv: SvgWorker = .{};
    defer sv.deinit();
    try std.testing.expect(sv.ensure());

    var d2f: ?*d2d.Factory = null;
    try std.testing.expect(d2d.succeeded(d2d.D2D1CreateFactory(0, &d2d.Factory.iid, null, &d2f)));
    defer d2d.release(d2f.?);

    const paths = [_][:0]const u16{
        w.L("samples\\images\\ok.svg"),
        w.L("samples\\images\\warn.svg"),
        w.L("samples\\images\\badge.svg"),
        w.L("samples\\images\\logo.svg"),
        w.L("samples\\images\\fractions.svg"),
        w.L("samples\\images\\features.svg"),
        w.L("samples\\images\\labelled.svg"),
        w.L("samples\\project\\diagram.svg"),
    };

    var store: Store = .{};
    defer store.deinit();

    for (paths, 0..) |p, idx| {
        const bytes = readFile(p) orelse return error.TestUnexpectedResult;
        defer gpa.free(bytes);
        const sz = svgSize(bytes);
        const built = buildSvg(&sv, p, null, false, .{ .r = 0.12, .g = 0.14, .b = 0.16 }, &.{});
        const d = built.drawing orelse return error.TestUnexpectedResult;
        if (idx == paths.len - 1) try std.testing.expectEqual(@as(usize, 0), built.diags.len);
        try std.testing.expectEqual(@as(f32, @floatFromInt(sz[0])), @round(d.width));
        try std.testing.expectEqual(@as(f32, @floatFromInt(sz[1])), @round(d.height));
        try std.testing.expect(d.commands.items.len > 0);
        try std.testing.expect(!isHeavySvg(d));

        try store.entries.append(gpa, .{
            .id = @intCast(idx + 1),
            .path = try gpa.dupeSentinel(u16, p, 0),
            .mtime = 1,
            .info = .{ .w = sz[0], .h = sz[1], .orient = 1 },
            .state = .ready,
            .svg = true,
            .svg_doc = built.parsed,
            .svg_drawing = d,
            .svg_built_sig = store.currentThemeSig(),
            .diags = built.diags,
        });
        try store.refs.append(gpa, .{ .entry = @intCast(idx) });
    }

    // Also add a filter-heavy SVG to exercise the device-local offscreen Bitmap1 fallback.
    const filter_svg =
        \\<svg xmlns="http://www.w3.org/2000/svg" width="120" height="80" viewBox="0 0 120 80">
        \\  <defs><filter id="b"><feGaussianBlur stdDeviation="3"/></filter></defs>
        \\  <rect x="10" y="10" width="100" height="60" fill="#0969da" filter="url(#b)"/>
        \\</svg>
    ;
    var fdoc = try qsvg.Document.parse(gpa, filter_svg, .{});
    defer fdoc.deinit();
    const fdrawing = try gpa.create(qdraw.Drawing);
    fdrawing.* = try fdoc.build(gpa, &sv.ctx.?, .{});
    try std.testing.expect(isHeavySvg(fdrawing));
    const filter_idx: u32 = @intCast(store.entries.items.len);
    try store.entries.append(gpa, .{
        .id = filter_idx + 1,
        .path = try gpa.dupeSentinel(u16, w.L("filter.svg"), 0),
        .mtime = 1,
        .info = .{ .w = 120, .h = 80, .orient = 1 },
        .state = .ready,
        .svg = true,
        .svg_drawing = fdrawing,
        .svg_built_sig = store.currentThemeSig(),
    });
    try store.refs.append(gpa, .{ .entry = filter_idx });

    const hwnd = w.CreateWindowExW(0, w.L("STATIC"), w.L(""), 0, 0, 0, 600, 400, null, null, null, null) orelse return error.TestUnexpectedResult;
    defer _ = w.DestroyWindow(hwnd);

    // Draw on both GPU (0) and software (1) HwndRenderTargets, simulating D2DERR_RECREATE_TARGET between them.
    for ([_]u32{ 0, 1 }) |rt_type| {
        var rt: ?*d2d.RenderTarget = null;
        const hr = d2f.?.vtbl.CreateHwndRenderTarget(d2f.?, &.{ .type = rt_type, .dpi_x = 144, .dpi_y = 144 }, &.{
            .hwnd = hwnd,
            .size = .{ .width = 600, .height = 400 },
        }, &rt);
        try std.testing.expect(d2d.succeeded(hr));
        defer d2d.release(rt.?);

        // Two zooms/frames to verify CommandList caching and Bitmap1 resize without leaks.
        for ([_]f32{ 1.0, 1.75 }) |zoom| {
            store.beginPaint(rt.?, 144);
            defer store.endPaint();
            rt.?.beginDraw();
            rt.?.clear(.{ .r = 1, .g = 1, .b = 1 });
            var y: f32 = 8;
            for (0..store.refs.items.len) |i| {
                const lk = store.look(@intCast(i));
                try std.testing.expect(lk.svg);
                const r: d2d.RectF = .{ .left = 8, .top = y, .right = 8 + lk.w * zoom, .bottom = y + lk.h * zoom };
                store.drawSvg(@intCast(i), rt.?, r);
                y += 30;
            }
            try std.testing.expect(d2d.succeeded(rt.?.endDraw()));
        }

        // Verify CommandLists were cached for normal SVGs and Bitmap1 for the filter SVG.
        for (store.entries.items[0..paths.len]) |e| {
            try std.testing.expect(e.svg_cmd_list != null);
            try std.testing.expect(e.svg_bm == null);
        }
        try std.testing.expect(store.entries.items[filter_idx].svg_bm != null);
        try std.testing.expect(store.entries.items[filter_idx].svg_cmd_list == null);

        // Simulate D2DERR_RECREATE_TARGET: device caches are dropped, Drawings remain ready.
        store.releaseBitmaps();
        for (store.entries.items) |e| {
            try std.testing.expectEqual(@as(?*qwin.d2d.CommandList, null), e.svg_cmd_list);
            try std.testing.expectEqual(@as(?*qwin.d2d.Bitmap1, null), e.svg_bm);
            try std.testing.expect(e.svg_drawing != null);
            try std.testing.expectEqual(State.ready, e.state);
        }
    }
}

test "CommandList SVG playback clips to destination rect and produces crisp scaled pixels" {
    _ = w.CoInitializeEx(null, w.COINIT_MULTITHREADED);
    var sv: SvgWorker = .{};
    defer sv.deinit();
    try std.testing.expect(sv.ensure());

    // Overflowing SVG: red rect extends well outside the 40x40 viewBox.
    const overflow_svg =
        \\<svg xmlns="http://www.w3.org/2000/svg" width="40" height="40" viewBox="0 0 40 40">
        \\  <rect x="-40" y="-40" width="120" height="120" fill="#ff0000"/>
        \\</svg>
    ;
    var doc = try qsvg.Document.parse(gpa, overflow_svg, .{});
    defer doc.deinit();
    var drawing = try doc.build(gpa, &sv.ctx.?, .{});
    defer drawing.deinit();

    var d2f: ?*d2d.Factory = null;
    try std.testing.expect(d2d.succeeded(d2d.D2D1CreateFactory(0, &d2d.Factory.iid, null, &d2f)));
    defer d2d.release(d2f.?);

    const hwnd = w.CreateWindowExW(0, w.L("STATIC"), w.L(""), 0, 0, 0, 200, 200, null, null, null, null) orelse return error.TestUnexpectedResult;
    defer _ = w.DestroyWindow(hwnd);

    var rt: ?*d2d.RenderTarget = null;
    try std.testing.expect(d2d.succeeded(d2f.?.vtbl.CreateHwndRenderTarget(d2f.?, &.{ .type = 1, .dpi_x = 96, .dpi_y = 96 }, &.{
        .hwnd = hwnd,
        .size = .{ .width = 200, .height = 200 },
    }, &rt)));
    defer d2d.release(rt.?);

    const main_dc = queryDeviceContext(rt.?) orelse return error.TestUnexpectedResult;
    defer qwin.release(main_dc);
    var dev: ?*qwin.d2d.Device = null;
    main_dc.vtbl.GetDevice(main_dc, &dev);
    defer qwin.release(dev.?);

    const rec_dc = try dev.?.createDeviceContext();
    defer qwin.release(rec_dc);
    const cl = try drawing.record(rec_dc, .identity);
    defer qwin.release(cl);

    // Draw scaled 2x into [20, 100) x [30, 110) on a 160x160 target bitmap and read back pixels.
    const canvas_dc = try dev.?.createDeviceContext();
    defer qwin.release(canvas_dc);
    const target = try canvas_dc.createBitmap(.{ .width = 160, .height = 160 }, .{ .options = qwin.d2d.BITMAP_OPTIONS_TARGET });
    defer qwin.release(target);
    const readback = try canvas_dc.createBitmap(.{ .width = 160, .height = 160 }, .{ .options = qwin.d2d.BITMAP_OPTIONS_CPU_READ | qwin.d2d.BITMAP_OPTIONS_CANNOT_DRAW });
    defer qwin.release(readback);

    canvas_dc.setTarget(target.image());
    defer canvas_dc.setTarget(null);
    canvas_dc.beginDraw();
    canvas_dc.clear(.{ .r = 1, .g = 1, .b = 1, .a = 1 });
    canvas_dc.pushAxisAlignedClip(.{ .left = 20, .top = 30, .right = 100, .bottom = 110 }, qwin.d2d.ANTIALIAS_MODE_ALIASED);
    canvas_dc.setTransform(.{ .m11 = 2, .m22 = 2, .dx = 20, .dy = 30 });
    canvas_dc.drawImage(cl.image());
    canvas_dc.setTransform(.identity);
    canvas_dc.popAxisAlignedClip();
    try canvas_dc.endDraw();

    try readback.copyFrom(target);
    const mapped = try readback.map();
    defer readback.unmap();
    const px = struct {
        fn at(m: qwin.d2d.MappedRect, x: usize, y: usize) [4]u8 {
            return m.bits[y * m.pitch + x * 4 ..][0..4].*;
        }
    }.at;
    // Inside [20, 100) x [30, 110): pure red (BGRA = 0, 0, 255, 255).
    try std.testing.expectEqual([4]u8{ 0, 0, 255, 255 }, px(mapped, 60, 70));
    try std.testing.expectEqual([4]u8{ 0, 0, 255, 255 }, px(mapped, 21, 31));
    try std.testing.expectEqual([4]u8{ 0, 0, 255, 255 }, px(mapped, 98, 108));
    // Outside the destination rect: clipped cleanly to pure white background (255, 255, 255, 255).
    try std.testing.expectEqual([4]u8{ 255, 255, 255, 255 }, px(mapped, 15, 70));
    try std.testing.expectEqual([4]u8{ 255, 255, 255, 255 }, px(mapped, 105, 70));
    try std.testing.expectEqual([4]u8{ 255, 255, 255, 255 }, px(mapped, 60, 25));
    try std.testing.expectEqual([4]u8{ 255, 255, 255, 255 }, px(mapped, 60, 115));
}
