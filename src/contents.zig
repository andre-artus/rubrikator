//! The Contents tab: the document's headings as a tree nested by level. The section at the
//! top of the view is selected as the document scrolls (without expanding what the user
//! collapsed); a click goes to a heading and keeps it selected until the view scrolls again
//! (near the end of a document the jump can't bring it to the top). Expand all / Collapse
//! all act on the whole tree.

const std = @import("std");
const lt = @import("lattice");
const dm = @import("doc.zig");
const util = @import("util.zig");

pub const Contents = struct {
    gpa: std.mem.Allocator,
    tree: *lt.TreeView,
    empty: *lt.Label,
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
    go_block: u32 = 0,

    pub fn create(gpa: std.mem.Allocator) !*Contents {
        const self = try gpa.create(Contents);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .tree = undefined, .empty = undefined, .root = undefined };
        self.tree = try lt.TreeView.create(gpa, .{
            .on_select = .of(Contents, self, onSelect),
            .on_activate = .of(Contents, self, onActivate),
            .layout = .{ .row = 0 },
        });
        errdefer self.tree.widget().destroy();
        try self.tree.widget().setAccessibleName("Contents");
        self.empty = try lt.Label.create(gpa, .{ .text = "No headings", .variant = .muted, .layout = .{ .row = 0, .align_x = .center, .align_y = .center } });
        errdefer self.empty.widget().destroy();
        self.root = try lt.Grid.create(gpa, .{ .rows = &.{.fill}, .children = &.{ self.tree.widget(), self.empty.widget() } });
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
        self.syncing = true;
        defer self.syncing = false;
        self.tree.clear();
        self.nodes.clearRetainingCapacity();
        self.current = null;
        self.pin = null;
        if (doc) |d| self.fill(d) catch {};
        const any = self.nodes.items.len > 0;
        self.tree.widget().setVisible(any);
        self.empty.widget().setVisible(!any);
        _ = self.tree.expandAll(null, .{});
    }

    fn fill(self: *Contents, d: *const dm.Doc) !void {
        // Parents by level: a heading goes under the nearest earlier heading of a lower level.
        var stack: [7]?*lt.TreeNode = @splat(null);
        for (d.blocks.items, 0..) |b, i| {
            if (b.kind != .heading) continue;
            const level: usize = @min(@max(b.level, 1), 6);
            var parent: ?*lt.TreeNode = null;
            var l = level - 1;
            while (l >= 1) : (l -= 1) if (stack[l]) |p| {
                parent = p;
                break;
            };
            var wbuf: [512]u16 = undefined;
            const text16 = std.mem.trim(u16, d.plainText(b, &wbuf), &.{ ' ', 0x2028 });
            var buf: [1024]u8 = undefined;
            const text = util.utf16ToUtf8Buf(text16, &buf);
            const node = try self.tree.add(parent, if (text.len > 0) text else "(untitled)");
            node.tag = i;
            try self.nodes.append(self.gpa, node);
            stack[level] = node;
            for (stack[level + 1 ..]) |*s| s.* = null;
        }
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
        if (self.syncing) return;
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
