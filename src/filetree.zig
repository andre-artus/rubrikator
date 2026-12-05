//! The Files tab: the opened folder as a tree (subfolders, then Markdown files, in
//! Explorer's order). Folders fill in when first opened. The current document is revealed
//! and selected; a click on a file opens it. Up (Alt+Up) re-roots the tree at the parent
//! folder, past the opened one. Expand all opens every folder (at most `expand_limit`).

const std = @import("std");
const lt = @import("lattice");
const w = @import("win32.zig");
const files = @import("files.zig");
const util = @import("util.zig");

/// What a node stands for (its `tag` points at one).
const Item = struct {
    path: [:0]u16,
    dir: bool,
};

pub const FileTree = struct {
    gpa: std.mem.Allocator,
    root: *lt.Grid,
    up: *lt.Widget,
    crumb: *lt.Label,
    tree: *lt.TreeView,
    empty: *lt.Label,
    items: std.ArrayList(*Item) = .empty,
    /// The folder at the top of the tree (no trailing backslash, except "C:\").
    dir: [util.max_path]u16 = undefined,
    dir_len: usize = 0,
    /// The current document, revealed when the tree is (re)built.
    current: [util.max_path]u16 = undefined,
    current_len: usize = 0,
    syncing: bool = false,
    crumb_buf: [1024]u8 = undefined,
    /// A file was chosen (`chosen`, valid during the call).
    on_open: lt.Callback(*FileTree) = .none,
    chosen: [:0]const u16 = &.{},
    /// The top folder changed (Up): the app re-roots the wiki index with it.
    on_root: lt.Callback(*FileTree) = .none,

    pub const expand_limit: lt.TreeView.ExpandLimit = .{ .max_depth = files.Index.max_depth, .max_nodes = 2000 };

    pub fn create(gpa: std.mem.Allocator) !*FileTree {
        const self = try gpa.create(FileTree);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .root = undefined, .up = undefined, .crumb = undefined, .tree = undefined, .empty = undefined };
        self.up = try lt.ToolBar.iconButton(gpa, lt.icons.up, "Up a folder (Alt+Up)", .of(FileTree, self, onUp));
        self.up.layout.col = 0;
        self.crumb = try lt.Label.create(gpa, .{ .text = "", .ellipsis = true, .variant = .muted, .layout = .{ .col = 1, .align_y = .center, .margin = .{ .left = 4 } } });
        const head = try lt.Grid.create(gpa, .{ .columns = &.{ .auto, .fill }, .children = &.{ self.up, self.crumb.widget() }, .layout = .{ .row = 0, .padding = .{ .left = 4, .right = 8, .top = 2, .bottom = 2 } } });
        self.tree = try lt.TreeView.create(gpa, .{
            .on_select = .of(FileTree, self, onSelect),
            .on_activate = .of(FileTree, self, onActivate),
            .on_expand = .of(FileTree, self, onExpand),
            .layout = .{ .row = 1 },
        });
        try self.tree.widget().setAccessibleName("Files");
        self.empty = try lt.Label.create(gpa, .{ .text = "No folder open", .variant = .muted, .layout = .{ .row = 1, .align_x = .center, .align_y = .center } });
        self.root = try lt.Grid.create(gpa, .{ .rows = &.{ .auto, .fill }, .children = &.{ head.widget(), self.tree.widget(), self.empty.widget() } });
        self.tree.widget().setVisible(false);
        self.up.setEnabled(false);
        return self;
    }

    pub fn destroy(self: *FileTree) void {
        self.freeItems();
        self.items.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    pub fn widget(self: *FileTree) *lt.Widget {
        return self.root.widget();
    }

    pub fn hasFolder(self: *const FileTree) bool {
        return self.dir_len > 0;
    }

    pub fn folder(self: *const FileTree) []const u16 {
        return self.dir[0..self.dir_len];
    }

    fn freeItems(self: *FileTree) void {
        for (self.items.items) |it| {
            self.gpa.free(it.path);
            self.gpa.destroy(it);
        }
        self.items.clearRetainingCapacity();
    }

    fn itemOf(node: *const lt.TreeNode) *Item {
        return @ptrFromInt(node.tag);
    }

    /// Shows `dir` at the top of the tree.
    pub fn open(self: *FileTree, dir: []const u16) void {
        const p = files.trimSlash(dir);
        if (p.len == 0 or p.len >= self.dir.len) return;
        @memcpy(self.dir[0..p.len], p);
        self.dir_len = p.len;
        self.rebuild();
    }

    /// Shows the folder holding `file`: within the tree if it's under the top folder, else
    /// as the new top folder. Then reveals and selects the file.
    pub fn showFile(self: *FileTree, file: []const u16) void {
        if (file.len >= self.current.len) return;
        @memcpy(self.current[0..file.len], file);
        self.current_len = file.len;
        const slash = std.mem.lastIndexOfScalar(u16, file, '\\') orelse return;
        const parent = if (slash == 2 and file.len > 2 and file[1] == ':') file[0..3] else file[0..slash];
        if (!self.hasFolder() or !files.isUnder(parent, self.folder())) {
            var buf: [util.max_path]u16 = undefined;
            @memcpy(buf[0..parent.len], parent);
            self.open(buf[0..parent.len]);
            self.on_root.call(self);
        } else self.revealCurrent();
    }

    /// Reads the top folder again (keeping what was expanded is the "remember" extra's job).
    pub fn rebuild(self: *FileTree) void {
        self.syncing = true;
        defer self.syncing = false;
        self.tree.clear();
        self.freeItems();
        self.fillChildren(null, self.folder());
        const any = self.tree.childrenOf(null).len > 0;
        self.tree.widget().setVisible(any);
        self.empty.setText(if (!self.hasFolder()) "No folder open" else "No Markdown files here") catch {};
        self.empty.widget().setVisible(!any);
        self.up.setEnabled(files.parentOf(self.folder()) != null);
        // The folder's name; the whole path in its tooltip.
        const full = util.utf16ToUtf8Buf(self.folder(), &self.crumb_buf);
        self.crumb.widget().setTooltip(full) catch {};
        var nbuf: [512]u8 = undefined;
        self.crumb.setText(util.utf16ToUtf8Buf(files.lastSegment(self.folder()), &nbuf)) catch {};
        self.revealCurrent();
    }

    fn fillChildren(self: *FileTree, parent: ?*lt.TreeNode, dir: []const u16) void {
        const entries = files.list(self.gpa, dir) catch return;
        defer files.freeList(self.gpa, entries);
        for (entries) |e| {
            var pbuf: [util.max_path]u16 = undefined;
            const full = files.join(dir, e.name, &pbuf) orelse continue;
            const item = self.gpa.create(Item) catch return;
            item.* = .{ .path = self.gpa.dupeSentinel(u16, full, 0) catch {
                self.gpa.destroy(item);
                return;
            }, .dir = e.dir };
            self.items.append(self.gpa, item) catch {
                self.gpa.free(item.path);
                self.gpa.destroy(item);
                return;
            };
            var nbuf: [1024]u8 = undefined;
            const node = self.tree.add(parent, util.utf16ToUtf8Buf(e.name, &nbuf)) catch return;
            node.tag = @intFromPtr(item);
            if (e.dir) {
                node.lazy = true;
                self.tree.setIcon(node, lt.icons.folder, lt.icons.folder_open);
            } else self.tree.setIcon(node, lt.icons.page, null);
        }
    }

    /// Expands the folders down to the current document and selects it (no callback).
    fn revealCurrent(self: *FileTree) void {
        if (self.current_len == 0 or !self.hasFolder()) return;
        const cur = self.current[0..self.current_len];
        if (!files.isUnder(cur, self.folder())) return;
        self.syncing = true;
        defer self.syncing = false;
        var parent: ?*lt.TreeNode = null;
        while (true) {
            var next: ?*lt.TreeNode = null;
            for (self.tree.childrenOf(parent)) |n| {
                const it = itemOf(n);
                if (util.eqlPath(it.path, cur)) {
                    self.tree.select(n);
                    return;
                }
                if (it.dir and files.isUnder(cur, it.path)) {
                    next = n;
                    break;
                }
            }
            const n = next orelse return;
            self.tree.setExpanded(n, true); // fills it
            parent = n;
        }
    }

    fn onExpand(self: *FileTree, t: *lt.TreeView) void {
        const node = t.expanding orelse return;
        if (!node.lazy) return;
        node.lazy = false;
        self.fillChildren(node, itemOf(node).path);
    }

    fn onSelect(self: *FileTree, t: *lt.TreeView) void {
        if (self.syncing) return;
        const node = t.selected orelse return;
        const it = itemOf(node);
        if (it.dir) return;
        self.chosen = it.path;
        self.on_open.call(self);
    }

    fn onActivate(self: *FileTree, t: *lt.TreeView) void {
        const node = t.selected orelse return;
        const it = itemOf(node);
        if (it.dir) {
            t.setExpanded(node, !node.expanded);
        } else {
            self.chosen = it.path;
            self.on_open.call(self);
        }
    }

    /// Up a folder: the parent becomes the top of the tree.
    pub fn goUp(self: *FileTree) void {
        const parent = files.parentOf(self.folder()) orelse return;
        var buf: [util.max_path]u16 = undefined;
        @memcpy(buf[0..parent.len], parent);
        self.open(buf[0..parent.len]);
        self.on_root.call(self);
    }

    fn onUp(self: *FileTree, _: *lt.Button) void {
        self.goUp();
    }

    pub fn expandAll(self: *FileTree) void {
        self.syncing = true;
        defer self.syncing = false;
        _ = self.tree.expandAll(null, expand_limit);
    }

    pub fn collapseAll(self: *FileTree) void {
        self.syncing = true;
        defer self.syncing = false;
        self.tree.collapseAll(null);
    }
};
