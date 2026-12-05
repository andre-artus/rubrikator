//! The Contents tab: the document's headings as a tree nested by level. The section at the
//! top of the view is selected as the document scrolls (without expanding what the user
//! collapsed); a click goes to a heading and keeps it selected until the view scrolls again
//! (near the end of a document the jump can't bring it to the top). Expand all / Collapse
//! all act on the whole tree. The filter box above it keeps the headings containing its
//! text, with the headings they're under.

const std = @import("std");
const lt = @import("lattice");
const dm = @import("doc.zig");
const util = @import("util.zig");

pub const Contents = struct {
    gpa: std.mem.Allocator,
    tree: *lt.TreeView,
    filter_box: *lt.TextBox,
    empty: *lt.Label,
    /// The document the tree shows (for filtering it again).
    doc: ?*const dm.Doc = null,
    root: *lt.Grid,
    /// One node per heading, in document order (`tag` is the block index).
    nodes: std.ArrayList(*lt.TreeNode) = .empty,
    current: ?usize = null,
    /// After a jump to a heading, it stays selected until the view scrolls again.
    pin: ?usize = null,
    pin_scroll: f32 = 0,
    /// Set while the tree is changed from here, so `on_select` isn't taken as a click.
    syncing: bool = false,
    /// A heading was chosen (`go_block`).
    on_go: lt.Callback(*Contents) = .none,
    /// The filter changed the tree (the app selects the current section again).
    on_filtered: lt.Callback(*Contents) = .none,
    go_block: u32 = 0,

    pub fn create(gpa: std.mem.Allocator) !*Contents {
        const self = try gpa.create(Contents);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .tree = undefined, .filter_box = undefined, .empty = undefined, .root = undefined };
        self.filter_box = try lt.TextBox.create(gpa, .{
            .placeholder = "Filter headings",
            .icon = lt.icons.filter,
            .clearable = true,
            .on_change = .of(Contents, self, onFilterChange),
            .on_submit = .of(Contents, self, onFilterSubmit),
            .layout = .{ .row = 0, .margin = .{ .left = 6, .right = 6, .top = 6, .bottom = 4 } },
        });
        errdefer self.filter_box.widget().destroy();
        try self.filter_box.widget().setAccessibleName("Filter headings");
        self.tree = try lt.TreeView.create(gpa, .{
            .on_select = .of(Contents, self, onSelect),
            .on_activate = .of(Contents, self, onActivate),
            .layout = .{ .row = 1 },
        });
        errdefer self.tree.widget().destroy();
        try self.tree.widget().setAccessibleName("Contents");
        self.empty = try lt.Label.create(gpa, .{ .text = "No headings", .variant = .muted, .layout = .{ .row = 1, .align_x = .center, .align_y = .center } });
        errdefer self.empty.widget().destroy();
        self.root = try lt.Grid.create(gpa, .{ .rows = &.{ .auto, .fill }, .children = &.{ self.filter_box.widget(), self.tree.widget(), self.empty.widget() } });
        self.tree.widget().setVisible(false);
        return self;
    }

    pub fn destroy(self: *Contents) void {
        self.nodes.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    pub fn widget(self: *Contents) *lt.Widget {
        return self.root.widget();
    }

    /// Rebuilds the tree for a (new or reloaded) document; null clears it. Every level
    /// starts expanded, as mdview's flat list showed everything.
    pub fn build(self: *Contents, doc: ?*const dm.Doc) void {
        // Filtering the same document keeps a heading pinned by a jump.
        const pinned: ?usize = if (doc != null and doc == self.doc) if (self.pin) |p| self.nodes.items[p].tag else null else null;
        self.doc = doc;
        self.syncing = true;
        defer self.syncing = false;
        self.tree.clear();
        self.nodes.clearRetainingCapacity();
        self.current = null;
        self.pin = null;
        var total: usize = 0;
        if (doc) |d| total = self.fill(d, self.filter_box.text()) catch 0;
        const any = self.nodes.items.len > 0;
        self.tree.widget().setVisible(any);
        self.empty.setText(if (total > 0) "No headings match" else "No headings") catch {};
        self.empty.widget().setVisible(!any);
        _ = self.tree.expandAll(null, .{});
        if (pinned) |b| for (self.nodes.items, 0..) |n, i| if (n.tag == b) {
            self.pin = i;
            break;
        };
    }

    const Heading = struct { block: usize, parent: ?usize, keep: bool, text: []u8 };

    /// Adds the headings containing `query` (all of them when it's empty) and those they are
    /// under. Returns how many headings the document has.
    fn fill(self: *Contents, d: *const dm.Doc, query: []const u8) !usize {
        var heads: std.ArrayList(Heading) = .empty;
        defer {
            for (heads.items) |h| self.gpa.free(h.text);
            heads.deinit(self.gpa);
        }
        // Parents by level: a heading goes under the nearest earlier heading of a lower level.
        var stack: [7]?usize = @splat(null);
        for (d.blocks.items, 0..) |b, i| {
            if (b.kind != .heading) continue;
            const level: usize = @min(@max(b.level, 1), 6);
            var parent: ?usize = null;
            var l = level - 1;
            while (l >= 1) : (l -= 1) if (stack[l]) |p| {
                parent = p;
                break;
            };
            var wbuf: [512]u16 = undefined;
            const text16 = std.mem.trim(u16, d.plainText(b, &wbuf), &.{ ' ', 0x2028 });
            var buf: [1024]u8 = undefined;
            const t = util.utf16ToUtf8Buf(text16, &buf);
            const text = try self.gpa.dupe(u8, if (t.len > 0) t else "(untitled)");
            heads.append(self.gpa, .{ .block = i, .parent = parent, .keep = query.len == 0, .text = text }) catch |e| {
                self.gpa.free(text);
                return e;
            };
            stack[level] = heads.items.len - 1;
            for (stack[level + 1 ..]) |*s| s.* = null;
        }
        if (query.len > 0) for (heads.items) |*h| {
            if (std.ascii.findIgnoreCase(h.text, query) == null) continue;
            h.keep = true;
            var up = h.parent;
            while (up) |u| : (up = heads.items[u].parent) heads.items[u].keep = true;
        };
        var made = try self.gpa.alloc(?*lt.TreeNode, heads.items.len);
        defer self.gpa.free(made);
        for (heads.items, 0..) |h, k| {
            made[k] = null;
            if (!h.keep) continue;
            const parent = if (h.parent) |p| made[p] else null;
            const node = try self.tree.add(parent, h.text);
            node.tag = h.block;
            made[k] = node;
            try self.nodes.append(self.gpa, node);
        }
        return heads.items.len;
    }

    fn onFilterChange(self: *Contents, _: *lt.TextBox) void {
        self.build(self.doc);
        if (self.filter_box.text().len == 0) {
            self.on_filtered.call(self);
            if (self.tree.selected) |n| self.tree.reveal(n);
            return;
        }
        // The first match, so Enter goes there.
        if (self.filter_box.text().len > 0) for (self.nodes.items) |n| {
            if (std.ascii.findIgnoreCase(n.text, self.filter_box.text()) == null) continue;
            self.syncing = true;
            defer self.syncing = false;
            self.tree.select(n);
            break;
        };
    }

    /// Enter in the filter box: goes to the selected heading.
    fn onFilterSubmit(self: *Contents, _: *lt.TextBox) void {
        self.go(self.tree);
    }

    /// Up / Down in the filter box move through the headings shown.
    pub fn moveSelection(self: *Contents, dir: i32) void {
        const rows = self.tree.visibleRows();
        if (rows.len == 0) return;
        var i: isize = -1;
        if (self.tree.selected) |sel| for (rows, 0..) |r, k| if (r == sel) {
            i = @intCast(k);
            break;
        };
        const k = i + dir;
        if (k < 0 or k >= rows.len) return;
        self.syncing = true;
        defer self.syncing = false;
        self.tree.select(rows[@intCast(k)]);
    }

    /// Esc in the filter box: clears it. False when it was already empty.
    pub fn clearFilter(self: *Contents) bool {
        if (self.filter_box.text().len == 0) return false;
        self.filter_box.clear();
        return true;
    }

    pub fn focusFilter(self: *Contents, ui: *lt.Ui) void {
        ui.setFocus(self.filter_box.widget());
        self.filter_box.selectAll();
    }

    /// After a jump to `block` (a link, a click here): keeps its heading selected until the
    /// view scrolls.
    pub fn pinBlock(self: *Contents, block: u32, scroll: f32) void {
        for (self.nodes.items, 0..) |n, i| if (n.tag == block) {
            self.pin = i;
            self.pin_scroll = scroll;
            self.setCurrent(i);
            return;
        };
    }

    /// Selects the section at the top of the view. `blockTop` gives a block's top in
    /// document coordinates (null: not laid out yet).
    pub fn track(self: *Contents, scroll: f32, ctx: anytype, comptime blockTop: fn (@TypeOf(ctx), usize) ?f32) void {
        if (self.nodes.items.len == 0) return;
        if (self.pin != null and scroll != self.pin_scroll) self.pin = null;
        var cur: usize = 0;
        if (self.pin) |p| {
            cur = p;
        } else {
            // The last heading at or above the top of the view.
            var lo: usize = 0;
            var hi: usize = self.nodes.items.len;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const top = blockTop(ctx, self.nodes.items[mid].tag) orelse std.math.inf(f32);
                if (top <= scroll + 1) lo = mid + 1 else hi = mid;
            }
            if (lo > 0) cur = lo - 1;
        }
        self.setCurrent(cur);
    }

    fn setCurrent(self: *Contents, i: usize) void {
        if (self.current == i and self.tree.selected != null) return;
        self.current = i;
        // The row that shows it: what the user collapsed stays collapsed.
        const shown = self.tree.shownAncestor(self.nodes.items[i]);
        if (self.tree.selected == shown) return;
        self.syncing = true;
        defer self.syncing = false;
        self.tree.select(shown);
    }

    pub fn expandAll(self: *Contents) void {
        _ = self.tree.expandAll(null, .{});
        // The current section may have been showing as a collapsed ancestor.
        if (self.current) |c| {
            self.syncing = true;
            defer self.syncing = false;
            self.tree.select(self.nodes.items[c]);
        }
    }

    /// The selected heading's block (what its context menu acts on).
    pub fn selectedBlock(self: *const Contents) ?u32 {
        const n = self.tree.selected orelse return null;
        return @intCast(n.tag);
    }

    /// The block of the section at the top of the view.
    pub fn currentBlock(self: *const Contents) ?u32 {
        const c = self.current orelse return null;
        return @intCast(self.nodes.items[c].tag);
    }

    pub fn goSelected(self: *Contents) void {
        self.go(self.tree);
    }

    pub fn expandSelected(self: *Contents) void {
        const n = self.tree.selected orelse return;
        _ = self.tree.expandAll(n, .{});
    }

    pub fn collapseSelected(self: *Contents) void {
        const n = self.tree.selected orelse return;
        self.syncing = true;
        defer self.syncing = false;
        self.tree.collapseAll(n);
    }

    pub fn collapseAll(self: *Contents) void {
        self.syncing = true;
        defer self.syncing = false;
        self.tree.collapseAll(null);
    }

    fn go(self: *Contents, t: *lt.TreeView) void {
        const n = t.selected orelse return;
        self.go_block = @intCast(n.tag);
        self.on_go.call(self);
    }

    fn onSelect(self: *Contents, t: *lt.TreeView) void {
        // A right click selects for the context menu, which decides what to do.
        if (self.syncing or t.context_click) return;
        self.go(t);
    }

    fn onActivate(self: *Contents, t: *lt.TreeView) void {
        self.go(t);
    }
};

test "headings nest by level; a skipped level goes under the nearest lower one" {
    const gpa = std.testing.allocator;
    const d = try dm.parse(gpa, "# A\n\n### A.1\n\n## A.2\n\n# B\n\ntext\n", .github);
    defer d.deinit();
    const c = try Contents.create(gpa);
    defer {
        c.widget().destroy();
        c.destroy();
    }
    c.build(d);
    try std.testing.expectEqual(@as(usize, 4), c.nodes.items.len);
    const roots = c.tree.childrenOf(null);
    try std.testing.expectEqual(@as(usize, 2), roots.len);
    try std.testing.expectEqualStrings("A", roots[0].text);
    try std.testing.expectEqual(@as(usize, 2), roots[0].children.items.len);
    try std.testing.expectEqualStrings("A.1", roots[0].children.items[0].text);
    try std.testing.expectEqualStrings("A.2", roots[0].children.items[1].text);
    try std.testing.expectEqualStrings("B", roots[1].text);
    c.collapseAll();
    try std.testing.expect(!roots[0].expanded);
    c.expandAll();
    try std.testing.expect(roots[0].expanded);
    c.build(null);
    try std.testing.expectEqual(@as(usize, 0), c.nodes.items.len);
}

test "the filter keeps matching headings and the ones they are under" {
    const gpa = std.testing.allocator;
    const d = try dm.parse(gpa, "# Breads\n\n## Rye\n\n## Wheat\n\n# Soups\n\n## Rye soup\n\n# Cakes\n", .github);
    defer d.deinit();
    const c = try Contents.create(gpa);
    defer {
        c.widget().destroy();
        c.destroy();
    }
    try c.filter_box.setText("rye");
    c.build(d);
    const roots = c.tree.childrenOf(null);
    try std.testing.expectEqual(@as(usize, 2), roots.len);
    try std.testing.expectEqualStrings("Breads", roots[0].text);
    try std.testing.expectEqual(@as(usize, 1), roots[0].children.items.len);
    try std.testing.expectEqualStrings("Rye soup", roots[1].children.items[0].text);
    try std.testing.expectEqual(@as(usize, 4), c.nodes.items.len);
    try c.filter_box.setText("nothing like it");
    c.build(d);
    try std.testing.expectEqual(@as(usize, 0), c.nodes.items.len);
    try std.testing.expectEqualStrings("No headings match", c.empty.text());
}
