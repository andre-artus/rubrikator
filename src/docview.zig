//! DocView: the Markdown document as one lattice control. It owns the renderer copied from
//! mdview (the parsed document, its layout, images, styles and math) and draws it with
//! Direct2D straight onto lattice's device context (`Canvas.native`), under lattice's
//! transform. A lattice ScrollBar scrolls it; widget timers drive the background layout of
//! large documents.
//!
//! Paths are UTF-16 here, as in the renderer; the app converts at the boundary.

const std = @import("std");
const lt = @import("lattice");
const w = @import("win32.zig");
const d2d = @import("d2d.zig");
const dm = @import("doc.zig");
const view = @import("view.zig");
const images = @import("images.zig");
const math = @import("math.zig");
const stylem = @import("style.zig");
const theme = @import("theme.zig");
const tasks = @import("tasks.zig");
const util = @import("util.zig");

const L = w.L;
const gpa = std.heap.smp_allocator;

/// The one document control (the image resolver and the decoder's results find it here).
var instance: ?*DocView = null;

pub const WatchedFile = struct { path: [:0]u16, mtime: u64 };

pub const DocView = struct {
    base: lt.Widget,
    platform: *lt.Platform,
    vbar: *lt.ScrollBar,
    res: view.Res,
    v: view.View = .{},
    doc: ?*dm.Doc = null,
    imgs: images.Store = .{},
    doc_style: stylem.DocumentStyle = .init(gpa),

    dialect_override: ?dm.Dialect = null,
    dialect: dm.Dialect = .github,
    dark: bool = false,

    /// The document's full path, NUL-terminated (path_len 0: none).
    path: [util.max_path]u16 = undefined,
    path_len: usize = 0,
    file_time: u64 = 0,
    file_size: u64 = 0,
    file_utf16: bool = false,
    /// The folder the Files tree shows: project stylesheets and macros are looked for from
    /// the document's folder up to here (empty: the document's folder only).
    root: [util.max_path]u16 = undefined,
    root_len: usize = 0,
    /// Stylesheets and macro files in use, for live reload.
    watched: std.ArrayList(WatchedFile) = .empty,

    /// The width the layout was built for (-1: stale).
    laid_w: f32 = -1,
    scroll: f32 = 0,
    /// Where the view was before a reload (kept in place by relayout).
    keep_place: ?view.Place = null,
    /// The device context and device generation the brushes were made for.
    rt_seen: ?*d2d.RenderTarget = null,
    gen_seen: u32 = 0,
    idle_timer: usize = 0,
    /// When background-measured heights were last applied.
    last_commit: i64 = 0,
    dpi: f32 = 96,

    parse_ms: f64 = 0,
    layout_ms: f64 = 0,
    paint_ms: f64 = 0,
    painted: bool = false,
    bad_utf8: ?dm.Utf8Error = null,
    /// Shown instead of a document (owned by the caller, static).
    message: []const u8 = "",
    error_msg: ?[]const u8 = null,

    /// A document was loaded or reloaded, or its layout changed (title, contents, warnings).
    on_change: lt.Callback(*DocView) = .none,
    /// The scroll position changed (the contents' current section).
    on_scroll: lt.Callback(*DocView) = .none,
    /// The first frame was drawn (startup timing).
    on_first_paint: lt.Callback(*DocView) = .none,

    const vtable: lt.core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .arrange = arrange,
        .paint = paint,
        .event = event,
        .describe = describe,
    };

    pub fn create(platform: *lt.Platform, dark: bool) !*DocView {
        var dw: ?*d2d.DWriteFactory = null;
        if (!d2d.succeeded(d2d.DWriteCreateFactory(0, &d2d.DWriteFactory.iid, &dw))) return error.NoDirectWrite;
        const self = try gpa.create(DocView);
        errdefer gpa.destroy(self);
        const vbar = try lt.ScrollBar.create(gpa, .{});
        self.* = .{
            .base = .init(&vtable, gpa, .{}),
            .platform = platform,
            .vbar = vbar,
            .res = .{ .dw = dw.?, .mono = pickMono(dw.?) },
            .dark = dark,
        };
        self.base.flags.focusable = true;
        self.base.flags.clip = true;
        try self.base.addChild(vbar.widget());
        vbar.on_scroll = .of(DocView, self, onBar);
        self.res.buildFormats();
        math.setup(dw.?, self.res.mono); // qwire math starts on the first formula
        self.doc_style.reset(dark);
        self.res.setStyle(self.doc_style.computed);
        self.imgs.setTheme(dark, self.palette().get(.text));
        self.imgs.start(.{ .ctx = self, .func = notifyImage });
        instance = self;
        return self;
    }

    pub fn widget(self: *DocView) *lt.Widget {
        return &self.base;
    }

    fn destroy(wd: *lt.Widget) void {
        const self = wd.as(DocView);
        if (instance == self) instance = null;
        self.v.release();
        self.v.arena.deinit();
        if (self.doc) |d| d.deinit();
        self.imgs.deinit();
        self.res.releaseBrushes();
        self.res.releaseFormats();
        d2d.release(self.res.dw);
        self.doc_style.deinit();
        self.clearWatched();
        self.watched.deinit(gpa);
        gpa.destroy(self);
    }

    fn pickMono(dw: *d2d.DWriteFactory) [*:0]const u16 {
        for (theme.mono_fonts) |name| if (dw.hasFamily(name)) return name;
        return theme.mono_fonts[theme.mono_fonts.len - 1];
    }

    pub fn palette(self: *const DocView) *const theme.Palette {
        return &self.doc_style.computed.palette;
    }

    /// The document's path (empty when none is open).
    pub fn docPath(self: *const DocView) []const u16 {
        return self.path[0..self.path_len];
    }

    pub fn setRoot(self: *DocView, root: []const u16) void {
        const n = @min(root.len, self.root.len - 1);
        @memcpy(self.root[0..n], root[0..n]);
        self.root_len = n;
    }

    // ------------------------------------------------------------ geometry

    fn viewW(self: *const DocView) f32 {
        return self.base.contentRect().w;
    }
    fn viewH(self: *const DocView) f32 {
        return self.base.contentRect().h;
    }

    pub fn lineStep(self: *const DocView) f32 {
        return self.res.size() * theme.line_height;
    }

    pub fn pageStep(self: *const DocView) f32 {
        return @max(self.lineStep(), self.viewH() - 2 * self.lineStep());
    }

    fn maxScroll(self: *const DocView) f32 {
        return @max(0, self.v.height - self.viewH());
    }

    fn clampScroll(self: *DocView) void {
        self.scroll = std.math.clamp(self.scroll, 0, self.maxScroll());
    }

    fn laidOut(self: *const DocView) bool {
        return self.laid_w == self.viewW();
    }

    fn measure(_: *lt.Widget, _: *lt.Ui, available: lt.gfx.Size) lt.gfx.Size {
        return .{ .w = if (std.math.isInf(available.w)) 600 else available.w, .h = if (std.math.isInf(available.h)) 400 else available.h };
    }

    fn arrange(wd: *lt.Widget, ui: *lt.Ui, content: lt.gfx.Rect) void {
        const self = wd.as(DocView);
        const t = ui.theme.scrollbar_size;
        self.vbar.base.arrange(ui, .{ .x = content.right() - t, .y = content.y, .w = t, .h = content.h });
        self.syncBar();
    }

    fn syncBar(self: *DocView) void {
        self.vbar.setRange(if (self.doc != null) self.v.height else 0, self.viewH());
        _ = self.vbar.setValue(self.scroll);
    }

    fn onBar(self: *DocView, bar: *lt.ScrollBar) void {
        self.scrollTo(bar.value);
    }

    // ------------------------------------------------------------ layout

    /// Lays the document out for the current width, keeping the first visible block in place.
    fn relayout(self: *DocView) void {
        const d = self.doc orelse {
            self.laid_w = self.viewW();
            return;
        };
        const place = self.keep_place orelse self.v.placeAt(self.scroll);
        self.keep_place = null;
        const t0 = util.qpc();
        self.v.build(&self.res, d, &self.imgs, self.viewW(), 0);
        self.laid_w = self.viewW();
        if (place) |pl| if (pl.block < self.v.items.len) {
            self.scroll = self.v.items[pl.block].y - pl.off;
        };
        self.clampScroll();
        self.syncView();
        self.layout_ms = util.msSince(t0);
        self.last_commit = util.qpc();
        self.on_change.call(self);
    }

    /// Lays out what's on screen (large documents are laid out lazily); may adjust the scroll
    /// position to keep the view steady as estimated heights become exact.
    fn syncView(self: *DocView) void {
        const d = self.doc orelse return;
        if (!self.laidOut()) return;
        _ = self.v.realize(&self.res, d, &self.imgs, &self.scroll, 0, self.viewH());
        self.syncBar();
        self.ensureIdle();
    }

    /// Keeps the background layout timer running while blocks are still unmeasured.
    fn ensureIdle(self: *DocView) void {
        const ui = self.base.ui orelse return;
        const pending = self.doc != null and self.laidOut() and self.v.idlePending();
        if (pending and !ui.hasTimer(self.idle_timer)) {
            self.idle_timer = ui.startTimer(&self.base, 10);
        } else if (!pending and self.idle_timer != 0) {
            ui.stopTimer(self.idle_timer);
            self.idle_timer = 0;
        }
    }

    /// Measures a few milliseconds' worth of blocks; applies the heights a few times a
    /// second (repainting keeps the view in place and updates the scroll bar).
    fn idleSlice(self: *DocView) void {
        const d = self.doc orelse return self.ensureIdle();
        if (!self.laidOut()) return self.ensureIdle();
        self.v.idle(&self.res, d, &self.imgs, 6000);
        if (!self.v.idlePending() or util.msSince(self.last_commit) > 250) {
            self.last_commit = util.qpc();
            self.base.invalidate();
        }
        self.ensureIdle();
    }

    pub fn scrollTo(self: *DocView, y: f32) void {
        const ny = std.math.clamp(y, 0, self.maxScroll());
        if (ny == self.scroll) return;
        self.scroll = ny;
        self.syncView();
        self.base.invalidate();
        self.on_scroll.call(self);
    }

    pub fn scrollBy(self: *DocView, dy: f32) void {
        self.scrollTo(self.scroll + dy);
    }

    /// Scrolls so that block `i` is at the top.
    pub fn scrollToBlock(self: *DocView, i: usize) void {
        if (!self.laidOut() or i >= self.v.items.len) return;
        self.scrollTo(self.v.items[i].y - theme.margin / 2);
    }

    pub fn zoom(self: *DocView, factor: f32) void {
        self.res.zoom = std.math.clamp(self.res.zoom * factor, 0.5, 3);
        self.res.buildFormats();
        self.laid_w = -1;
        self.base.invalidate();
    }

    pub fn resetZoom(self: *DocView) void {
        self.zoom(1 / self.res.zoom);
    }

    // ------------------------------------------------------------ loading

    /// Reads, parses and shows `path`. `keep_scroll`: a reload (live reload, F5, another
    /// mode), keeping the place.
    pub fn loadFile(self: *DocView, path: []const u16, keep_scroll: bool) bool {
        if (path.len >= self.path.len) return false;
        var pathz: [util.max_path]u16 = undefined;
        @memcpy(pathz[0..path.len], path);
        pathz[path.len] = 0;
        const z = pathz[0..path.len :0];

        var file_is_utf16 = false;
        const src = util.readFileUtf8(gpa, z, &file_is_utf16) orelse {
            self.error_msg = "Could not read the file.";
            self.base.invalidate();
            return false;
        };
        defer gpa.free(src);
        const stats = tasks.readFileStats(z);

        const t0 = util.qpc();
        const dialect = self.dialect_override orelse dm.Dialect.detect(src);
        const d = dm.parse(gpa, src, dialect) catch {
            self.error_msg = "Could not parse the file.";
            self.base.invalidate();
            return false;
        };
        self.parse_ms = util.msSince(t0);

        self.keep_place = if (keep_scroll) self.v.placeAt(self.scroll) else null;
        self.v.release();
        if (self.doc) |old| old.deinit();
        self.doc = d;
        self.dialect = dialect;
        self.error_msg = null;
        self.bad_utf8 = dm.checkUtf8(src);
        @memcpy(self.path[0 .. path.len + 1], pathz[0 .. path.len + 1]);
        self.path_len = path.len;
        self.file_time = if (stats) |st| st.mtime else util.lastWriteTime(z);
        self.file_size = if (stats) |st| st.size else src.len;
        self.file_utf16 = file_is_utf16;
        self.clearWatched();
        self.loadStylesheets(d);
        self.imgs.sync(d, resolveImage);
        self.loadMathMacros(d);
        if (!keep_scroll) self.scroll = 0;
        self.laid_w = -1;
        self.base.invalidate();
        self.on_change.call(self);
        return true;
    }

    /// Reloads the document in place (F5, a change on disk).
    pub fn reload(self: *DocView) void {
        if (self.path_len > 0) _ = self.loadFile(self.path[0..self.path_len], true);
    }

    /// Closes the document, showing `message` instead.
    pub fn clear(self: *DocView, message: []const u8) void {
        self.v.release();
        if (self.doc) |old| old.deinit();
        self.doc = null;
        self.path_len = 0;
        self.error_msg = null;
        self.message = message;
        self.scroll = 0;
        self.clearWatched();
        self.laid_w = -1;
        self.syncBar();
        self.base.invalidate();
        self.on_change.call(self);
    }

    pub fn setMessage(self: *DocView, message: []const u8) void {
        self.message = message;
        self.base.invalidate();
    }

    /// Parses the document again as `d` (Ctrl+1/2/3).
    pub fn setDialect(self: *DocView, d: dm.Dialect) void {
        self.dialect_override = d;
        self.reload();
    }

    /// Light or dark document colours (the theme changed).
    pub fn setDark(self: *DocView, dark: bool) void {
        if (dark == self.dark) return;
        self.dark = dark;
        self.doc_style.setDark(dark);
        self.applyStyle();
        self.base.invalidate();
        self.on_change.call(self);
    }

    fn applyStyle(self: *DocView) void {
        self.res.setStyle(self.doc_style.computed);
        if (self.rt_seen != null) self.res.setPalette(self.palette());
        self.imgs.setThemeVars(self.dark, self.palette().get(.text), self.doc_style.computed.svg_vars);
        self.laid_w = -1;
    }

    fn clearWatched(self: *DocView) void {
        for (self.watched.items) |ws| gpa.free(ws.path);
        self.watched.clearRetainingCapacity();
    }

    fn watch(self: *DocView, path: [:0]const u16) void {
        const dup = gpa.dupeSentinel(u16, path, 0) catch return;
        self.watched.append(gpa, .{ .path = dup, .mtime = util.lastWriteTime(path) }) catch gpa.free(dup);
    }

    /// A stylesheet or macro file in use changed on disk.
    pub fn watchedChanged(self: *const DocView) bool {
        for (self.watched.items) |ws| if (util.lastWriteTime(ws.path) != ws.mtime) return true;
        return false;
    }

    /// Whether the document, an image it shows, or a stylesheet or macro file it uses
    /// changed on disk since it was loaded.
    pub fn changedOnDisk(self: *DocView) bool {
        if (self.path_len == 0) return false;
        const t = util.lastWriteTime(self.path[0..self.path_len :0]);
        if (t == 0) return false; // mid-save (deleted and not yet written again)
        return t != self.file_time or self.watchedChanged() or self.imgs.filesChanged();
    }

    /// The stylesheets and macro files in use (for watching their folders).
    pub fn watchedFiles(self: *const DocView) []const WatchedFile {
        return self.watched.items;
    }

    /// Finds the nearest `rubrikator.css` (from the document's folder up to the Files root)
    /// plus any front-matter `css:` files, and applies them.
    fn loadStylesheets(self: *DocView, d: *const dm.Doc) void {
        var sheets: std.ArrayList(stylem.SourceSheet) = .empty;
        var path_bufs: std.ArrayList([]u8) = .empty;
        defer {
            for (sheets.items) |s| gpa.free(s.bytes);
            sheets.deinit(gpa);
            for (path_bufs.items) |pb| gpa.free(pb);
            path_bufs.deinit(gpa);
        }
        var missing: std.ArrayList([]const u8) = .empty;
        defer missing.deinit(gpa);

        if (self.findProjectFile(L("\\rubrikator.css"))) |proj| {
            defer gpa.free(proj);
            _ = self.addSheet(&sheets, &path_bufs, "rubrikator.css", proj);
        }
        for (d.meta.css) |rel| {
            var buf: [util.max_path]u16 = undefined;
            const resolved = self.resolveLocal(.{ .target = rel }, &buf) orelse {
                missing.append(gpa, rel) catch {};
                continue;
            };
            if (!self.addSheet(&sheets, &path_bufs, rel, resolved)) missing.append(gpa, rel) catch {};
        }
        self.doc_style.load(sheets.items, missing.items, self.dark);
        self.applyStyle();
    }

    fn addSheet(self: *DocView, sheets: *std.ArrayList(stylem.SourceSheet), path_bufs: *std.ArrayList([]u8), name: []const u8, path: [:0]const u16) bool {
        const bytes = util.readFileUtf8(gpa, path, null) orelse return false;
        self.watch(path);
        var u8buf: [1024]u8 = undefined;
        var p8: []const u8 = "";
        if (gpa.dupe(u8, util.utf16ToUtf8Buf(path, &u8buf))) |dup| {
            path_bufs.append(gpa, dup) catch gpa.free(dup);
            p8 = dup;
        } else |_| {}
        sheets.append(gpa, .{ .name = name, .path = p8, .bytes = bytes }) catch gpa.free(bytes);
        return true;
    }

    /// Finds the nearest `macros.tex` (from the document's folder up to the Files root),
    /// plus front-matter `macros:` files and `header-includes`, and sets up qwire math.
    fn loadMathMacros(self: *DocView, d: *const dm.Doc) void {
        var sources: std.ArrayList(math.MacroSource) = .empty;
        var owned: std.ArrayList([]u8) = .empty;
        defer {
            for (owned.items) |b| gpa.free(b);
            owned.deinit(gpa);
            sources.deinit(gpa);
        }
        var missing: std.ArrayList([]const u8) = .empty;
        defer missing.deinit(gpa);

        if (self.findProjectFile(L("\\macros.tex"))) |proj| {
            defer gpa.free(proj);
            _ = self.addMacros(&sources, &owned, "macros.tex", proj);
        }
        for (d.meta.macros) |rel| {
            var buf: [util.max_path]u16 = undefined;
            const resolved = self.resolveLocal(.{ .target = rel }, &buf) orelse {
                missing.append(gpa, rel) catch {};
                continue;
            };
            if (!self.addMacros(&sources, &owned, rel, resolved)) missing.append(gpa, rel) catch {};
        }
        if (d.meta.header_includes.len > 0) {
            var dbuf: [1024]u8 = undefined;
            var dp: []const u8 = "";
            if (gpa.dupe(u8, util.utf16ToUtf8Buf(self.docPath(), &dbuf))) |dup| {
                owned.append(gpa, dup) catch gpa.free(dup);
                dp = dup;
            } else |_| {}
            sources.append(gpa, .{ .name = "header-includes", .path = dp, .bytes = d.meta.header_includes }) catch {};
        }
        math.setDocumentConfig(d.meta.math_font orelse self.doc_style.computed.math_font, sources.items, missing.items);
    }

    fn addMacros(self: *DocView, sources: *std.ArrayList(math.MacroSource), owned: *std.ArrayList([]u8), name: []const u8, path: [:0]const u16) bool {
        const bytes = util.readFileUtf8(gpa, path, null) orelse return false;
        self.watch(path);
        owned.append(gpa, bytes) catch {
            gpa.free(bytes);
            return false;
        };
        var u8buf: [1024]u8 = undefined;
        var p8: []const u8 = "";
        if (gpa.dupe(u8, util.utf16ToUtf8Buf(path, &u8buf))) |dup| {
            owned.append(gpa, dup) catch gpa.free(dup);
            p8 = dup;
        } else |_| {}
        sources.append(gpa, .{ .name = name, .path = p8, .bytes = bytes }) catch {};
        return true;
    }

    /// The nearest file `suffix` ("\\name") from the document's folder up to the Files root
    /// (owned), if there is one.
    fn findProjectFile(self: *const DocView, suffix: []const u16) ?[:0]u16 {
        const doc_path = self.docPath();
        var dir_end = std.mem.lastIndexOfScalar(u16, doc_path, '\\') orelse return null;
        const root = self.root[0..self.root_len];
        const stop_len: usize = if (root.len > 0 and util.isUnder(doc_path[0..dir_end], root)) root.len else dir_end;
        var cand: [util.max_path]u16 = undefined;
        while (true) {
            if (dir_end + suffix.len < cand.len) {
                @memcpy(cand[0..dir_end], doc_path[0..dir_end]);
                @memcpy(cand[dir_end..][0..suffix.len], suffix);
                cand[dir_end + suffix.len] = 0;
                const z = cand[0 .. dir_end + suffix.len :0];
                const attrs = w.GetFileAttributesW(z);
                if (attrs != w.INVALID_FILE_ATTRIBUTES and attrs & w.FILE_ATTRIBUTE_DIRECTORY == 0) {
                    return gpa.dupeSentinel(u16, z, 0) catch null;
                }
            }
            if (dir_end <= stop_len) break;
            dir_end = std.mem.lastIndexOfScalar(u16, doc_path[0..dir_end], '\\') orelse break;
        }
        return null;
    }

    /// The absolute path of a local link target, relative to the document.
    pub fn resolveLocal(self: *const DocView, link: dm.Link, full: *[util.max_path]u16) ?[:0]const u16 {
        const target = link.target;
        const rel_enc = target[0 .. std.mem.indexOfAny(u8, target, "#?") orelse target.len];
        if (rel_enc.len == 0) return null;
        var rel_buf: [2048]u8 = undefined;
        const rel = util.percentDecode(rel_enc, &rel_buf);

        var joined: [util.max_path]u16 = undefined;
        var n: usize = 0;
        const absolute = rel.len >= 2 and rel[1] == ':';
        if (!absolute) {
            const slash = std.mem.lastIndexOfScalar(u16, self.docPath(), '\\') orelse return null;
            @memcpy(joined[0 .. slash + 1], self.path[0 .. slash + 1]);
            n = slash + 1;
        }
        var rel16: [2048]u16 = undefined;
        const r16 = util.utf8ToUtf16z(std.mem.trimStart(u8, rel, "/"), &rel16) orelse return null;
        if (n + r16.len + 4 >= joined.len) return null;
        for (r16) |c| {
            joined[n] = if (c == '/') '\\' else c;
            n += 1;
        }
        if (link.wiki and std.mem.indexOfScalar(u16, r16, '.') == null) {
            for (L(".md")) |c| {
                joined[n] = c;
                n += 1;
            }
        }
        joined[n] = 0;
        const fl = w.GetFullPathNameW(joined[0..n :0], full.len, full, null);
        if (fl == 0 or fl >= full.len) return null;
        full[fl] = 0;
        return full[0..fl :0];
    }

    fn resolveImage(src: []const u8, buf: *[util.max_path]u16) ?[:0]const u16 {
        const self = instance orelse return null;
        return self.resolveLocal(.{ .target = src }, buf);
    }

    // ------------------------------------------------------------ images

    /// On the decoding thread: hands the result to the UI thread.
    fn notifyImage(ctx: ?*anyopaque, r: *images.DecodeResult) bool {
        const self: *DocView = @ptrCast(@alignCast(ctx.?));
        self.platform.postToUi(.{ .ctx = r, .func = onImageTask }) catch return false;
        return true;
    }

    fn onImageTask(p: ?*anyopaque) void {
        const r: *images.DecodeResult = @ptrCast(@alignCast(p.?));
        const self = instance orelse return images.discardResult(r);
        switch (self.imgs.onDecoded(r)) {
            .none => {},
            .repaint => {
                self.base.invalidate();
                self.on_change.call(self);
            },
            .relayout => {
                self.laid_w = -1;
                self.base.invalidate();
                self.on_change.call(self);
            },
        }
    }

    // ------------------------------------------------------------ painting

    /// Brushes, bitmaps and layouts belong to one device context: make them again for a
    /// new one (the first paint, or after the GPU device was lost).
    fn useTarget(self: *DocView, rt: *d2d.RenderTarget, gen: u32) void {
        if (self.rt_seen == rt and self.gen_seen == gen) return;
        if (self.rt_seen != null) {
            self.v.release();
            self.imgs.releaseBitmaps();
            self.res.releaseBrushes();
        }
        self.rt_seen = rt;
        self.gen_seen = gen;
        self.res.createBrushes(rt, self.palette());
        self.laid_w = -1;
    }

    fn paint(wd: *lt.Widget, ctx: *lt.core.PaintContext) void {
        const self = wd.as(DocView);
        const nc = ctx.canvas.native() orelse return;
        const rt: *d2d.RenderTarget = @ptrCast(@alignCast(nc.context));
        const gen: u32 = if (@hasField(@TypeOf(ctx.canvas.*), "device_generation")) ctx.canvas.device_generation else 0;
        self.useTarget(rt, gen);
        self.dpi = 96 * nc.scale;
        const t_paint = util.qpc();
        if (!self.laidOut()) self.relayout();
        self.syncView();

        const r = wd.contentRect();
        const bg = self.res.scratch orelse return;
        bg.setColor(self.palette().get(.bg));
        rt.fillRect(.{ .left = r.x, .top = r.y, .right = r.right(), .bottom = r.bottom() }, bg);
        if (self.doc) |d| {
            self.imgs.realize(rt);
            self.v.paint(rt, &self.res, d, &self.imgs, .{ .dpi = self.dpi }, r.x, self.scroll - r.y, r.h);
        } else {
            self.paintMessage(rt, r, self.error_msg orelse self.message);
        }
        self.paint_ms = util.msSince(t_paint);
        if (!self.painted) {
            self.painted = true;
            self.on_first_paint.call(self);
        }
    }

    fn paintMessage(self: *DocView, rt: *d2d.RenderTarget, r: lt.gfx.Rect, msg: []const u8) void {
        if (msg.len == 0) return;
        var buf: [512]u16 = undefined;
        const n = w.MultiByteToWideChar(w.CP_UTF8, 0, msg.ptr, @intCast(@min(msg.len, 1000)), &buf, buf.len);
        const f = self.res.body orelse return;
        const lay = self.res.dw.createTextLayout(buf[0..@intCast(@max(0, n))], f, @max(100, r.w - 2 * theme.margin)) orelse return;
        defer d2d.release(lay);
        rt.drawText(r.x + theme.margin, r.y + theme.margin, lay, self.res.brush(.muted));
    }

    // ------------------------------------------------------------ input

    fn event(wd: *lt.Widget, ctx: *lt.core.EventContext, e: lt.core.Event) void {
        const self = wd.as(DocView);
        switch (e) {
            .timer => |id| if (id == self.idle_timer) self.idleSlice(),
            else => {},
        }
        if (!ctx.isTargetOrBubble()) return;
        switch (e) {
            .wheel => |wh| {
                if (wh.mods.ctrl) {
                    self.zoom(if (wh.delta.y > 0) 1.1 else 1.0 / 1.1);
                } else {
                    self.scrollBy(-wh.delta.y * 3 * self.lineStep());
                }
                ctx.handle();
            },
            .pointer_down => |b| {
                if (b.button == .left) ctx.focus(wd);
            },
            .key_down => |k| if (self.onKey(k)) ctx.handle(),
            else => {},
        }
    }

    fn onKey(self: *DocView, k: lt.platform.KeyEvent) bool {
        if (k.mods.alt) return false;
        const page = self.pageStep();
        if (k.mods.ctrl) {
            switch (k.key) {
                .home => self.scrollTo(0),
                .end => self.scrollTo(self.v.height),
                else => return false,
            }
            return true;
        }
        switch (k.key) {
            .up => self.scrollBy(-self.lineStep()),
            .down => self.scrollBy(self.lineStep()),
            .page_up => self.scrollBy(-page),
            .page_down => self.scrollBy(page),
            .space => self.scrollBy(if (k.mods.shift) -page else page),
            .home => self.scrollTo(0),
            .end => self.scrollTo(self.v.height),
            else => return false,
        }
        return true;
    }

    fn describe(wd: *lt.Widget) lt.core.a11y.Info {
        const self = wd.as(DocView);
        _ = self;
        return .{ .role = .pane, .name = "Document" };
    }
};
