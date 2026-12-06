//! The Search tab (Ctrl+Shift+F): every Markdown file under the opened folder searched for
//! the text typed (case-insensitive), on a worker thread. Results are a tree: one row per
//! file (with its match count), opened to one row per match ("line: snippet"). Choosing a
//! match opens the file at that exact match. A new query, or a new folder, starts again.

const std = @import("std");
const lt = @import("lattice");
const search = @import("search.zig");
const files = @import("files.zig");
const util = @import("util.zig");

pub const Jump = struct {
    path: [:0]const u16,
    byte_offset: u32,
    query: []const u16,
    before: []const u16,
    after: []const u16,
};

pub const SearchPanel = struct {
    gpa: std.mem.Allocator,
    platform: *lt.Platform,
    root: *lt.Grid,
    box: *lt.TextBox,
    summary: *lt.Label,
    tree: *lt.TreeView,
    worker: search.Worker = .{},
    /// The generation of the search whose results are wanted.
    active_gen: u64 = 0,
    searching: bool = false,
    batch: ?*search.ResultBatch = null,
    /// The wiki index (owned by the app): what is searched.
    index: ?*files.Index = null,
    query16: [256]u16 = undefined,
    query_len: usize = 0,
    syncing: bool = false,
    summary_buf: [128]u8 = undefined,
    /// A match was chosen (`jump`, valid during the call).
    on_jump: lt.Callback(*SearchPanel) = .none,
    jump: Jump = undefined,

    var instance: ?*SearchPanel = null;

    pub fn create(gpa: std.mem.Allocator, platform: *lt.Platform) !*SearchPanel {
        const self = try gpa.create(SearchPanel);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .platform = platform, .root = undefined, .box = undefined, .summary = undefined, .tree = undefined };
        self.box = try lt.TextBox.create(gpa, .{
            .placeholder = "Search the folder (Ctrl+Shift+F)",
            .icon = lt.icons.search,
            .clearable = true,
            .on_change = .of(SearchPanel, self, onQueryChange),
            .on_submit = .of(SearchPanel, self, onSubmit),
            .layout = .{ .row = 0, .margin = .{ .left = 6, .right = 6, .top = 6, .bottom = 2 } },
        });
        try self.box.widget().setAccessibleName("Search the folder");
        self.summary = try lt.Label.create(gpa, .{ .text = "", .variant = .muted, .ellipsis = true, .layout = .{ .row = 1, .margin = .{ .left = 10, .right = 6, .bottom = 4 } } });
        self.tree = try lt.TreeView.create(gpa, .{
            .on_select = .of(SearchPanel, self, onSelect),
            .on_activate = .of(SearchPanel, self, onActivate),
            .layout = .{ .row = 2 },
        });
        try self.tree.widget().setAccessibleName("Search results");
        self.root = try lt.Grid.create(gpa, .{ .rows = &.{ .auto, .auto, .fill }, .children = &.{ self.box.widget(), self.summary.widget(), self.tree.widget() } });
        instance = self;
        return self;
    }

    /// The worker thread keeps running until the process ends (as in mdview).
    pub fn destroy(self: *SearchPanel) void {
        _ = self.worker.cancel();
        if (self.batch) |b| b.free();
        if (instance == self) instance = null;
        self.gpa.destroy(self);
    }

    pub fn widget(self: *SearchPanel) *lt.Widget {
        return self.root.widget();
    }

    /// Ctrl+Shift+F: the caret in the box, `prefill` (a short selection) in it if given.
    pub fn focus(self: *SearchPanel, ui: *lt.Ui, prefill: ?[]const u8) void {
        if (prefill) |p| {
            self.box.setText(p) catch {};
            self.onQueryChange(self.box);
        }
        ui.setFocus(self.box.widget());
        self.box.selectAll();
    }

    /// Esc in the box: clears it. False when it was already empty.
    pub fn clearQuery(self: *SearchPanel) bool {
        if (self.box.text().len == 0) return false;
        self.box.clear();
        return true;
    }

    fn onQueryChange(self: *SearchPanel, tb: *lt.TextBox) void {
        const q = util.utf8ToUtf16z(tb.text(), &self.query16) orelse self.query16[0..0 :0];
        self.query_len = q.len;
        self.rerun();
    }

    /// Searches again (the query or the folder changed).
    pub fn rerun(self: *SearchPanel) void {
        const query = std.mem.trim(u16, self.query16[0..self.query_len], &.{ ' ', '\t' });
        const index = self.index orelse return;
        if (query.len == 0 or index.root_len == 0) {
            self.active_gen = self.worker.cancel();
            self.searching = false;
            self.showBatch(null);
            self.summary.setText(if (index.root_len == 0) "Open a folder to search it" else "") catch {};
            return;
        }
        index.ensure(5000);
        if (index.entries.items.len == 0) {
            self.active_gen = self.worker.cancel();
            self.searching = false;
            self.showBatch(null);
            self.summary.setText("No matches") catch {};
            return;
        }
        const targets = self.gpa.alloc(search.Target, index.entries.items.len) catch return;
        defer self.gpa.free(targets);
        for (index.entries.items, 0..) |e, i| targets[i] = .{ .path = e.path, .rel = e.rel };
        self.active_gen = self.worker.start(.{ .ctx = self, .func = notify }, targets, query);
        self.searching = true;
        self.summary.setText("Searching\u{2026}") catch {};
    }

    /// On the worker thread: hands the batch to the UI thread.
    fn notify(ctx: ?*anyopaque, batch: *search.ResultBatch) bool {
        const self: *SearchPanel = @ptrCast(@alignCast(ctx.?));
        self.platform.postToUi(.{ .ctx = batch, .func = onBatchTask }) catch return false;
        return true;
    }

    fn onBatchTask(p: ?*anyopaque) void {
        const batch: *search.ResultBatch = @ptrCast(@alignCast(p.?));
        const self = instance orelse return batch.free();
        if (batch.gen != self.active_gen) return batch.free(); // an older search
        self.searching = false;
        self.showBatch(batch);
    }

    fn showBatch(self: *SearchPanel, batch: ?*search.ResultBatch) void {
        self.syncing = true;
        defer self.syncing = false;
        self.tree.clear();
        if (self.batch) |old| old.free();
        self.batch = batch;
        const b = batch orelse return;
        var w: std.Io.Writer = .fixed(&self.summary_buf);
        if (b.groups.len == 0) {
            w.writeAll("No matches") catch {};
        } else {
            w.print("{d} match{s} in {d} file{s}", .{ b.total_matches, if (b.total_matches == 1) "" else "es", b.groups.len, if (b.groups.len == 1) "" else "s" }) catch {};
            if (b.truncated) w.writeAll(" (stopped at the limit)") catch {};
        }
        self.summary.setText(w.buffered()) catch {};
        for (b.groups, 0..) |g, gi| {
            var buf: [1024]u8 = undefined;
            var tw: std.Io.Writer = .fixed(&buf);
            var rbuf: [768]u8 = undefined;
            tw.print("{s}  ({d})", .{ util.utf16ToUtf8Buf(g.rel, &rbuf), g.total_matches }) catch {};
            const fnode = self.tree.add(null, tw.buffered()) catch return;
            fnode.tag = tagOf(gi, null);
            self.tree.setIcon(fnode, lt.icons.page, null);
            for (g.hits, 0..) |h, hi| {
                var hb: [1024]u8 = undefined;
                var hw: std.Io.Writer = .fixed(&hb);
                var sbuf: [768]u8 = undefined;
                hw.print("{d}: {s}", .{ h.line, util.utf16ToUtf8Buf(h.snippet, &sbuf) }) catch {};
                const hnode = self.tree.add(fnode, hw.buffered()) catch return;
                hnode.tag = tagOf(gi, hi);
            }
        }
        _ = self.tree.expandAll(null, .{});
    }

    /// Node tags: the file group and (for a match row) the hit, plus one.
    fn tagOf(group: usize, hit: ?usize) usize {
        return group << 16 | (if (hit) |h| h + 1 else 0);
    }

    fn choose(self: *SearchPanel, node: *const lt.TreeNode) void {
        const b = self.batch orelse return;
        const gi = node.tag >> 16;
        if (gi >= b.groups.len) return;
        const g = b.groups[gi];
        if (g.hits.len == 0) return;
        // A file row goes to its first match.
        const hi = if (node.tag & 0xFFFF == 0) 0 else (node.tag & 0xFFFF) - 1;
        if (hi >= g.hits.len) return;
        const h = g.hits[hi];
        const before_len = @min(h.hl_start, 24);
        const after_start = @min(h.snippet.len, h.hl_start + h.hl_len);
        const after_len = @min(h.snippet.len - after_start, 24);
        self.jump = .{
            .path = g.path,
            .byte_offset = h.byte_offset,
            .query = std.mem.trim(u16, self.query16[0..self.query_len], &.{ ' ', '\t' }),
            .before = h.snippet[h.hl_start - before_len .. h.hl_start],
            .after = h.snippet[after_start..][0..after_len],
        };
        self.on_jump.call(self);
    }

    fn onSelect(self: *SearchPanel, t: *lt.TreeView) void {
        if (self.syncing) return;
        const node = t.selected orelse return;
        if (node.tag & 0xFFFF == 0) return; // a file row: Enter or a double click opens it
        self.choose(node);
    }

    fn onActivate(self: *SearchPanel, t: *lt.TreeView) void {
        if (t.selected) |n| self.choose(n);
    }

    /// Up/Down from the box: moves through the matches (no opening).
    pub fn moveSelection(self: *SearchPanel, dir: i32) void {
        const rows = self.tree.visibleRows();
        var i: isize = -1;
        if (self.tree.selected) |s| for (rows, 0..) |r, k| if (r == s) {
            i = @intCast(k);
            break;
        };
        var k = i;
        while (true) {
            k += dir;
            if (k < 0 or k >= rows.len) return;
            if (rows[@intCast(k)].tag & 0xFFFF != 0) break;
        }
        self.syncing = true;
        defer self.syncing = false;
        self.tree.select(rows[@intCast(k)]);
    }

    /// Enter in the box: the selected match, else the first one.
    fn onSubmit(self: *SearchPanel, _: *lt.TextBox) void {
        if (self.tree.selected) |n| return self.choose(n);
        for (self.tree.visibleRows()) |r| if (r.tag & 0xFFFF != 0) return self.choose(r);
    }
};
