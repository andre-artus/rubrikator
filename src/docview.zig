//! DocView: the Markdown document as one lattice control. It owns the document renderer
//! (the parsed document, its layout, images, styles and math) and draws it with
//! Direct2D straight onto lattice's device context (`Canvas.native`), under lattice's
//! transform. A lattice ScrollBar scrolls it; widget timers drive the background layout of
//! large documents.
//!
//! File paths are UTF-8 throughout; document text remains UTF-16 for DirectWrite.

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
const lightbox = @import("lightbox.zig");
const warnings = @import("warnings.zig");
const util = @import("util.zig");

const L = w.L;
const gpa = std.heap.smp_allocator;

/// The one document control (the image resolver and the decoder's results find it here).
var instance: ?*DocView = null;

pub const WatchedFile = struct { path: []u8, mtime: u64 };
/// A place to go back to: the file and where it was scrolled.
pub const HistoryEntry = struct { path: []u8, scroll: f32, place: ?view.Place = null };
/// Finds a file by name under the opened folder (wiki links): fills `buf`, returns the path.
pub const FindByName = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, name: []const u8, buf: []u8) ?[]const u8,
};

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

    /// The document's full UTF-8 path (path_len 0: none).
    path: [4096]u8 = undefined,
    path_len: usize = 0,
    file_time: u64 = 0,
    file_size: u64 = 0,
    file_utf16: bool = false,
    /// The folder the Files tree shows: project stylesheets and macros are looked for from
    /// the document's folder up to here (empty: the document's folder only), UTF-8.
    root: [4096]u8 = undefined,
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

    // Links and history.
    hover_link: ?u32 = null,
    /// Over the document's text (I-beam cursor).
    hover_text: bool = false,
    mouse: lt.gfx.Point = .{},
    mouse_inside: bool = false,
    /// The link the left button went down on (followed if it comes up on the same one).
    down_link: ?u32 = null,
    /// The task checkbox pressed (toggled on release over the same one).
    down_checkbox: ?usize = null,
    /// Double-clicking a block SVG, or an image shrunk to fit, zooms it over the document
    /// (PgUp/PgDn step through them).
    lb: lightbox.Lightbox = .{},
    lb_items: std.ArrayList(u32) = .empty, // scratch for `zoomableImages`
    /// Checkbox toggles written to the file, for Ctrl+Z / Ctrl+Y.
    undo: tasks.ToggleHistory = .{},
    /// Why the last checkbox write failed (shown in the warning bar until a write succeeds).
    persist_warn: [160]u8 = undefined,
    persist_warn_len: usize = 0,
    /// Everything the renderer couldn't do as written (the warning bar lists it).
    warns: warnings.List = .init(gpa),
    warns_sig: u64 = 0,
    warns_posted: bool = false,
    /// A footnote reference's preview, drawn near the bottom.
    pill: ?*d2d.TextLayout = null,
    pill_fmt: ?*d2d.TextFormat = null,
    /// A heading to scroll to once the next layout is built (a link's #fragment).
    anchor: [256]u8 = undefined,
    anchor_len: usize = 0,
    back: std.ArrayList(HistoryEntry) = .empty,
    forward: std.ArrayList(HistoryEntry) = .empty,
    find_by_name: ?FindByName = null,

    // Selection: anchor and focus positions in doc.text (unordered).
    sel_a: u32 = 0,
    sel_b: u32 = 0,
    /// The left button is down in the text, dragging out a selection.
    selecting: bool = false,
    /// The drag moved: not a click.
    sel_moved: bool = false,
    down_pos: lt.gfx.Point = .{},
    /// The last double click (a third click selects the paragraph).
    dbl_ms: i64 = 0,
    dbl_pos: lt.gfx.Point = .{},
    // The caret: placed by a click (hidden after 8 s idle) or kept by caret browsing (F7).
    caret_active: bool = false,
    caret_browsing: bool = false,
    caret_pos: u32 = 0,
    /// The column kept while moving up and down.
    caret_x: ?f32 = null,
    /// Ctrl+W history, for Ctrl+Shift+W.
    expand_hist: dm.ExpandStack = .{},
    caret_timer: usize = 0,
    autoscroll_timer: usize = 0,
    // Find (Ctrl+F): every match highlighted, the current one brighter.
    find_open: bool = false,
    find_query: [256]u16 = undefined,
    find_len: usize = 0,
    matches: std.ArrayList(dm.Span) = .empty,
    match_current: ?usize = null,
    /// The find strip's height over the top of the document (matches scroll clear of it).
    find_cover: f32 = 0,
    /// Dragging a wide block's sideways scroll bar.
    hdrag: ?struct { block: usize, x0: f32, sx0: f32, ratio: f32 } = null,

    /// A document was loaded or reloaded, or its layout changed (title, contents, warnings).
    on_change: lt.Callback(*DocView) = .none,
    /// About to resolve stylesheets, links and macros for `docPath()` (so the app can update the root).
    on_before_load: lt.Callback(*DocView) = .none,
    /// The scroll position changed (the contents' current section).
    on_scroll: lt.Callback(*DocView) = .none,
    /// The first frame was drawn (startup timing).
    on_first_paint: lt.Callback(*DocView) = .none,
    /// The link under the pointer changed (`hoverText` says where it goes).
    on_hover: lt.Callback(*DocView) = .none,
    /// A link or the contents jumped to block `jumped_block` (the contents pin it).
    on_jump: lt.Callback(*DocView) = .none,
    /// The back/forward history changed (toolbar buttons).
    on_history: lt.Callback(*DocView) = .none,
    /// A short message for the status bar (`notice`).
    on_notice: lt.Callback(*DocView) = .none,
    /// The matches changed ("i of N").
    on_find: lt.Callback(*DocView) = .none,
    jumped_block: u32 = 0,
    notice: []const u8 = "",
    /// The warnings changed (`persistWarning`, the document's own warnings).
    on_warnings: lt.Callback(*DocView) = .none,
    /// A link to a local folder was followed (`open_folder`, valid during the call).
    on_open_folder: lt.Callback(*DocView) = .none,
    open_folder: []const u8 = "",

    const vtable: lt.core.VTable = .{
        .destroy = destroy,
        .measure = measure,
        .arrange = arrange,
        .paint = paint,
        .event = event,
        .describe = describe,
    };

    pub fn create(platform: *lt.Platform, io: std.Io, dark: bool) !*DocView {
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
        self.pill_fmt = dw.?.createTextFormat(theme.body_font, d2d.FONT_WEIGHT_NORMAL, d2d.FONT_STYLE_NORMAL, 12.5);
        if (self.pill_fmt) |pf| pf.setWrapping(d2d.WORD_WRAPPING_NO_WRAP);
        self.lb.init(dw.?);
        math.setup(dw.?, self.res.mono); // qwire math starts on the first formula
        self.doc_style.reset(dark);
        self.res.setStyle(self.doc_style.computed);
        self.imgs.setTheme(dark, self.palette().get(.text));
        self.imgs.start(io, .{ .ctx = self, .func = notifyImage });
        instance = self;
        return self;
    }

    pub fn widget(self: *DocView) *lt.Widget {
        return &self.base;
    }

    fn destroy(wd: *lt.Widget) void {
        const self = wd.as(DocView);
        if (instance == self) instance = null;
        self.lb.deinit();
        self.lb_items.deinit(gpa);
        self.v.release();
        self.v.arena.deinit();
        if (self.doc) |d| d.deinit();
        self.imgs.deinit();
        self.warns.deinit();
        self.res.releaseBrushes();
        self.res.releaseFormats();
        d2d.release(self.res.dw);
        self.doc_style.deinit();
        self.clearWatched();
        self.watched.deinit(gpa);
        if (self.pill) |pl| d2d.release(pl);
        if (self.pill_fmt) |f| d2d.release(f);
        for (self.back.items) |e| gpa.free(e.path);
        for (self.forward.items) |e| gpa.free(e.path);
        self.back.deinit(gpa);
        self.forward.deinit(gpa);
        self.matches.deinit(gpa);
        gpa.destroy(self);
    }

    fn pickMono(dw: *d2d.DWriteFactory) [*:0]const u16 {
        for (theme.mono_fonts) |name| if (dw.hasFamily(name)) return name;
        return theme.mono_fonts[theme.mono_fonts.len - 1];
    }

    pub fn palette(self: *const DocView) *const theme.Palette {
        return &self.doc_style.computed.palette;
    }

    /// The document's UTF-8 path (empty when none is open).
    pub fn docPath(self: *const DocView) []const u8 {
        return self.path[0..self.path_len];
    }

    pub fn setRoot(self: *DocView, root: []const u8) void {
        const n = @min(root.len, self.root.len);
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

    /// Block `i`'s top in document coordinates, or null before the layout.
    pub fn blockTop(self: *const DocView, i: usize) ?f32 {
        if (!self.laidOut() or i >= self.v.items.len) return null;
        return self.v.items[i].y;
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
        if (self.lb.open) {
            const lk = self.imgs.look(self.lb.img);
            self.lb.onResize(content.w, content.h, lk.w, lk.h);
        }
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
        var anchored: ?usize = null;
        if (self.anchor_len > 0) {
            anchored = d.findHeading(self.anchor[0..self.anchor_len]);
            if (anchored) |i| self.scroll = self.v.items[i].y - theme.margin / 2;
            self.anchor_len = 0;
        }
        self.clampScroll();
        self.syncView();
        if (anchored) |i| {
            self.jumped_block = @intCast(i);
            self.on_jump.call(self);
        }
        if (self.find_open) {
            self.refreshMatches();
            self.on_find.call(self);
        }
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
        self.setHoverLink(null);
        self.on_scroll.call(self);
    }

    pub fn scrollBy(self: *DocView, dy: f32) void {
        self.scrollTo(self.scroll + dy);
    }

    /// Jumps to block `i` (a heading), remembering where the view was.
    pub fn jumpToBlock(self: *DocView, i: u32) void {
        if (!self.laidOut()) self.relayout();
        if (i >= self.v.items.len) return;
        self.pushHistory();
        self.scrollTo(self.v.items[i].y - theme.margin / 2);
        self.jumped_block = i;
        self.on_jump.call(self);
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

    /// Reads, parses and shows `path` (UTF-8). `keep_scroll`: a reload (live reload, F5, another
    /// mode), keeping the place.
    pub fn loadFile(self: *DocView, path: []const u8, keep_scroll: bool) bool {
        if (path.len > self.path.len) return false;
        // Copy locally in case `path` aliases `self.path` (e.g. reload()).
        var path_copy: [4096]u8 = undefined;
        @memcpy(path_copy[0..path.len], path);
        const file_path = path_copy[0..path.len];

        var file_is_utf16 = false;
        const src = util.readFileUtf8(gpa, file_path, &file_is_utf16) orelse {
            self.error_msg = "Could not read the file.";
            self.base.invalidate();
            return false;
        };
        defer gpa.free(src);
        const stats = tasks.readFileStats(file_path);

        const t0 = util.qpc();
        const dialect = self.dialect_override orelse dm.Dialect.detect(src);
        const FolderCheck = struct {
            doc_path: []const u8,
            fn isFolder(ctx: *const anyopaque, target: []const u8) bool {
                const fc: *const @This() = @ptrCast(@alignCast(ctx));
                var full: [4096]u8 = undefined;
                const resolved = resolveLocalFrom(fc.doc_path, .{ .target = target }, null, &full) orelse return false;
                return util.isFolder(resolved);
            }
        };
        const fc: FolderCheck = .{ .doc_path = file_path };
        const d = dm.parseWith(gpa, src, dialect, .{
            .is_folder = .{ .ctx = &fc, .isFolder = FolderCheck.isFolder },
        }) catch {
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
        @memcpy(self.path[0..file_path.len], file_path);
        self.path_len = file_path.len;
        self.file_time = if (stats) |st| st.mtime else util.lastWriteTime(file_path);
        self.file_size = if (stats) |st| st.size else src.len;
        self.file_utf16 = file_is_utf16;
        self.on_before_load.call(self);
        self.clearWatched();
        self.loadStylesheets(d);
        self.checkLinks(d);
        self.imgs.sync(d, resolveImage);
        self.loadMathMacros(d);
        if (!keep_scroll) {
            self.scroll = 0;
            self.anchor_len = 0;
        }
        self.laid_w = -1;
        self.hdrag = null;
        self.selecting = false;
        self.stopAutoscroll();
        self.down_link = null;
        self.down_checkbox = null;
        self.v.checkbox_hover = null;
        if (keep_scroll) self.syncLightbox() else self.closeLightbox();
        self.undo.clear();
        self.persist_warn_len = 0;
        self.setHoverLink(null);
        self.sel_a = 0;
        self.sel_b = 0;
        self.caret_x = null;
        self.expand_hist.clear();
        if (self.find_open) {
            self.refreshMatches();
            self.on_find.call(self);
        } else {
            self.matches.clearRetainingCapacity();
            self.match_current = null;
        }
        if (self.caret_browsing) {
            const p = if (keep_scroll) d.clampNavPos(self.caret_pos) else d.firstNavPos();
            if (p) |pos| {
                self.caret_pos = pos;
                self.caret_active = true;
            } else self.caret_active = false;
        } else {
            self.hideCaret();
        }
        self.base.invalidate();
        self.refreshWarnings();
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
        self.anchor_len = 0;
        self.clearWatched();
        self.laid_w = -1;
        self.hdrag = null;
        self.selecting = false;
        self.stopAutoscroll();
        self.down_link = null;
        self.down_checkbox = null;
        self.v.checkbox_hover = null;
        self.hover_text = false;
        self.closeLightbox();
        self.matches.clearRetainingCapacity();
        self.match_current = null;
        self.closeFind();
        self.undo.clear();
        self.sel_a = 0;
        self.sel_b = 0;
        self.caret_x = null;
        self.expand_hist.clear();
        self.hideCaret();
        self.setHoverLink(null);
        self.syncBar();
        self.base.invalidate();
        self.persist_warn_len = 0;
        self.bad_utf8 = null;
        self.refreshWarnings();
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

    fn watch(self: *DocView, path: []const u8) void {
        const dup = gpa.dupe(u8, path) catch return;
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
        const t = util.lastWriteTime(self.docPath());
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

        if (self.findProjectFile("\\rubrikator.css")) |proj| {
            defer gpa.free(proj);
            _ = self.addSheet(&sheets, &path_bufs, "rubrikator.css", proj);
        }
        for (d.meta.css) |rel| {
            var buf: [4096]u8 = undefined;
            const resolved = self.resolveLocal(.{ .target = rel }, &buf) orelse {
                missing.append(gpa, rel) catch {};
                continue;
            };
            if (!self.addSheet(&sheets, &path_bufs, rel, resolved)) missing.append(gpa, rel) catch {};
        }
        self.doc_style.load(sheets.items, missing.items, self.dark);
        self.applyStyle();
    }

    fn addSheet(self: *DocView, sheets: *std.ArrayList(stylem.SourceSheet), path_bufs: *std.ArrayList([]u8), name: []const u8, path: []const u8) bool {
        const bytes = util.readFileUtf8(gpa, path, null) orelse return false;
        self.watch(path);
        const dup_opt: ?[]u8 = gpa.dupe(u8, path) catch null;
        const owned_path: []const u8 = if (dup_opt) |dup| blk: {
            path_bufs.append(gpa, dup) catch {
                gpa.free(dup);
                break :blk "";
            };
            break :blk dup;
        } else "";
        sheets.append(gpa, .{ .name = name, .path = owned_path, .bytes = bytes }) catch gpa.free(bytes);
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

        if (self.findProjectFile("\\macros.tex")) |proj| {
            defer gpa.free(proj);
            _ = self.addMacros(&sources, &owned, "macros.tex", proj);
        }
        for (d.meta.macros) |rel| {
            var buf: [4096]u8 = undefined;
            const resolved = self.resolveLocal(.{ .target = rel }, &buf) orelse {
                missing.append(gpa, rel) catch {};
                continue;
            };
            if (!self.addMacros(&sources, &owned, rel, resolved)) missing.append(gpa, rel) catch {};
        }
        if (d.meta.header_includes.len > 0) {
            sources.append(gpa, .{
                .name = "header-includes",
                .path = self.docPath(),
                .bytes = d.meta.header_includes,
                .line_numbers = d.meta.header_includes_lines,
            }) catch {};
        }
        math.setDocumentConfig(d.meta.math_font orelse self.doc_style.computed.math_font, sources.items, missing.items);
    }

    fn addMacros(self: *DocView, sources: *std.ArrayList(math.MacroSource), owned: *std.ArrayList([]u8), name: []const u8, path: []const u8) bool {
        const bytes = util.readFileUtf8(gpa, path, null) orelse return false;
        self.watch(path);
        owned.append(gpa, bytes) catch {
            gpa.free(bytes);
            return false;
        };
        const dup_opt: ?[]u8 = gpa.dupe(u8, path) catch null;
        const owned_path: []const u8 = if (dup_opt) |dup| blk: {
            owned.append(gpa, dup) catch {
                gpa.free(dup);
                break :blk "";
            };
            break :blk dup;
        } else "";
        sources.append(gpa, .{ .name = name, .path = owned_path, .bytes = bytes }) catch {};
        return true;
    }

    /// The nearest file `suffix` ("\\name") from the document's folder up to the Files root
    /// (owned UTF-8), if there is one.
    fn findProjectFile(self: *const DocView, suffix: []const u8) ?[]u8 {
        const doc_path = self.docPath();
        var dir_end = std.mem.lastIndexOfScalar(u8, doc_path, '\\') orelse return null;
        const root = self.root[0..self.root_len];
        const stop_len: usize = if (root.len > 0 and util.isUnder(doc_path[0..dir_end], root)) root.len else dir_end;
        var cand: [4096]u8 = undefined;
        while (true) {
            if (dir_end + suffix.len <= cand.len) {
                @memcpy(cand[0..dir_end], doc_path[0..dir_end]);
                @memcpy(cand[dir_end..][0..suffix.len], suffix);
                const p = cand[0 .. dir_end + suffix.len];
                if (util.exists(p) and !util.isFolder(p)) {
                    return gpa.dupe(u8, p) catch null;
                }
            }
            if (dir_end <= stop_len) break;
            dir_end = std.mem.lastIndexOfScalar(u8, doc_path[0..dir_end], '\\') orelse break;
        }
        return null;
    }

    /// The absolute UTF-8 path of a local link target, relative to the document.
    pub fn resolveLocal(self: *const DocView, link: dm.Link, full: []u8) ?[]const u8 {
        return resolveLocalFrom(self.docPath(), link, self.find_by_name, full);
    }

    /// Resolves a local link target relative to `doc_path` (UTF-8, with optional wiki-link lookup).
    pub fn resolveLocalFrom(doc_path: []const u8, link: dm.Link, find_by_name: ?FindByName, full: []u8) ?[]const u8 {
        const target = link.target;
        const rel_enc = target[0 .. std.mem.indexOfAny(u8, target, "#?") orelse target.len];
        if (rel_enc.len == 0) return null;
        var rel_buf: [2048]u8 = undefined;
        const rel = util.percentDecode(rel_enc, &rel_buf);

        var joined: [4096]u8 = undefined;
        var n: usize = 0;
        const absolute = rel.len >= 2 and rel[1] == ':';
        if (!absolute) {
            const slash = std.mem.lastIndexOfScalar(u8, doc_path, '\\') orelse return null;
            if (slash + 1 >= joined.len) return null;
            @memcpy(joined[0 .. slash + 1], doc_path[0 .. slash + 1]);
            n = slash + 1;
        }
        const trimmed = std.mem.trimStart(u8, rel, "/");
        if (n + trimmed.len + 4 > joined.len) return null;
        for (trimmed) |c| {
            joined[n] = if (c == '/') '\\' else c;
            n += 1;
        }
        if (link.wiki and std.mem.indexOfScalar(u8, trimmed, '.') == null) {
            @memcpy(joined[n..][0..3], ".md");
            n += 3;
        }
        const resolved = util.fullPath(joined[0..n], full) orelse return null;
        // A wiki link that isn't next to the document: a file of that name anywhere under the
        // opened folder (like Obsidian's vault).
        if (link.wiki and !util.exists(resolved)) if (find_by_name) |f| {
            const name_start = (std.mem.lastIndexOfScalar(u8, resolved, '\\') orelse 0) + 1;
            var name: [512]u8 = undefined;
            const nl = @min(resolved.len - name_start, name.len);
            @memcpy(name[0..nl], resolved[name_start..][0..nl]);
            var found_buf: [4096]u8 = undefined;
            if (f.func(f.ctx, name[0..nl], &found_buf)) |found| {
                if (found.len <= full.len) {
                    @memcpy(full[0..found.len], found);
                    return full[0..found.len];
                }
            }
        };
        return resolved;
    }

    fn resolveImage(src: []const u8, buf: []u8) ?[]const u8 {
        const self = instance orelse return null;
        return self.resolveLocal(.{ .target = src }, buf);
    }

    // ------------------------------------------------------------ links

    /// Marks links whose local file or heading doesn't exist.
    fn checkLinks(self: *const DocView, d: *dm.Doc) void {
        for (d.links.items) |*l| {
            l.broken = switch (l.kind) {
                .external => false,
                .footnote => findFootnote(d, l.target) == null,
                .anchor => l.target.len > 1 and d.findHeading(l.target[1..]) == null,
                .folder => blk: {
                    var full: [4096]u8 = undefined;
                    const path = self.resolveLocal(l.*, &full) orelse break :blk true;
                    break :blk !util.isFolder(path);
                },
                .markdown, .file => blk: {
                    var full: [4096]u8 = undefined;
                    const path = self.resolveLocal(l.*, &full) orelse break :blk true;
                    break :blk !util.exists(path);
                },
            };
        }
    }

    /// The footnote a "#fn-label" or "#fnref-label" link points at.
    fn findFootnote(d: *const dm.Doc, target: []const u8) ?dm.Footnote {
        const label = if (std.mem.startsWith(u8, target, "#fn-")) target[4..] else if (std.mem.startsWith(u8, target, "#fnref-")) target[7..] else return null;
        for (d.footnotes.items) |f| if (std.mem.eql(u8, f.label, label)) return f;
        return null;
    }

    fn fragmentOf(target: []const u8) []const u8 {
        const hash = std.mem.indexOfScalar(u8, target, '#') orelse return "";
        return target[hash + 1 ..];
    }

    fn isWebScheme(target: []const u8) bool {
        const scheme = dm.schemeOf(target) orelse return false;
        return std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "https") or std.ascii.eqlIgnoreCase(scheme, "mailto");
    }

    /// The link at a point in the control (local coordinates).
    fn linkAtPoint(self: *const DocView, p: lt.gfx.Point) ?u32 {
        const d = self.doc orelse return null;
        if (!self.laidOut() or !self.inContent(p)) return null;
        const r = self.base.contentRect();
        return self.v.linkAt(d, &self.imgs, p.x - r.x, p.y - r.y + self.scroll);
    }

    /// Clicking the link does something (it isn't broken, and goes somewhere rubrikator can open).
    fn linkWillNavigate(self: *const DocView, maybe_link: ?u32) bool {
        const idx = maybe_link orelse return false;
        const d = self.doc orelse return false;
        if (idx >= d.links.items.len) return false;
        const link = d.links.items[idx];
        if (link.broken) return false;
        return switch (link.kind) {
            .anchor => true,
            .footnote => findFootnote(d, link.target) != null,
            .external => isWebScheme(link.target),
            .markdown, .folder, .file => true,
        };
    }

    pub fn followLink(self: *DocView, index: u32) void {
        const d = self.doc orelse return;
        const link = d.links.items[index];
        if (link.broken) return; // the status bar says why
        switch (link.kind) {
            .anchor => {
                const frag = link.target[@min(1, link.target.len)..];
                if (frag.len == 0) {
                    self.pushHistory();
                    self.scrollTo(0);
                } else if (d.findHeading(frag)) |i| self.jumpToBlock(@intCast(i));
            },
            .footnote => {
                const note = findFootnote(d, link.target) orelse return;
                if (std.mem.startsWith(u8, link.target, "#fn-")) {
                    self.jumpToBlock(note.block);
                } else if (blk: {
                    self.v.ensurePos(&self.res, d, &self.imgs, note.ref_pos);
                    break :blk self.v.rangeTop(d, .{ .start = note.ref_pos, .len = 1 });
                }) |r| {
                    self.pushHistory(); // back to the reference
                    self.scrollTo(r.y - self.viewH() / 3);
                }
            },
            .external => if (isWebScheme(link.target)) {
                shellOpen(link.target);
            },
            .folder => {
                var full: [4096]u8 = undefined;
                const path = self.resolveLocal(link, &full) orelse return;
                // Copy the #fragment before on_open_folder frees the document that owns it.
                var frag_buf: [256]u8 = undefined;
                const raw_frag = fragmentOf(link.target);
                const frag_len = @min(raw_frag.len, frag_buf.len);
                @memcpy(frag_buf[0..frag_len], raw_frag[0..frag_len]);
                self.pushHistory();
                self.open_folder = path;
                defer self.open_folder = "";
                self.on_open_folder.call(self);
                if (self.doc != null and frag_len > 0) self.setAnchor(frag_buf[0..frag_len]);
            },
            .markdown, .file => {
                var full: [4096]u8 = undefined;
                const path = self.resolveLocal(link, &full) orelse return;
                if (link.kind == .markdown) {
                    // Copy the #fragment before loadFile frees the document that owns it.
                    var frag_buf: [256]u8 = undefined;
                    const raw_frag = fragmentOf(link.target);
                    const frag_len = @min(raw_frag.len, frag_buf.len);
                    @memcpy(frag_buf[0..frag_len], raw_frag[0..frag_len]);
                    self.pushHistory();
                    if (self.loadFile(path, false)) self.setAnchor(frag_buf[0..frag_len]);
                } else if (isRisky(path)) {
                    const owner = if (self.base.ui) |ui| ui.window else null;
                    if (self.platform.messageBox(owner, .{ .title = "rubrikator", .text = "This link points to a program or script. Run it?", .buttons = .yes_no, .icon = .warning }) == .yes)
                        shellOpen(path);
                } else {
                    shellOpen(path);
                }
            },
        }
    }

    pub fn setAnchor(self: *DocView, fragment: []const u8) void {
        const n = @min(fragment.len, self.anchor.len);
        @memcpy(self.anchor[0..n], fragment[0..n]);
        self.anchor_len = n;
        self.laid_w = -1; // apply it in the next layout
        self.base.invalidate();
    }

    fn shellOpen(target: []const u8) void {
        var wp = util.WidePath.init(gpa, target) catch return;
        defer wp.deinit(gpa);
        _ = w.ShellExecuteW(null, L("open"), wp.slice(), null, null, w.SW_SHOWNORMAL);
    }

    fn isRisky(path: []const u8) bool {
        return extIn(path, &.{ ".exe", ".com", ".bat", ".cmd", ".ps1", ".vbs", ".vbe", ".js", ".jse", ".wsf", ".wsh", ".msi", ".msp", ".scr", ".lnk", ".hta", ".cpl", ".reg", ".pif", ".jar", ".appref-ms", ".url" });
    }

    pub fn extIn(path: []const u8, comptime list: []const []const u8) bool {
        const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return false;
        const slash = std.mem.lastIndexOfScalar(u8, path, '\\') orelse 0;
        if (dot < slash) return false;
        const ext = path[dot..];
        inline for (list) |e| {
            if (std.ascii.eqlIgnoreCase(ext, e)) return true;
        }
        return false;
    }

    fn setHoverLink(self: *DocView, link: ?u32) void {
        if (link == self.hover_link) return;
        self.hover_link = link;
        if (self.pill) |pl| d2d.release(pl);
        self.pill = null;
        if (link) |i| if (self.doc) |d| {
            const l = d.links.items[i];
            if (l.kind == .footnote and !l.broken) self.pill = self.footnotePill(l);
        };
        self.base.invalidate();
        self.updateCursor();
        self.on_hover.call(self);
    }

    /// Where the link under the pointer goes ("" when there is none), for the status bar.
    pub fn hoverText(self: *const DocView, buf: []u8) []const u8 {
        const i = self.hover_link orelse return "";
        const d = self.doc orelse return "";
        const link = d.links.items[i];
        const note: []const u8 = if (link.broken) switch (link.kind) {
            .anchor => "  \u{2014}  heading not found",
            .footnote => "  \u{2014}  footnote not found",
            .folder => "  \u{2014}  folder not found",
            else => "  \u{2014}  file not found",
        } else switch (link.kind) {
            .file => "  \u{2014}  opens in its default app",
            .footnote => if (std.mem.startsWith(u8, link.target, "#fnref-")) "  \u{2014}  back to the reference" else "",
            else => "",
        };
        const t = link.target[0..@min(link.target.len, 900)];
        return std.fmt.bufPrint(buf, "{s}{s}", .{ t, note }) catch t;
    }

    /// A footnote reference's preview: the note's first paragraph.
    fn footnotePill(self: *DocView, link: dm.Link) ?*d2d.TextLayout {
        const d = self.doc orelse return null;
        const f = self.pill_fmt orelse return null;
        if (std.mem.startsWith(u8, link.target, "#fnref-")) return null;
        const note = findFootnote(d, link.target) orelse return null;
        if (note.block >= d.blocks.items.len) return null;
        const max = 240;
        var buf: [max + 16]u16 = undefined;
        var n: usize = 0;
        var num: [12]u8 = undefined;
        const idx = for (d.footnotes.items, 1..) |x, k| {
            if (std.mem.eql(u8, x.label, note.label)) break k;
        } else 0;
        for (std.fmt.bufPrint(&num, "{d}.  ", .{idx}) catch "") |c| {
            buf[n] = c;
            n += 1;
        }
        // The note's first paragraph, without its back link; "…" if there is more.
        var tbuf: [max]u16 = undefined;
        var text = std.mem.trim(u16, d.plainText(d.blocks.items[note.block], &tbuf), &.{ ' ', 0x2028 });
        const more = text.len == tbuf.len or (note.block + 1 < d.blocks.items.len and blk: {
            const next = d.blocks.items[note.block + 1];
            break :blk next.kind != .hr and !next.first_in_item;
        });
        if (std.mem.endsWith(u16, text, &.{0x21A9})) text = std.mem.trimEnd(u16, text[0 .. text.len - 1], &.{' '});
        const take = @min(text.len, max - n - 1);
        for (text[0..take]) |c| {
            buf[n] = if (c == 0x2028) ' ' else c;
            n += 1;
        }
        if (more or take < text.len) {
            buf[n] = 0x2026;
            n += 1;
        }
        const lay = self.res.dw.createTextLayout(buf[0..n], f, @max(120, @min(560, self.viewW() - 44))) orelse return null;
        lay.setWrapping(d2d.WORD_WRAPPING_WRAP);
        return lay;
    }

    fn paintPill(self: *DocView, rt: *d2d.RenderTarget, area: lt.gfx.Rect) void {
        const lay = self.pill orelse return;
        const m = lay.metrics();
        const pad_x: f32 = 10;
        const pad_y: f32 = 4;
        const pw = @min(m.width + 2 * pad_x, @max(80, area.w - 24));
        const ph = m.height + 2 * pad_y;
        var x: f32 = area.x + 8;
        const y = area.bottom() - ph - 8;
        if (self.mouse.y > y - 16 and self.mouse.x < x + pw + 16) x = @max(area.x + 8, area.right() - pw - 8 - 18);
        const r: d2d.RectF = .{ .left = x, .top = y, .right = x + pw, .bottom = y + ph };
        rt.fillRoundedRect(r, 4, self.res.brush(.code_bg));
        rt.drawRoundedRect(r, 4, self.res.brush(.rule), 1);
        rt.pushClip(.{ .left = x + pad_x, .top = y, .right = x + pw - pad_x, .bottom = y + ph });
        rt.drawText(x + pad_x, y + pad_y, lay, self.res.brush(.muted));
        rt.popClip();
    }

    // ------------------------------------------------------------ selection and caret

    const caret_idle_ms: u32 = 8000;

    fn posAtPoint(self: *const DocView, p: lt.gfx.Point) u32 {
        const d = self.doc orelse return 0;
        const r = self.base.contentRect();
        return self.v.posAt(d, p.x - r.x, p.y - r.y + self.scroll);
    }

    pub fn hasSelection(self: *const DocView) bool {
        return self.sel_a != self.sel_b;
    }

    fn hasCaretOrSelection(self: *const DocView) bool {
        return self.caret_active or self.sel_a != self.sel_b;
    }

    fn setSelection(self: *DocView, a: u32, b: u32) void {
        self.sel_a = a;
        self.sel_b = b;
        self.base.invalidate();
    }

    /// The caret follows the selection's end in caret browsing; otherwise a selection hides it.
    fn caretFollowsSelection(self: *DocView) void {
        if (self.caret_browsing) {
            self.caret_pos = self.sel_b;
            self.caret_active = true;
        } else {
            self.hideCaret();
        }
    }

    fn resetCaretIdleTimer(self: *DocView) void {
        if (!self.caret_active or self.caret_browsing) return;
        const ui = self.base.ui orelse return;
        if (self.caret_timer != 0) ui.stopTimer(self.caret_timer);
        self.caret_timer = ui.startTimer(&self.base, caret_idle_ms);
    }

    fn stopCaretTimer(self: *DocView) void {
        if (self.caret_timer == 0) return;
        if (self.base.ui) |ui| ui.stopTimer(self.caret_timer);
        self.caret_timer = 0;
    }

    fn placeCaret(self: *DocView, pos: u32) void {
        self.caret_active = true;
        self.caret_pos = pos;
        self.caret_x = null;
        self.resetCaretIdleTimer();
        self.base.invalidate();
    }

    fn hideCaret(self: *DocView) void {
        self.stopCaretTimer();
        if (!self.caret_active and self.caret_x == null) return;
        self.caret_active = false;
        self.caret_x = null;
        self.base.invalidate();
    }

    fn isPosInView(self: *const DocView, pos: u32) bool {
        const d = self.doc orelse return false;
        const cr = self.v.caretRect(d, pos) orelse return false;
        return cr.y + cr.h > self.scroll and cr.y < self.scroll + self.viewH();
    }

    /// F7: a caret that stays, moved with the keyboard to select text.
    pub fn toggleCaretBrowsing(self: *DocView) void {
        if (self.caret_browsing) {
            self.caret_browsing = false;
            self.hideCaret();
            return;
        }
        const d = self.doc orelse return;
        if (!self.laidOut()) self.relayout();
        self.caret_browsing = true;
        self.stopCaretTimer();
        self.caret_x = null;
        defer self.base.invalidate();
        if (self.caret_active and self.isPosInView(self.caret_pos)) return;
        if (self.sel_a != self.sel_b and (self.isPosInView(self.sel_b) or self.isPosInView(self.sel_a))) {
            self.caret_active = true;
            self.caret_pos = self.sel_b;
            return;
        }
        const pos = self.v.firstVisibleLineStart(&self.res, d, &self.imgs, self.scroll, self.scroll + self.viewH()) orelse d.firstNavPos() orelse {
            self.caret_browsing = false;
            return;
        };
        self.caret_active = true;
        self.caret_pos = pos;
        self.sel_a = pos;
        self.sel_b = pos;
        self.expand_hist.clear();
        if (!self.isPosInView(pos)) self.revealCaret(pos);
    }

    fn revealCaret(self: *DocView, pos: u32) void {
        const d = self.doc orelse return;
        self.v.ensurePos(&self.res, d, &self.imgs, pos);
        _ = self.v.revealCaretX(d, pos);
        const cr = self.v.caretRect(d, pos) orelse return;
        const pad: f32 = 8;
        const top_pad = pad + self.v.stickyInset(d, pos); // not under a table's sticky header
        if (cr.y < self.scroll + top_pad) {
            self.scrollTo(cr.y - top_pad);
        } else if (cr.y + cr.h > self.scroll + self.viewH() - pad) {
            self.scrollTo(cr.y + cr.h - self.viewH() + pad);
        }
    }

    fn revealSelectionRange(self: *DocView, sp: dm.Span) void {
        const d = self.doc orelse return;
        if (sp.len == 0) return self.revealCaret(sp.start);
        const rect = self.v.rangeSpanRect(&self.res, d, &self.imgs, sp) orelse return;
        const top = self.scroll;
        const bot = self.scroll + self.viewH();
        const avail_h = @max(1, bot - top);
        const pad: f32 = 12;
        if (rect.bot <= top or rect.top >= bot) {
            self.scrollTo(rect.top - @min(48, avail_h / 4));
        } else if (rect.bot - rect.top <= avail_h - 2 * pad) {
            if (rect.top < top + pad) {
                self.scrollTo(rect.top - pad);
            } else if (rect.bot > bot - pad) {
                self.scrollTo(rect.bot - self.viewH() + pad);
            }
        }
    }

    const CaretMove = enum { char_left, char_right, word_left, word_right, line_up, line_down, line_home, line_end, doc_start, doc_end };

    fn moveCaret(self: *DocView, move: CaretMove, extend_sel: bool) void {
        const d = self.doc orelse return;
        if (!self.laidOut()) self.relayout();
        const raw_cur = if (self.sel_a != self.sel_b) self.sel_b else if (self.caret_active) self.caret_pos else return;
        const cur = d.clampNavPos(raw_cur) orelse return;
        self.expand_hist.clear();
        var new_pos: u32 = cur;
        if (!extend_sel and self.sel_a != self.sel_b and (move == .char_left or move == .char_right)) {
            self.caret_x = null;
            const target = if (move == .char_left) @min(self.sel_a, self.sel_b) else @max(self.sel_a, self.sel_b);
            new_pos = d.clampNavPos(target) orelse cur;
        } else {
            if (move != .line_up and move != .line_down) self.caret_x = null;
            new_pos = switch (move) {
                .line_up, .line_down => blk: {
                    if (self.caret_x == null) {
                        self.v.ensurePos(&self.res, d, &self.imgs, cur);
                        self.caret_x = if (self.v.caretRect(d, cur)) |cr| cr.x else 0;
                    }
                    break :blk self.v.moveLine(&self.res, d, &self.imgs, cur, if (move == .line_up) .up else .down, self.caret_x.?);
                },
                .char_left => d.stepLeft(cur),
                .char_right => d.stepRight(cur),
                .word_left => d.stepWordLeft(cur),
                .word_right => d.stepWordRight(cur),
                .line_home => self.v.lineEdge(&self.res, d, &self.imgs, cur, .home),
                .line_end => self.v.lineEdge(&self.res, d, &self.imgs, cur, .end),
                .doc_start => d.firstNavPos() orelse 0,
                .doc_end => d.lastNavPos() orelse 0,
            };
        }
        if (extend_sel) {
            self.sel_a = if (self.sel_a != self.sel_b) self.sel_a else cur;
            self.sel_b = new_pos;
        } else {
            self.sel_a = new_pos;
            self.sel_b = new_pos;
        }
        self.caret_active = true;
        self.caret_pos = new_pos;
        self.resetCaretIdleTimer();
        switch (move) {
            .doc_start => self.scrollTo(0),
            .doc_end => self.scrollTo(self.maxScroll()),
            else => self.revealCaret(new_pos),
        }
        self.base.invalidate();
    }

    /// Ctrl+W: the next larger unit around the selection (word, sentence, paragraph, ...).
    pub fn expandSelection(self: *DocView) void {
        const d = self.doc orelse return;
        if (!self.laidOut()) self.relayout();
        const cur: dm.SelRange = if (self.sel_a != self.sel_b)
            .{ .a = self.sel_a, .b = self.sel_b, .caret = self.caret_active }
        else if (self.caret_active)
            .{ .a = self.caret_pos, .b = self.caret_pos, .caret = true }
        else if (self.mouse_inside) blk: {
            const pos = self.textPosAtPoint(self.mouse) orelse return;
            break :blk .{ .a = pos, .b = pos, .caret = false };
        } else return;
        const next = d.expandSelection(cur.lo(), cur.hi()) orelse return;
        self.expand_hist.push(cur);
        self.sel_a = next.start;
        self.sel_b = next.start + next.len;
        self.caret_x = null;
        if (self.caret_browsing or self.caret_active) {
            self.caret_active = true;
            self.caret_pos = self.sel_b;
            self.resetCaretIdleTimer();
        }
        self.revealSelectionRange(next);
        self.base.invalidate();
    }

    /// Ctrl+Shift+W: back to what Ctrl+W expanded from.
    pub fn shrinkSelection(self: *DocView) void {
        if (self.doc == null) return;
        const prev = self.expand_hist.pop() orelse return;
        if (!self.laidOut()) self.relayout();
        self.sel_a = prev.a;
        self.sel_b = prev.b;
        self.caret_x = null;
        if (self.caret_browsing or prev.caret) {
            self.caret_active = true;
            self.caret_pos = prev.b;
            self.resetCaretIdleTimer();
        } else {
            self.hideCaret();
        }
        if (prev.lo() < prev.hi()) {
            self.revealSelectionRange(.{ .start = prev.lo(), .len = prev.hi() - prev.lo() });
        } else if (self.caret_active) {
            self.revealCaret(self.caret_pos);
        }
        self.base.invalidate();
    }

    pub fn selectAll(self: *DocView) void {
        const d = self.doc orelse return;
        self.expand_hist.clear();
        self.caret_x = null;
        self.setSelection(0, @intCast(d.text.items.len));
        if (self.caret_browsing) {
            self.caret_pos = @intCast(d.text.items.len);
            self.caret_active = true;
        }
    }

    /// Esc: clears the selection, then the caret. Returns false when there was neither.
    pub fn escape(self: *DocView) bool {
        if (self.sel_a != self.sel_b) {
            self.expand_hist.clear();
            self.caret_x = null;
            if (self.caret_browsing) {
                self.setSelection(self.caret_pos, self.caret_pos);
            } else {
                self.setSelection(0, 0);
                self.hideCaret();
            }
            return true;
        }
        if (self.caret_active or self.caret_browsing) {
            self.expand_hist.clear();
            self.caret_browsing = false;
            self.hideCaret();
            return true;
        }
        return false;
    }

    /// The selected text (tables tab-separated, formulas as LaTeX) as UTF-8 (owned), or null.
    pub fn selectedText(self: *const DocView, alloc: std.mem.Allocator) ?[]u8 {
        const d = self.doc orelse return null;
        const a = @min(self.sel_a, self.sel_b);
        const b = @max(self.sel_a, self.sel_b);
        if (a == b) return null;
        var text: std.ArrayList(u16) = .empty;
        defer text.deinit(alloc);
        d.copyText(alloc, a, b, &text) catch return null;
        return std.unicode.utf16LeToUtf8Alloc(alloc, text.items) catch null;
    }

    /// Ctrl+C: copies the selection. Returns whether there was one.
    pub fn copySelection(self: *DocView) bool {
        const t = self.selectedText(gpa) orelse return false;
        defer gpa.free(t);
        self.resetCaretIdleTimer();
        self.platform.setClipboardText(t) catch return false;
        return true;
    }

    fn extendSelectionTo(self: *DocView, p: lt.gfx.Point) void {
        const r = self.base.contentRect();
        const pos = self.posAtPoint(.{ .x = p.x, .y = std.math.clamp(p.y, r.y, r.bottom() - 1) });
        if (pos != self.sel_b) self.setSelection(self.sel_a, pos);
    }

    fn autoScroll(self: *DocView) void {
        if (!self.selecting) return self.stopAutoscroll();
        const r = self.base.contentRect();
        const dy = if (self.mouse.y < r.y) self.mouse.y - r.y else if (self.mouse.y > r.bottom()) self.mouse.y - r.bottom() else 0;
        if (dy == 0) return;
        self.scrollTo(self.scroll + std.math.clamp(dy, -80, 80));
        self.extendSelectionTo(self.mouse);
    }

    fn stopAutoscroll(self: *DocView) void {
        if (self.autoscroll_timer == 0) return;
        if (self.base.ui) |ui| ui.stopTimer(self.autoscroll_timer);
        self.autoscroll_timer = 0;
    }

    /// A left press in the document: caret, selection start, word or paragraph.
    fn onLeftDown(self: *DocView, b: lt.platform.ButtonEvent) void {
        const d = self.doc orelse return;
        const pos = self.posAtPoint(b.pos);
        self.expand_hist.clear();
        self.caret_x = null;
        if (b.clicks >= 2) if (self.blockZoomableAtPoint(b.pos)) |img| return self.openLightbox(img);
        if (b.clicks >= 2) {
            const word = d.wordAt(pos);
            self.setSelection(word.start, word.start + word.len);
            self.caretFollowsSelection();
            self.dbl_ms = @as(i64, @intCast(w.GetTickCount64()));
            self.dbl_pos = b.pos;
            return;
        }
        // The third click of a triple click: the whole paragraph.
        if (@as(i64, @intCast(w.GetTickCount64())) - self.dbl_ms <= w.GetDoubleClickTime() and @abs(b.pos.x - self.dbl_pos.x) < 4 and @abs(b.pos.y - self.dbl_pos.y) < 4) {
            if (d.spanAt(pos)) |sp| {
                self.setSelection(sp.start, sp.start + sp.len);
                self.caretFollowsSelection();
            }
            self.dbl_ms = 0;
            return;
        }
        const text_pos = self.textPosAtPoint(b.pos);
        const link = self.linkAtPoint(b.pos);
        if (b.mods.shift) {
            if (self.sel_a == self.sel_b and self.caret_active) self.sel_a = self.caret_pos;
            self.sel_b = pos; // extend
            if (text_pos != null or self.caret_browsing) {
                self.caret_pos = pos;
                self.caret_active = true;
                self.resetCaretIdleTimer();
            }
        } else {
            self.sel_a = pos;
            self.sel_b = pos;
            if (text_pos) |tp| {
                if (!self.linkWillNavigate(link)) {
                    self.placeCaret(tp);
                } else if (!self.caret_browsing) {
                    self.hideCaret();
                }
            } else if (!self.caret_browsing) {
                self.hideCaret();
            }
        }
        self.selecting = true;
        self.sel_moved = b.mods.shift;
        self.down_pos = b.pos;
        self.down_link = link;
        self.base.invalidate();
    }

    fn onSelectDrag(self: *DocView, p: lt.gfx.Point) void {
        if (@abs(p.x - self.down_pos.x) > 3 or @abs(p.y - self.down_pos.y) > 3) self.sel_moved = true;
        if (self.sel_moved) {
            self.extendSelectionTo(p);
            if (self.sel_a != self.sel_b) self.caretFollowsSelection();
        }
        // Past the top or bottom edge: keep scrolling while the button is held.
        const r = self.base.contentRect();
        const outside = p.y < r.y or p.y > r.bottom();
        if (outside and self.autoscroll_timer == 0) {
            if (self.base.ui) |ui| self.autoscroll_timer = ui.startTimer(&self.base, 30);
        } else if (!outside) self.stopAutoscroll();
    }

    // --- wide blocks (code, tables, formulas) scroll sideways

    /// The wide block whose scroll bar is at `p`.
    fn barAtPoint(self: *const DocView, p: lt.gfx.Point) ?usize {
        if (self.doc == null or !self.laidOut() or !self.inContent(p)) return null;
        const r = self.base.contentRect();
        return self.v.barAt(p.x - r.x, p.y - r.y + self.scroll);
    }

    fn scrollWide(self: *DocView, p: lt.gfx.Point, dx: f32) bool {
        if (self.doc == null or !self.laidOut() or !self.inContent(p)) return false;
        const r = self.base.contentRect();
        const i = self.v.wideAt(p.x - r.x, p.y - r.y + self.scroll) orelse return false;
        if (self.v.setScrollX(i, self.v.items[i].sx + dx)) self.base.invalidate();
        return true;
    }

    /// Left/Right without a caret: scrolls the wide block under the mouse, or else the one
    /// showing the most on screen, by a wheel notch (`step`), a page, or to its end.
    fn keyScrollWide(self: *DocView, dir: f32, by: enum { step, page, end }) bool {
        if (self.doc == null or !self.laidOut()) return false;
        const r = self.base.contentRect();
        const under = if (self.mouse_inside and self.inContent(self.mouse))
            self.v.wideAt(self.mouse.x - r.x, self.mouse.y - r.y + self.scroll)
        else
            null;
        const i = under orelse self.v.wideInView() orelse return false;
        const it = self.v.items[i];
        const dx = switch (by) {
            .step => 3 * self.lineStep(),
            .page => it.w * 0.8,
            .end => it.sw,
        };
        if (self.v.setScrollX(i, it.sx + dir * dx)) self.base.invalidate();
        return true;
    }

    /// A press on a wide block's bar: drag the thumb, or page.
    fn onBarDown(self: *DocView, i: usize, p: lt.gfx.Point) void {
        const it = self.v.items[i];
        const bar = view.hbar(it, self.v.view_bottom).?;
        const dx = p.x - self.base.contentRect().x;
        if (dx >= bar.thumb.left and dx < bar.thumb.right) {
            self.hdrag = .{ .block = i, .x0 = p.x, .sx0 = it.sx, .ratio = self.v.barRatio(i) };
        } else {
            _ = self.v.setScrollX(i, it.sx + (if (dx < bar.thumb.left) -it.w else it.w) * 0.8); // page
            self.base.invalidate();
        }
    }

    // ------------------------------------------------------------ find

    /// Shows the matches of `query` (UTF-8), starting from the first one on screen.
    pub fn find(self: *DocView, query: []const u8) void {
        self.find_open = true;
        var buf: [256]u16 = undefined;
        const q = util.utf8ToUtf16z(query[0..@min(query.len, 200)], &buf) orelse buf[0..0 :0];
        @memcpy(self.find_query[0..q.len], q);
        self.find_len = q.len;
        self.refreshMatches();
        self.match_current = null;
        if (self.matches.items.len > 0) {
            const r = self.base.contentRect();
            const top = self.posAtPoint(.{ .x = r.x + 1, .y = r.y + self.find_cover + 1 });
            var i: usize = 0;
            while (i < self.matches.items.len and self.matches.items[i].start < top) i += 1;
            self.match_current = if (i < self.matches.items.len) i else 0;
            self.scrollToMatch();
        }
        self.base.invalidate();
        self.on_find.call(self);
    }

    fn refreshMatches(self: *DocView) void {
        const d = self.doc orelse return;
        d.findAll(gpa, self.find_query[0..self.find_len], &self.matches) catch {};
        if (self.matches.items.len == 0) {
            self.match_current = null;
        } else if (self.match_current == null or self.match_current.? >= self.matches.items.len) {
            self.match_current = 0;
        }
    }

    /// F3 / Shift+F3: the next or previous match (wrapping).
    pub fn findStep(self: *DocView, dir: i32) void {
        const n = self.matches.items.len;
        if (n == 0) return;
        const cur: i64 = if (self.match_current) |i| @intCast(i) else -1;
        self.match_current = @intCast(@mod(cur + dir, @as(i64, @intCast(n))));
        self.scrollToMatch();
        self.base.invalidate();
        self.on_find.call(self);
    }

    /// Closes find, leaving the current match selected (Ctrl+C copies it).
    pub fn closeFind(self: *DocView) void {
        if (!self.find_open) return;
        self.find_open = false;
        if (self.match_current) |i| if (i < self.matches.items.len) {
            const m = self.matches.items[i];
            self.expand_hist.clear();
            self.caret_x = null;
            self.sel_a = m.start;
            self.sel_b = m.start + m.len;
            if (self.caret_browsing) {
                self.caret_pos = self.sel_b;
                self.caret_active = true;
            }
        };
        self.base.invalidate();
        self.on_find.call(self);
    }

    /// "3 of 12", "No matches" or "" (nothing typed).
    pub fn findStatus(self: *const DocView, buf: []u8) []const u8 {
        if (self.find_len == 0) return "";
        if (self.matches.items.len == 0) return "No matches";
        const cur = (self.match_current orelse 0) + 1;
        return std.fmt.bufPrint(buf, "{d} of {d}", .{ cur, self.matches.items.len }) catch "";
    }

    /// Scrolls so the current match is comfortably in view (about a third down), sideways too.
    fn scrollToMatch(self: *DocView) void {
        const d = self.doc orelse return;
        if (!self.laidOut()) self.relayout();
        const i = self.match_current orelse return;
        if (i >= self.matches.items.len) return;
        self.v.ensurePos(&self.res, d, &self.imgs, self.matches.items[i].start);
        self.v.revealX(d, self.matches.items[i]);
        const r = self.v.rangeTop(d, self.matches.items[i]) orelse return;
        const top = self.scroll + self.find_cover + 20;
        const bottom = self.scroll + self.viewH() - 20;
        if (r.y < top or r.y + r.h > bottom) self.scrollTo(r.y - self.viewH() / 3);
    }

    /// Goes to a search result: the match of `query` nearest `byte_offset` in the source
    /// (the text around it tells repeats apart), selected and scrolled a third down the view.
    pub fn jumpToSourceMatch(self: *DocView, byte_offset: u32, query: []const u16, before: []const u16, after: []const u16) void {
        const d = self.doc orelse return;
        if (!self.laidOut()) self.relayout();
        const res = d.resolveMatchAtSourceOffset(gpa, byte_offset, query, before, after);
        self.expand_hist.clear();
        self.caret_x = null;
        if (res.span) |m| {
            self.sel_a = m.start;
            self.sel_b = m.start + m.len;
            if (self.caret_browsing) {
                self.caret_pos = self.sel_b;
                self.caret_active = true;
            } else self.hideCaret();
            self.v.ensurePos(&self.res, d, &self.imgs, m.start);
            self.v.revealX(d, m);
            if (self.v.rangeTop(d, m)) |r| {
                self.scrollTo(r.y - self.viewH() / 3);
            } else if (res.block) |bi| if (bi < self.v.items.len) self.scrollTo(self.v.items[bi].y - theme.margin / 2);
        } else if (res.block) |bi| {
            if (bi < self.v.items.len) self.scrollTo(self.v.items[bi].y - theme.margin / 2);
        }
        self.base.invalidate();
    }

    // ------------------------------------------------------------ history

    fn currentPlace(self: *const DocView) ?view.Place {
        if (self.laidOut()) return self.v.placeAt(self.scroll);
        return self.keep_place;
    }

    /// Remembers where the view is, before a jump.
    pub fn pushHistory(self: *DocView) void {
        if (self.path_len == 0) return;
        const p = gpa.dupe(u8, self.docPath()) catch return;
        self.back.append(gpa, .{ .path = p, .scroll = self.scroll, .place = self.currentPlace() }) catch return gpa.free(p);
        for (self.forward.items) |e| gpa.free(e.path);
        self.forward.clearRetainingCapacity();
        self.on_history.call(self);
    }

    pub fn canGoBack(self: *const DocView) bool {
        return self.back.items.len > 0;
    }
    pub fn canGoForward(self: *const DocView) bool {
        return self.forward.items.len > 0;
    }

    /// Goes back or forward to exactly where the view was.
    pub fn navigate(self: *DocView, dir: enum { back, forward }) void {
        const from = if (dir == .back) &self.back else &self.forward;
        const to = if (dir == .back) &self.forward else &self.back;
        const e = from.pop() orelse return;
        defer gpa.free(e.path);
        if (self.path_len > 0) {
            if (gpa.dupe(u8, self.docPath())) |p| {
                to.append(gpa, .{ .path = p, .scroll = self.scroll, .place = self.currentPlace() }) catch gpa.free(p);
            } else |_| {}
        }
        self.anchor_len = 0;
        if (util.eqlPath(e.path, self.docPath())) {
            if (self.laidOut()) {
                self.scroll = if (e.place) |pl|
                    (if (pl.block < self.v.items.len) self.v.items[pl.block].y - pl.off else e.scroll)
                else
                    e.scroll;
                self.clampScroll();
                self.syncView();
                self.on_scroll.call(self);
            } else {
                self.keep_place = e.place;
                self.scroll = e.scroll;
            }
            self.base.invalidate();
        } else if (self.loadFile(e.path, false)) {
            // Restored when the next layout is built (clamping now would zero it).
            self.keep_place = e.place;
            self.scroll = e.scroll;
        }
        self.on_history.call(self);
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
            self.v.paint(rt, &self.res, d, &self.imgs, .{
                .sel_a = @min(self.sel_a, self.sel_b),
                .sel_b = @max(self.sel_a, self.sel_b),
                .caret = if (self.caret_active) self.caret_pos else null,
                .dpi = self.dpi,
                .matches = if (self.find_open) self.matches.items else &.{},
                .current = if (self.find_open) self.match_current else null,
            }, r.x, self.scroll - r.y, r.h);
            self.paintPill(rt, r);
            if (self.lb.open) {
                const base = rt.getTransform();
                rt.setTransform(d2d.Matrix3x2F.mul(.translation(r.x, r.y), base));
                defer rt.setTransform(base);
                self.lb.paint(rt, &self.res, &self.imgs, self.pill_fmt, r.w, r.h, self.dpi, self.dark);
            }
        } else {
            self.paintMessage(rt, r, self.error_msg orelse self.message);
        }
        self.paint_ms = util.msSince(t_paint);
        self.checkWarningsAfterPaint();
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

    /// Over the document (not the scroll bar).
    fn inContent(self: *const DocView, p: lt.gfx.Point) bool {
        if (self.doc == null) return false;
        const r = self.base.contentRect();
        if (self.vbar.needed() and p.x >= self.vbar.base.bounds.x) return false;
        return p.x >= r.x and p.y >= r.y and p.x < r.right() and p.y < r.bottom();
    }

    // --- task checkboxes: written straight to the file, one byte, with undo

    /// The checkbox write error, or "" (the warning bar shows it).
    pub fn persistWarning(self: *const DocView) []const u8 {
        return self.persist_warn[0..self.persist_warn_len];
    }

    /// The warnings now (valid until the next `on_warnings`).
    pub fn warningList(self: *const DocView) *const warnings.List {
        return &self.warns;
    }

    /// Rebuilds the warnings; true if they changed.
    fn collectWarnings(self: *DocView) bool {
        const wl = &self.warns;
        wl.clear();
        if (self.bad_utf8) |bad| {
            var msg: [256]u8 = undefined;
            const s = std.fmt.bufPrint(&msg, "This file isn't valid UTF-8. The first bad byte is on line {d}, so some characters show as \u{FFFD}. Re-save it as UTF-8 to fix this.", .{bad.line}) catch "This file isn't valid UTF-8.";
            wl.add(.{ .source = .utf8, .kind = .syntax, .origin = "UTF-8", .message = s });
        }
        if (self.persist_warn_len > 0)
            wl.add(.{ .source = .file, .kind = .unsupported, .origin = "file", .message = self.persistWarning() });
        if (self.doc) |d| {
            math.collectWarnings(d, wl);
            for (d.diagnostics.items) |md| wl.add(.{
                .source = .markdown,
                .kind = .syntax,
                .origin = "markdown",
                .location = .{ .line = md.line, .column = md.column },
                .message = md.message,
                .block = md.block,
            });
            self.imgs.collectWarnings(d, wl);
            self.doc_style.collectWarnings(wl);
            self.res.collectWarnings(wl);
        }
        const sig = wl.signature();
        if (sig == self.warns_sig) return false;
        self.warns_sig = sig;
        return true;
    }

    /// Rebuilds the warnings and tells the app if they changed.
    pub fn refreshWarnings(self: *DocView) void {
        if (self.collectWarnings()) self.on_warnings.call(self);
    }

    /// After a frame: math, SVG and font problems show up as blocks are laid out and drawn.
    /// The app is told after the frame, not while it is painted.
    fn checkWarningsAfterPaint(self: *DocView) void {
        if (self.warns_posted or !self.collectWarnings()) return;
        self.warns_posted = true;
        self.platform.postToUi(.{ .ctx = self, .func = onWarningsTask }) catch {
            self.warns_posted = false;
        };
    }

    fn onWarningsTask(p: ?*anyopaque) void {
        const self = instance orelse return;
        if (@as(*DocView, @ptrCast(@alignCast(p.?))) != self) return;
        self.warns_posted = false;
        self.on_warnings.call(self);
    }

    fn setNotice(self: *DocView, msg: []const u8) void {
        self.notice = msg;
        self.on_notice.call(self);
    }

    fn setPersistWarning(self: *DocView, msg: []const u8) void {
        const n = @min(msg.len, self.persist_warn.len);
        @memcpy(self.persist_warn[0..n], msg[0..n]);
        self.persist_warn_len = n;
        self.base.invalidate();
        self.refreshWarnings();
        self.setNotice(self.persistWarning());
    }

    fn clearPersistWarning(self: *DocView) void {
        if (self.persist_warn_len == 0) return;
        self.persist_warn_len = 0;
        self.refreshWarnings();
    }

    fn checkboxAtPoint(self: *const DocView, p: lt.gfx.Point) ?usize {
        const d = self.doc orelse return null;
        if (!self.laidOut() or !self.inContent(p)) return null;
        const r = self.base.contentRect();
        return self.v.checkboxAt(&self.res, d, p.x - r.x, p.y - r.y + self.scroll);
    }

    fn setCheckboxHover(self: *DocView, ch: ?usize) void {
        if (ch == self.v.checkbox_hover) return;
        self.v.checkbox_hover = ch;
        self.base.invalidate();
    }

    /// Scrolls block `bi` into view if it's off screen (after an undo far away).
    fn revealBlockIfOffscreen(self: *DocView, bi: usize) void {
        const d = self.doc orelse return;
        if (bi >= self.v.items.len) return;
        self.v.ensureItem(&self.res, d, &self.imgs, bi);
        const it = self.v.items[bi];
        const view_h = self.base.contentRect().h;
        const pad: f32 = 12;
        if (it.y < self.scroll + pad) {
            self.scrollTo(it.y - pad);
        } else if (it.y + @min(it.h, self.lineStep()) > self.scroll + view_h - pad) {
            self.scrollTo(it.y - @min(48, view_h / 4));
        }
    }

    fn finishCheckboxPatch(self: *DocView, block_idx: usize, new_checked: bool, outcome: tasks.PatchOutcome) ?tasks.PatchOutcome {
        switch (outcome) {
            .ok => |ok| {
                const d = self.doc.?;
                d.blocks.items[block_idx].marker.task.checked = new_checked;
                self.file_time = ok.new_mtime;
                self.clearPersistWarning();
                self.revealBlockIfOffscreen(block_idx);
                self.base.invalidate();
                return outcome;
            },
            .changed_on_disk => {
                self.reload();
                self.setPersistWarning(outcome.errorMessage());
                return null;
            },
            .read_only, .permission_denied, .locked, .not_found, .io_error => {
                self.setPersistWarning(outcome.errorMessage());
                return null;
            },
        }
    }

    /// Ticks or unticks the task in block `block_idx`, in the file (one byte: ' ' ↔ 'x').
    pub fn toggleCheckbox(self: *DocView, block_idx: usize) void {
        const d = self.doc orelse return;
        if (block_idx >= d.blocks.items.len or self.path_len == 0) return;
        const blk = &d.blocks.items[block_idx];
        if (blk.marker != .task) return;
        if (self.file_utf16) return self.setPersistWarning("Cannot toggle checkbox in a UTF-16 file; re-save as UTF-8.");
        const task = blk.marker.task;
        const outcome = tasks.patchCheckboxByte(self.docPath(), self.file_size, self.file_time, task.mark_offset, task.checked, null);
        if (self.finishCheckboxPatch(block_idx, !task.checked, outcome)) |ok_res| {
            self.undo.record(.{
                .block = block_idx,
                .mark_offset = task.mark_offset,
                .old_byte = ok_res.ok.old_byte,
                .new_byte = ok_res.ok.new_byte,
            });
        }
    }

    pub fn canUndo(self: *const DocView) bool {
        return self.undo.canUndo();
    }
    pub fn canRedo(self: *const DocView) bool {
        return self.undo.canRedo();
    }

    /// Undoes (or redoes) the last checkbox toggle, in the file.
    pub fn stepUndo(self: *DocView, redo: bool) void {
        const d = self.doc orelse return;
        if (self.path_len == 0) return;
        if (self.file_utf16) return self.setPersistWarning("Cannot modify checkbox in a UTF-16 file; re-save as UTF-8.");
        const act = (if (redo) self.undo.popRedo() else self.undo.popUndo()) orelse return;
        if (act.block >= d.blocks.items.len or d.blocks.items[act.block].marker != .task or
            d.blocks.items[act.block].marker.task.mark_offset != act.mark_offset)
        {
            self.undo.clear();
            return;
        }
        const expect_checked = (if (redo) act.old_byte else act.new_byte) != ' ';
        const target_byte = if (redo) act.new_byte else act.old_byte;
        const outcome = tasks.patchCheckboxByte(self.docPath(), self.file_size, self.file_time, act.mark_offset, expect_checked, target_byte);
        if (self.finishCheckboxPatch(act.block, target_byte != ' ', outcome) != null) {
            if (redo) self.undo.pushUndo(act) else self.undo.pushRedo(act);
        } else if (outcome != .changed_on_disk) {
            if (redo) self.undo.pushRedo(act) else self.undo.pushUndo(act);
        }
    }

    /// The task at the caret (Space/Enter toggle it).
    fn caretTask(self: *const DocView) ?usize {
        if (!self.caret_active or self.sel_a != self.sel_b) return null;
        const d = self.doc orelse return null;
        return d.taskBlockAt(self.caret_pos);
    }

    // --- the image lightbox (inside the document area, in local coordinates)

    pub fn lightboxOpen(self: *const DocView) bool {
        return self.lb.open;
    }

    fn blockZoomableAtPoint(self: *const DocView, p: lt.gfx.Point) ?u32 {
        const d = self.doc orelse return null;
        if (!self.laidOut() or !self.inContent(p)) return null;
        const r = self.base.contentRect();
        return self.v.blockZoomableAt(d, &self.imgs, self.res.zoom, p.x - r.x, p.y - r.y + self.scroll);
    }

    /// The images the lightbox steps through (block SVGs and shrunk rasters), in document order.
    fn zoomableImages(self: *DocView, d: *const dm.Doc) []const u32 {
        self.v.zoomableImages(d, &self.imgs, self.res.zoom, &self.lb_items, gpa);
        return self.lb_items.items;
    }

    const LbView = struct { w: f32, h: f32, iw: f32, ih: f32 };

    fn lbView(self: *DocView) LbView {
        const r = self.base.contentRect();
        const lk = self.imgs.look(self.lb.img);
        return .{ .w = r.w, .h = r.h, .iw = lk.w, .ih = lk.h };
    }

    fn lbLocal(self: *const DocView, p: lt.gfx.Point) lt.gfx.Point {
        const r = self.base.contentRect();
        return .{ .x = p.x - r.x, .y = p.y - r.y };
    }

    fn lbHit(self: *DocView, p: lt.gfx.Point) lightbox.Hit {
        const v = self.lbView();
        const l = self.lbLocal(p);
        return self.lb.hitTest(v.w, v.h, v.iw, v.ih, l.x, l.y);
    }

    pub fn openLightbox(self: *DocView, img: u32) void {
        const d = self.doc orelse return;
        if (self.find_open) self.closeFind();
        self.selecting = false;
        self.setHoverLink(null);
        self.setCheckboxHover(null);
        const r = self.base.contentRect();
        self.lb.dpi = self.dpi;
        if (self.lb.openImage(self.zoomableImages(d), &self.imgs, img, r.w, r.h)) {
            self.vbar.base.setVisible(false);
            self.updateCursor();
            self.base.invalidate();
        }
    }

    pub fn closeLightbox(self: *DocView) void {
        if (!self.lb.open) return;
        self.lb.close();
        self.vbar.base.setVisible(true);
        self.updateCursor();
        self.base.invalidate();
    }

    fn syncLightbox(self: *DocView) void {
        if (!self.lb.open) return;
        const d = self.doc orelse return self.closeLightbox();
        const r = self.base.contentRect();
        self.lb.syncDocument(self.zoomableImages(d), &self.imgs, r.w, r.h);
        if (!self.lb.open) {
            self.vbar.base.setVisible(true);
            self.updateCursor();
            self.base.invalidate();
        }
    }

    fn lbAction(self: *DocView, b: lightbox.Button) void {
        const v = self.lbView();
        switch (b) {
            .close => return self.closeLightbox(),
            .prev => _ = self.lb.step(-1, &self.imgs, v.w, v.h),
            .next => _ = self.lb.step(1, &self.imgs, v.w, v.h),
            .zoom_in => self.lb.zoomAt(v.w, v.h, v.iw, v.ih, v.w * 0.5, v.h * 0.5, 1.25),
            .zoom_out => self.lb.zoomAt(v.w, v.h, v.iw, v.ih, v.w * 0.5, v.h * 0.5, 1.0 / 1.25),
            .zoom_fit => self.lb.resetFit(v.w, v.h, v.iw, v.ih),
            .zoom_actual => self.lb.setNaturalScale(v.w, v.h, v.iw, v.ih),
        }
        self.base.invalidate();
    }

    fn onLightboxEvent(self: *DocView, ctx: *lt.core.EventContext, e: lt.core.Event) void {
        switch (e) {
            .wheel => |wh| {
                const v = self.lbView();
                const l = self.lbLocal(wh.pos);
                if (wh.delta.x != 0) {
                    self.lb.panBy(v.w, v.h, v.iw, v.ih, -wh.delta.x * 48, 0);
                } else if (wh.mods.shift) {
                    self.lb.panBy(v.w, v.h, v.iw, v.ih, wh.delta.y * 48, 0);
                } else {
                    self.lb.zoomAt(v.w, v.h, v.iw, v.ih, l.x, l.y, if (wh.delta.y > 0) 1.15 else 1.0 / 1.15);
                }
                self.base.invalidate();
                ctx.handle();
            },
            .pointer_move => |m| {
                self.mouse = m.pos;
                if (self.lb.dragging) {
                    const l = self.lbLocal(m.pos);
                    const dx = l.x - self.lb.drag_x;
                    const dy = l.y - self.lb.drag_y;
                    if (dx != 0 or dy != 0) {
                        self.lb.drag_moved = true;
                        self.lb.drag_x = l.x;
                        self.lb.drag_y = l.y;
                        const v = self.lbView();
                        self.lb.panBy(v.w, v.h, v.iw, v.ih, dx, dy);
                        self.base.invalidate();
                    }
                } else {
                    const h: ?lightbox.Button = switch (self.lbHit(m.pos)) {
                        .button => |b| b,
                        else => null,
                    };
                    if (h != self.lb.hover) {
                        self.lb.hover = h;
                        self.base.invalidate();
                    }
                }
                self.updateCursor();
            },
            .pointer_leave => if (self.lb.hover != null and self.lb.pressed == null) {
                self.lb.hover = null;
                self.base.invalidate();
            },
            .pointer_down => |b| {
                if (b.button != .left) return;
                ctx.focus(&self.base);
                ctx.handle();
                const hit = self.lbHit(b.pos);
                if (b.clicks >= 2) {
                    if (hit == .image) {
                        const v = self.lbView();
                        const l = self.lbLocal(b.pos);
                        self.lb.toggleZoomAt(v.w, v.h, v.iw, v.ih, l.x, l.y);
                        self.base.invalidate();
                    }
                    return;
                }
                ctx.capture(&self.base);
                switch (hit) {
                    .button => |bt| self.lb.pressed = bt,
                    .hud => {},
                    .image => {
                        const l = self.lbLocal(b.pos);
                        self.lb.dragging = true;
                        self.lb.drag_moved = false;
                        self.lb.drag_x = l.x;
                        self.lb.drag_y = l.y;
                    },
                    .backdrop => self.lb.backdrop_down = true,
                }
                self.updateCursor();
                self.base.invalidate();
            },
            .pointer_up => |b| {
                if (b.button != .left) return;
                ctx.handle();
                const pressed = self.lb.pressed;
                const was_backdrop = self.lb.backdrop_down;
                self.lb.clearInput();
                const hit = self.lbHit(b.pos);
                if (pressed) |bt| {
                    if (hit == .button and hit.button == bt) return self.lbAction(bt);
                } else if (was_backdrop and hit == .backdrop) return self.closeLightbox();
                self.updateCursor();
                self.base.invalidate();
            },
            .capture_lost => {
                self.lb.clearInput();
                self.base.invalidate();
            },
            .key_down => |k| if (self.onLightboxKey(k)) ctx.handle(),
            else => {},
        }
    }

    fn onLightboxKey(self: *DocView, k: lt.platform.KeyEvent) bool {
        if (k.mods.alt or k.mods.ctrl) return false;
        const v = self.lbView();
        const pan_step: f32 = 64;
        switch (k.key) {
            .escape => self.closeLightbox(),
            .plus, .numpad_add => self.lb.zoomAt(v.w, v.h, v.iw, v.ih, v.w * 0.5, v.h * 0.5, 1.25),
            .minus, .numpad_subtract => self.lb.zoomAt(v.w, v.h, v.iw, v.ih, v.w * 0.5, v.h * 0.5, 1.0 / 1.25),
            .digit_0, .home => self.lb.resetFit(v.w, v.h, v.iw, v.ih),
            .digit_1 => self.lb.setNaturalScale(v.w, v.h, v.iw, v.ih),
            .page_up => _ = self.lb.step(-1, &self.imgs, v.w, v.h),
            .page_down => _ = self.lb.step(1, &self.imgs, v.w, v.h),
            .left => if (self.lb.canPanX(v.w, v.iw)) self.lb.panBy(v.w, v.h, v.iw, v.ih, pan_step, 0) else {
                _ = self.lb.step(-1, &self.imgs, v.w, v.h);
            },
            .right => if (self.lb.canPanX(v.w, v.iw)) self.lb.panBy(v.w, v.h, v.iw, v.ih, -pan_step, 0) else {
                _ = self.lb.step(1, &self.imgs, v.w, v.h);
            },
            .up => if (self.lb.canPanY(v.h, v.ih)) self.lb.panBy(v.w, v.h, v.iw, v.ih, 0, pan_step),
            .down => if (self.lb.canPanY(v.h, v.ih)) self.lb.panBy(v.w, v.h, v.iw, v.ih, 0, -pan_step),
            .f5 => return false, // the app reloads
            else => {},
        }
        self.base.invalidate();
        return true;
    }

    fn lightboxCursor(self: *DocView) lt.platform.Cursor {
        if (self.lb.hover != null or self.lb.pressed != null) return .hand;
        if (self.lb.dragging) return .move;
        const v = self.lbView();
        if (self.lbHit(self.mouse) == .image and (self.lb.canPanX(v.w, v.iw) or self.lb.canPanY(v.h, v.ih))) return .move;
        return .arrow;
    }

    fn updateCursor(self: *DocView) void {
        const c: lt.platform.Cursor = if (self.lb.open) self.lightboxCursor() else if (self.linkWillNavigate(self.hover_link) or self.v.checkbox_hover != null) .hand else if (self.hover_text) .ibeam else .arrow;
        if (self.base.cursor == c) return;
        self.base.cursor = c;
        if (self.base.ui) |ui| ui.updateCursor();
    }

    fn textPosAtPoint(self: *const DocView, p: lt.gfx.Point) ?u32 {
        const d = self.doc orelse return null;
        if (!self.laidOut() or !self.inContent(p)) return null;
        const r = self.base.contentRect();
        return self.v.textPosAt(d, p.x - r.x, p.y - r.y + self.scroll);
    }

    fn onMove(self: *DocView, p: lt.gfx.Point) void {
        self.mouse = p;
        self.mouse_inside = true;
        const bh = self.barAtPoint(p);
        if (bh != self.v.bar_hover) {
            self.v.bar_hover = bh;
            self.base.invalidate();
        }
        const ch = if (bh == null) self.checkboxAtPoint(p) else null;
        self.setCheckboxHover(ch);
        self.hover_text = bh == null and ch == null and self.textPosAtPoint(p) != null;
        self.setHoverLink(self.linkAtPoint(p));
        self.updateCursor();
    }

    fn event(wd: *lt.Widget, ctx: *lt.core.EventContext, e: lt.core.Event) void {
        const self = wd.as(DocView);
        switch (e) {
            .timer => |id| if (id == self.idle_timer) {
                self.idleSlice();
            } else if (id == self.autoscroll_timer) {
                self.autoScroll();
            } else if (id == self.caret_timer) {
                self.stopCaretTimer();
                if (self.caret_active and !self.caret_browsing) self.hideCaret();
            },
            else => {},
        }
        if (!ctx.isTargetOrBubble()) return;
        if (self.lb.open) return self.onLightboxEvent(ctx, e);
        switch (e) {
            .wheel => |wh| {
                if (wh.mods.ctrl) {
                    self.zoom(if (wh.delta.y > 0) 1.1 else 1.0 / 1.1);
                } else if (wh.delta.x != 0) {
                    _ = self.scrollWide(wh.pos, wh.delta.x * 3 * self.lineStep());
                } else if (wh.mods.shift) {
                    _ = self.scrollWide(wh.pos, -wh.delta.y * 3 * self.lineStep()); // wheel down: right
                } else {
                    self.scrollBy(-wh.delta.y * 3 * self.lineStep());
                    if (self.caret_active and !self.caret_browsing and !self.isPosInView(self.caret_pos)) self.hideCaret();
                }
                ctx.handle();
            },
            .pointer_move => |m| {
                self.mouse = m.pos;
                if (self.hdrag) |dr| {
                    if (self.v.setScrollX(dr.block, dr.sx0 + (m.pos.x - dr.x0) * dr.ratio)) wd.invalidate();
                } else if (self.down_checkbox) |dc| {
                    self.setCheckboxHover(if (self.checkboxAtPoint(m.pos) == dc) dc else null);
                } else if (self.selecting) {
                    self.onSelectDrag(m.pos);
                } else {
                    self.onMove(m.pos);
                }
            },
            .pointer_leave => {
                self.mouse_inside = false;
                self.hover_text = false;
                if (self.down_checkbox == null) self.setCheckboxHover(null);
                self.setHoverLink(null);
            },
            .pointer_down => |b| switch (b.button) {
                .left => {
                    ctx.focus(wd);
                    ctx.capture(wd);
                    ctx.handle();
                    if (self.barAtPoint(b.pos)) |i| return self.onBarDown(i, b.pos);
                    if (!self.inContent(b.pos)) return;
                    if (self.checkboxAtPoint(b.pos)) |cb| {
                        self.down_checkbox = cb;
                        self.setCheckboxHover(cb);
                        return;
                    }
                    self.onLeftDown(b);
                },
                .back => {
                    self.navigate(.back);
                    ctx.handle();
                },
                .forward => {
                    self.navigate(.forward);
                    ctx.handle();
                },
                else => {},
            },
            .pointer_up => |b| if (b.button == .left) {
                ctx.handle();
                self.hdrag = null;
                self.stopAutoscroll();
                const moved = self.sel_moved;
                const was_selecting = self.selecting;
                self.selecting = false;
                if (self.down_checkbox) |dc| {
                    self.down_checkbox = null;
                    if (self.checkboxAtPoint(b.pos) == dc) self.toggleCheckbox(dc);
                    self.onMove(b.pos);
                    return;
                }
                const dl = self.down_link;
                self.down_link = null;
                // A click without dragging follows a link (down and up on the same one).
                if (was_selecting and !moved) if (dl) |l| if (self.linkAtPoint(b.pos) == l and self.linkWillNavigate(l)) self.followLink(l);
            },
            .capture_lost => {
                self.down_link = null;
                self.down_checkbox = null;
                self.selecting = false;
                self.hdrag = null;
                self.stopAutoscroll();
            },
            .key_down => |k| if (self.onKey(k)) ctx.handle(),
            else => {},
        }
    }

    fn onKey(self: *DocView, k: lt.platform.KeyEvent) bool {
        if (k.mods.alt) return false;
        const page = self.pageStep();
        const shift = k.mods.shift;
        if (k.mods.ctrl) {
            switch (k.key) {
                .w => if (shift) self.shrinkSelection() else self.expandSelection(),
                .a => self.selectAll(),
                .c => if (!self.copySelection()) return false,
                .z => self.stepUndo(shift),
                .y => self.stepUndo(true),
                .left => if (self.hasCaretOrSelection()) self.moveCaret(.word_left, shift) else return self.keyScrollWide(-1, .page),
                .right => if (self.hasCaretOrSelection()) self.moveCaret(.word_right, shift) else return self.keyScrollWide(1, .page),
                .home => if (self.hasCaretOrSelection()) self.moveCaret(.doc_start, shift) else self.scrollTo(0),
                .end => if (self.hasCaretOrSelection()) self.moveCaret(.doc_end, shift) else self.scrollTo(self.v.height),
                else => return false,
            }
            return true;
        }
        switch (k.key) {
            .f7 => self.toggleCaretBrowsing(),
            .left => if (self.hasCaretOrSelection()) self.moveCaret(.char_left, shift) else return self.keyScrollWide(-1, if (shift) .end else .step),
            .right => if (self.hasCaretOrSelection()) self.moveCaret(.char_right, shift) else return self.keyScrollWide(1, if (shift) .end else .step),
            .up => if (self.hasCaretOrSelection()) self.moveCaret(.line_up, shift) else self.scrollBy(-self.lineStep()),
            .down => if (self.hasCaretOrSelection()) self.moveCaret(.line_down, shift) else self.scrollBy(self.lineStep()),
            .page_up => self.scrollBy(-page),
            .page_down => self.scrollBy(page),
            .space => if (!shift and self.caretTask() != null) {
                self.resetCaretIdleTimer();
                self.toggleCheckbox(self.caretTask().?);
            } else self.scrollBy(if (shift) -page else page),
            .enter => {
                if (shift or !self.caret_active or self.sel_a != self.sel_b) return false;
                const d = self.doc orelse return false;
                if (d.spanLocAt(self.caret_pos)) |loc| if (d.linkAt(loc.runs, self.caret_pos)) |li| {
                    if (self.linkWillNavigate(li)) self.followLink(li);
                    return true;
                };
                const tb = d.taskBlockAt(self.caret_pos) orelse return false;
                self.resetCaretIdleTimer();
                self.toggleCheckbox(tb);
            },
            .home => if (self.hasCaretOrSelection()) self.moveCaret(.line_home, shift) else self.scrollTo(0),
            .end => if (self.hasCaretOrSelection()) self.moveCaret(.line_end, shift) else self.scrollTo(self.v.height),
            .backspace => self.navigate(.back),
            .escape => if (self.find_open) self.closeFind() else return self.escape(),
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
