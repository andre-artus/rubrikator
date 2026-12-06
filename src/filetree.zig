//! The Files tab: the opened folder as a tree (subfolders, then Markdown files, in
//! Explorer's order). Folders fill in when first opened. The current document is revealed
//! and selected; a click on a file opens it. Up (Alt+Up) re-roots the tree at the parent
//! folder, past the opened one. Expand all opens every folder (at most `expand_limit`).
//!
//! The filter box (Ctrl+P) filters the tree in place: the Markdown files under the top
//! folder that match (`files.scoreMatch`), with their folders, all expanded, the best match
//! selected. Up/Down move through the matches, Enter opens one, Esc clears the filter and
//! brings back the folders that were open before.

const std = @import("std");
const lt = @import("lattice");
const w = @import("win32.zig");
const files = @import("files.zig");
const expanded = @import("expanded.zig");
const mdscan = @import("mdscan.zig");
const util = @import("util.zig");

/// What a node stands for (its `tag` points at one).
const Item = struct {
    path: [:0]u16,
    dir: bool,
};

pub const FileTree = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    root: *lt.Grid,
    up: *lt.Widget,
    crumb: *lt.Label,
    tree: *lt.TreeView,
    empty: *lt.Label,
    filter_box: *lt.TextBox,
    /// The wiki index (owned by the app): the filter searches it.
    index: ?*files.Index = null,
    /// The folders open before filtering (restored when the filter is cleared).
    saved_open: std.ArrayList([:0]u16) = .empty,
    /// Remembers which folders were expanded under each top folder (the "remember" extra).
    memory: ?*expanded.Store = null,
    /// View > Files > Only folders with Markdown: folders with none beneath them are
    /// hidden once the scanner has looked (needs `platform`).
    only_markdown: bool = false,
    platform: ?*lt.Platform = null,
    scanner: ?*mdscan.Scanner = null,
    /// Bumped whenever the tree is cleared, so answers about old nodes are dropped.
    gen: u32 = 0,
    /// Folders found to have no Markdown (not shown; asked again after a change on disk).
    no_markdown: std.ArrayList([:0]u16) = .empty,
    filtering: bool = false,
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

    pub fn create(gpa: std.mem.Allocator, io: std.Io) !*FileTree {
        const self = try gpa.create(FileTree);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .io = io, .root = undefined, .up = undefined, .crumb = undefined, .tree = undefined, .empty = undefined, .filter_box = undefined };
        self.up = try lt.ToolBar.iconButton(gpa, lt.icons.up, "Up a folder (Alt+Up)", .of(FileTree, self, onUp));
        self.up.layout.col = 0;
        self.crumb = try lt.Label.create(gpa, .{ .text = "", .ellipsis = true, .variant = .muted, .layout = .{ .col = 1, .align_y = .center, .margin = .{ .left = 4 } } });
        const head = try lt.Grid.create(gpa, .{ .columns = &.{ .auto, .fill }, .children = &.{ self.up, self.crumb.widget() }, .layout = .{ .row = 0, .padding = .{ .left = 4, .right = 8, .top = 2, .bottom = 2 } } });
        self.filter_box = try lt.TextBox.create(gpa, .{
            .placeholder = "Filter files (Ctrl+P)",
            .icon = lt.icons.filter,
            .clearable = true,
            .on_change = .of(FileTree, self, onFilterChange),
            .on_submit = .of(FileTree, self, onFilterSubmit),
            .layout = .{ .row = 1, .margin = .{ .left = 6, .right = 6, .bottom = 4 } },
        });
        try self.filter_box.widget().setAccessibleName("Filter files");
        self.tree = try lt.TreeView.create(gpa, .{
            .on_select = .of(FileTree, self, onSelect),
            .on_activate = .of(FileTree, self, onActivate),
            .on_expand = .of(FileTree, self, onExpand),
            .layout = .{ .row = 2 },
        });
        try self.tree.widget().setAccessibleName("Files");
        self.empty = try lt.Label.create(gpa, .{ .text = "No folder open", .variant = .muted, .layout = .{ .row = 2, .align_x = .center, .align_y = .center } });
        self.root = try lt.Grid.create(gpa, .{ .rows = &.{ .auto, .auto, .fill }, .children = &.{ head.widget(), self.filter_box.widget(), self.tree.widget(), self.empty.widget() } });
        self.tree.widget().setVisible(false);
        self.up.setEnabled(false);
        return self;
    }

    pub fn destroy(self: *FileTree) void {
        self.stopScanner();
        self.forgetNoMarkdown();
        self.no_markdown.deinit(self.gpa);
        self.clearSaved();
        self.saved_open.deinit(self.gpa);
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
        self.openDir(dir, false);
    }

    fn openDir(self: *FileTree, dir: []const u16, notify_root: bool) void {
        const p = files.trimSlash(dir);
        if (p.len == 0 or p.len >= self.dir.len) return;
        self.rememberExpanded();
        self.clearSaved();
        @memcpy(self.dir[0..p.len], p);
        self.dir_len = p.len;
        if (notify_root) self.on_root.call(self);
        self.rebuild();
        self.restoreExpanded();
    }

    /// Puts what's expanded under the top folder in `memory` (before re-rooting, and when
    /// the window closes).
    pub fn rememberExpanded(self: *FileTree) void {
        const m = self.memory orelse return;
        if (!self.hasFolder() or self.filtering) return;
        self.clearSaved();
        self.saveOpen(null);
        const root_u8 = util.wideToUtf8Alloc(self.gpa, self.folder()) catch {
            self.clearSaved();
            return;
        };
        defer self.gpa.free(root_u8);
        var u8_paths: std.ArrayList([]u8) = .empty;
        defer {
            for (u8_paths.items) |p| self.gpa.free(p);
            u8_paths.deinit(self.gpa);
        }
        for (self.saved_open.items) |p16| {
            const p8 = util.wideToUtf8Alloc(self.gpa, p16) catch continue;
            u8_paths.append(self.gpa, p8) catch self.gpa.free(p8);
        }
        const paths: []const []const u8 = @ptrCast(u8_paths.items);
        m.remember(root_u8, paths);
        self.clearSaved();
    }

    /// Expands the folders `memory` has for the top folder.
    fn restoreExpanded(self: *FileTree) void {
        const m = self.memory orelse return;
        if (self.filtering) return;
        const root_u8 = util.wideToUtf8Alloc(self.gpa, self.folder()) catch return;
        defer self.gpa.free(root_u8);
        const r = m.lookup(root_u8) orelse return;
        self.clearSaved();
        const root = self.folder();
        for (r.rels.items) |rel_u8| {
            var rel_wp = util.WidePath.init(self.gpa, rel_u8) catch continue;
            defer rel_wp.deinit(self.gpa);
            const rel = rel_wp.slice();
            const sep: usize = if (root[root.len - 1] == '\\') 0 else 1;
            const full = self.gpa.allocSentinel(u16, root.len + sep + rel.len, 0) catch break;
            @memcpy(full[0..root.len], root);
            if (sep == 1) full[root.len] = '\\';
            @memcpy(full[root.len + sep ..], rel);
            self.saved_open.append(self.gpa, full) catch {
                self.gpa.free(full);
                break;
            };
        }
        {
            self.syncing = true;
            defer self.syncing = false;
            self.restoreOpen(null);
        }
        self.clearSaved();
        self.revealCurrent();
    }

    /// Clears the remembered current document (when a folder opens with no document).
    pub fn clearCurrent(self: *FileTree) void {
        self.current_len = 0;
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
            self.openDir(buf[0..parent.len], true);
        } else self.revealCurrent();
    }

    /// Reads the top folder again (keeping what was expanded is the "remember" extra's job).
    pub fn rebuild(self: *FileTree) void {
        self.up.setEnabled(files.parentOf(self.folder()) != null);
        // The folder's name; the whole path in its tooltip.
        const full = util.utf16ToUtf8Buf(self.folder(), &self.crumb_buf);
        self.crumb.widget().setTooltip(full) catch {};
        var nbuf: [512]u8 = undefined;
        self.crumb.setText(util.utf16ToUtf8Buf(files.lastSegment(self.folder()), &nbuf)) catch {};
        if (self.filtering) return self.applyFilter();
        self.syncing = true;
        defer self.syncing = false;
        self.clearTree();
        self.fillChildren(null, self.folder());
        const any = self.tree.childrenOf(null).len > 0;
        self.tree.widget().setVisible(any);
        self.empty.setText(if (!self.hasFolder()) "No folder open" else "No Markdown files here") catch {};
        self.empty.widget().setVisible(!any);
        self.revealCurrent();
    }

    /// Reads the folders again after a change on disk, keeping what was expanded (and the
    /// filter's matches, which come from the index, while filtering).
    pub fn refresh(self: *FileTree) void {
        if (!self.hasFolder()) return;
        if (self.filtering) return self.applyFilter();
        self.clearSaved();
        self.saveOpen(null);
        self.rebuild();
        {
            self.syncing = true;
            defer self.syncing = false;
            self.restoreOpen(null);
        }
        self.clearSaved();
        self.revealCurrent();
    }

    fn addNode(self: *FileTree, parent: ?*lt.TreeNode, path: []const u16, name: []const u16, dir: bool) ?*lt.TreeNode {
        const item = self.gpa.create(Item) catch return null;
        item.* = .{ .path = self.gpa.dupeSentinel(u16, path, 0) catch {
            self.gpa.destroy(item);
            return null;
        }, .dir = dir };
        self.items.append(self.gpa, item) catch {
            self.gpa.free(item.path);
            self.gpa.destroy(item);
            return null;
        };
        var nbuf: [1024]u8 = undefined;
        const node = self.tree.add(parent, util.utf16ToUtf8Buf(name, &nbuf)) catch return null;
        node.tag = @intFromPtr(item);
        if (dir) {
            self.tree.setIcon(node, lt.icons.folder, lt.icons.folder_open);
        } else self.tree.setIcon(node, lt.icons.page, null);
        return node;
    }

    fn clearTree(self: *FileTree) void {
        self.gen +%= 1;
        if (self.scanner) |sc| sc.clear();
        self.tree.clear();
        self.freeItems();
    }

    fn fillChildren(self: *FileTree, parent: ?*lt.TreeNode, dir: []const u16) void {
        const entries = files.list(self.gpa, dir) catch return;
        defer files.freeList(self.gpa, entries);
        const scan = if (self.only_markdown and !self.filtering) self.ensureScanner() else null;
        for (entries) |e| {
            var pbuf: [util.max_path]u16 = undefined;
            const full = files.join(dir, e.name, &pbuf) orelse continue;
            if (e.dir and scan != null and self.knownEmpty(full) and !self.leadsToCurrent(full)) {
                // Hidden; asked again in case Markdown arrived (then the tree is refreshed).
                scan.?.push(self.gen, 0, full);
                continue;
            }
            const node = self.addNode(parent, full, e.name, e.dir) orelse return;
            node.lazy = e.dir;
            if (e.dir) if (scan) |sc| sc.push(self.gen, 1, full);
        }
    }

    // ------------------------------------------------------------ only folders with Markdown

    /// Turns "only folders with Markdown" on or off and reads the tree again.
    pub fn setOnlyMarkdown(self: *FileTree, on: bool) void {
        if (self.only_markdown == on) return;
        self.only_markdown = on;
        if (!on) self.forgetNoMarkdown();
        self.refresh();
    }

    pub fn stopScanner(self: *FileTree) void {
        if (self.scanner) |sc| sc.destroy();
        self.scanner = null;
    }

    fn ensureScanner(self: *FileTree) ?*mdscan.Scanner {
        if (self.scanner) |sc| return sc;
        const p = self.platform orelse return null;
        self.scanner = mdscan.Scanner.create(self.gpa, self.io, p, .{ .ctx = self, .func = onScanned }) catch null;
        return self.scanner;
    }

    fn forgetNoMarkdown(self: *FileTree) void {
        for (self.no_markdown.items) |p| self.gpa.free(p);
        self.no_markdown.clearRetainingCapacity();
    }

    fn knownEmpty(self: *const FileTree, path: []const u16) bool {
        for (self.no_markdown.items) |p| if (util.eqlPath(p, path)) return true;
        return false;
    }

    /// The selected row's file or folder (what its context menu acts on).
    pub fn selectedItem(self: *const FileTree) ?struct { path: [:0]const u16, dir: bool } {
        const n = self.tree.selected orelse return null;
        const it = itemOf(n);
        return .{ .path = it.path, .dir = it.dir };
    }

    /// Opens the selected file (as a click does).
    pub fn openSelected(self: *FileTree) void {
        const n = self.tree.selected orelse return;
        const it = itemOf(n);
        if (it.dir) return self.tree.setExpanded(n, true);
        self.chosen = it.path;
        self.on_open.call(self);
    }

    pub fn expandSelected(self: *FileTree) void {
        const n = self.tree.selected orelse return;
        _ = self.tree.expandAll(n, .{ .max_nodes = 2000 });
    }

    pub fn collapseSelected(self: *FileTree) void {
        const n = self.tree.selected orelse return;
        self.tree.collapseAll(n);
    }

    /// The row showing `path`, if it's in the tree.
    fn findNode(self: *FileTree, path: []const u16) ?*lt.TreeNode {
        var parent: ?*lt.TreeNode = null;
        while (true) {
            var next: ?*lt.TreeNode = null;
            for (self.tree.childrenOf(parent)) |n| {
                const it = itemOf(n);
                if (util.eqlPath(it.path, path)) return n;
                if (it.dir and files.isUnder(path, it.path)) {
                    next = n;
                    break;
                }
            }
            parent = next orelse return null;
        }
    }

    /// The current document is in this folder (never hidden).
    fn leadsToCurrent(self: *const FileTree, path: []const u16) bool {
        return self.current_len > 0 and files.isUnder(self.current[0..self.current_len], path);
    }

    fn onScanned(ctx: *anyopaque, r: mdscan.Result) void {
        const self: *FileTree = @ptrCast(@alignCast(ctx));
        if (r.gen != self.gen or !self.only_markdown or self.filtering) return;
        if (r.has_markdown) {
            if (r.tag != 0) return;
            // A hidden folder has Markdown now.
            for (self.no_markdown.items, 0..) |p, i| if (util.eqlPath(p, r.path)) {
                self.gpa.free(self.no_markdown.swapRemove(i));
                break;
            };
            return self.refresh();
        }
        if (!self.knownEmpty(r.path)) {
            const copy = self.gpa.dupeSentinel(u16, r.path, 0) catch return;
            self.no_markdown.append(self.gpa, copy) catch self.gpa.free(copy);
        }
        if (r.tag == 0 or self.leadsToCurrent(r.path)) return;
        // Looked up by path: it may have gone with a folder above it.
        const node = self.findNode(r.path) orelse return;
        // Never the selected row or a folder on the way to it.
        if (self.tree.selected) |sel| {
            var cur: ?*lt.TreeNode = sel;
            while (cur) |c| : (cur = c.parent) if (c == node) return;
        }
        self.syncing = true;
        defer self.syncing = false;
        self.tree.remove(node);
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
        // A right click selects for the context menu, which decides what to do.
        if (self.syncing or t.context_click) return;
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
        self.openDir(buf[0..parent.len], true);
    }

    fn onUp(self: *FileTree, _: *lt.Button) void {
        self.goUp();
    }

    // ------------------------------------------------------------ filter (Ctrl+P)

    /// Ctrl+P: puts the caret in the filter box, its text selected.
    pub fn focusFilter(self: *FileTree, ui: *lt.Ui) void {
        ui.setFocus(self.filter_box.widget());
        self.filter_box.selectAll();
    }

    /// Esc in the filter box: clears it. False when it was already empty.
    pub fn clearFilter(self: *FileTree) bool {
        if (self.filter_box.text().len == 0) return false;
        self.filter_box.clear();
        return true;
    }

    fn clearSaved(self: *FileTree) void {
        for (self.saved_open.items) |p| self.gpa.free(p);
        self.saved_open.clearRetainingCapacity();
    }

    fn saveOpen(self: *FileTree, parent: ?*lt.TreeNode) void {
        for (self.tree.childrenOf(parent)) |n| if (n.expanded) {
            const p = self.gpa.dupeSentinel(u16, itemOf(n).path, 0) catch return;
            self.saved_open.append(self.gpa, p) catch return self.gpa.free(p);
            self.saveOpen(n);
        };
    }

    fn restoreOpen(self: *FileTree, parent: ?*lt.TreeNode) void {
        for (self.tree.childrenOf(parent)) |n| {
            const it = itemOf(n);
            if (!it.dir) continue;
            for (self.saved_open.items) |p| if (util.eqlPath(p, it.path)) {
                self.tree.setExpanded(n, true);
                self.restoreOpen(n);
                break;
            };
        }
    }

    fn onFilterChange(self: *FileTree, tb: *lt.TextBox) void {
        const on = std.mem.trim(u8, tb.text(), " \t\r\n").len > 0;
        if (on and !self.filtering) {
            self.clearSaved();
            self.saveOpen(null);
        }
        if (!on and self.filtering) {
            self.filtering = false;
            self.rebuild();
            self.syncing = true;
            defer self.syncing = false;
            self.restoreOpen(null);
            self.revealCurrent();
            return;
        }
        self.filtering = on;
        if (on) self.applyFilter();
    }

    const Match = struct { entry: *const files.IndexEntry, score: i32 };

    /// Rebuilds the tree from the index: matches, with their folders, all open.
    fn applyFilter(self: *FileTree) void {
        self.syncing = true;
        defer self.syncing = false;
        self.clearTree();
        const index = self.index orelse return;
        index.ensure(5000);
        var q16: [256]u16 = undefined;
        const query = util.utf8ToUtf16z(self.filter_box.text(), &q16) orelse {
            self.tree.widget().setVisible(false);
            self.empty.setText("No matching files") catch {};
            self.empty.widget().setVisible(true);
            return;
        };
        var matches: std.ArrayList(Match) = .empty;
        defer matches.deinit(self.gpa);
        for (index.entries.items) |*e| if (files.scoreMatch(e.name, e.rel, query)) |sc| {
            matches.append(self.gpa, .{ .entry = e, .score = sc }) catch break;
        };
        // The best 200, shown in path order.
        std.mem.sort(Match, matches.items, {}, byScore);
        if (matches.items.len > max_matches) matches.shrinkRetainingCapacity(max_matches);
        const best: ?*const files.IndexEntry = if (matches.items.len > 0) matches.items[0].entry else null;
        std.mem.sort(Match, matches.items, {}, byPath);
        var best_node: ?*lt.TreeNode = null;
        for (matches.items) |m| {
            const node = self.addMatch(index.rootPath(), m.entry) orelse continue;
            if (m.entry == best) best_node = node;
        }
        _ = self.tree.expandAll(null, .{});
        const any = matches.items.len > 0;
        self.tree.widget().setVisible(any);
        self.empty.setText("No matching files") catch {};
        self.empty.widget().setVisible(!any);
        if (best_node) |b| self.tree.select(b);
    }

    const max_matches = 200;

    fn byScore(_: void, a: Match, b: Match) bool {
        return a.score > b.score;
    }

    fn byPath(_: void, a: Match, b: Match) bool {
        return w.StrCmpLogicalW(a.entry.path.ptr, b.entry.path.ptr) < 0;
    }

    /// Adds a matching file under its folders (made as needed).
    fn addMatch(self: *FileTree, root: []const u16, e: *const files.IndexEntry) ?*lt.TreeNode {
        var parent: ?*lt.TreeNode = null;
        var start: usize = 0;
        var i: usize = 0;
        const rel = e.rel;
        const base = if (root.len > 0 and root[root.len - 1] == '\\') root.len else root.len + 1;
        while (i <= rel.len) : (i += 1) {
            if (i < rel.len and rel[i] != '\\') continue;
            const seg = rel[start..i];
            const is_file = i == rel.len;
            if (is_file) return self.addNode(parent, e.path, seg, false);
            // The folder node, if it is already there.
            const folder_path = e.path[0 .. base + i];
            var found: ?*lt.TreeNode = null;
            for (self.tree.childrenOf(parent)) |n| if (itemOf(n).dir and util.eqlPath(itemOf(n).path, folder_path)) {
                found = n;
                break;
            };
            parent = found orelse (self.addNode(parent, folder_path, seg, true) orelse return null);
            start = i + 1;
        }
        return null;
    }

    /// Up/Down from the filter box: moves through the files shown (no opening).
    pub fn moveSelection(self: *FileTree, dir: i32) void {
        const rows = self.tree.visibleRows();
        if (rows.len == 0) return;
        var i: isize = -1;
        if (self.tree.selected) |s| for (rows, 0..) |r, k| if (r == s) {
            i = @intCast(k);
            break;
        };
        var k = i;
        while (true) {
            k += dir;
            if (k < 0 or k >= rows.len) return;
            if (!itemOf(rows[@intCast(k)]).dir) break;
        }
        self.syncing = true;
        defer self.syncing = false;
        self.tree.select(rows[@intCast(k)]);
    }

    /// Enter in the filter box: opens the selected file.
    fn onFilterSubmit(self: *FileTree, _: *lt.TextBox) void {
        const node = self.tree.selected orelse return;
        const it = itemOf(node);
        if (it.dir) return;
        self.chosen = it.path;
        self.on_open.call(self);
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
