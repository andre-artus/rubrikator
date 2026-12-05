//! Recent folders and files: the two lists (12 each, kept in HKCU), the File ▸ Recent
//! folders / Recent files submenus, the toolbar's Recent popup (Ctrl+R) and the welcome
//! screen shown while nothing is open. Entries that no longer exist are greyed out.

const std = @import("std");
const lt = @import("lattice");
const w = @import("win32.zig");
const util = @import("util.zig");
const mru = @import("mru.zig");

pub const settings_key = w.L("Software\\rubrikator");
const folders_value = w.L("RecentFolders");
const files_value = w.L("RecentFiles");

pub const Recent = struct {
    gpa: std.mem.Allocator,
    folders: mru.List = .{},
    files: mru.List = .{},
    folders_menu: *lt.Menu = undefined,
    files_menu: *lt.Menu = undefined,
    popup: *lt.ContextMenu = undefined,
    /// The welcome screen: a title, a hint and the recent entries.
    welcome: *lt.Grid = undefined,
    list_title: *lt.Label = undefined,
    list: *lt.ListBox = undefined,
    /// The welcome list's rows (folders, then files), UTF-8.
    rows: std.ArrayList([]u8) = .empty,
    /// What `on_open` is asked to open.
    chosen_kind: mru.ItemKind = .folder,
    chosen: [:0]const u16 = w.L(""),
    chosen_buf: [util.max_path]u16 = undefined,
    on_open: lt.Callback(*Recent) = .none,

    pub fn create(gpa: std.mem.Allocator, hint: []const u8) !*Recent {
        const self = try gpa.create(Recent);
        self.* = .{ .gpa = gpa };
        mru.loadRegistry(gpa, settings_key, folders_value, &self.folders);
        mru.loadRegistry(gpa, settings_key, files_value, &self.files);
        self.popup = try lt.ContextMenu.create(gpa);

        const title = try lt.Label.create(gpa, .{ .text = "rubrikator", .variant = .title, .layout = .{ .row = 0 } });
        const sub = try lt.Label.create(gpa, .{ .text = hint, .variant = .muted, .layout = .{ .row = 1 } });
        self.list_title = try lt.Label.create(gpa, .{ .text = "Recent", .variant = .subtitle, .layout = .{ .row = 2, .padding = .{ .top = 16 } } });
        self.list = try lt.ListBox.create(gpa, .{
            .source = .ofIcons(Recent, self, rowCount, rowText, rowIcon),
            .visible_rows = 12,
            .on_activate = .of(Recent, self, onRowActivated),
            .layout = .{ .row = 3, .max_width = 720, .align_x = .start, .align_y = .start },
        });
        try self.list.widget().setAccessibleName("Recent folders and files");
        self.welcome = try lt.Grid.create(gpa, .{
            .rows = &.{ .auto, .auto, .auto, .fill },
            .row_spacing = 6,
            .children = &.{ title.widget(), sub.widget(), self.list_title.widget(), self.list.widget() },
            .layout = .{ .row = 2, .padding = .{ .left = 40, .right = 40, .top = 32, .bottom = 24 } },
        });
        return self;
    }

    /// After the widgets are gone (the popup must outlive what it is attached to).
    pub fn destroy(self: *Recent) void {
        self.freeRows();
        self.rows.deinit(self.gpa);
        self.folders.deinit(self.gpa);
        self.files.deinit(self.gpa);
        self.popup.destroy();
        self.gpa.destroy(self);
    }

    pub fn widget(self: *Recent) *lt.Widget {
        return self.welcome.widget();
    }

    /// Puts a folder or a file at the top of its list and saves the list.
    pub fn record(self: *Recent, kind: mru.ItemKind, path: []const u16) void {
        const list, const value = self.pick(kind);
        if (!list.record(self.gpa, path)) return;
        mru.saveRegistry(self.gpa, settings_key, value, list);
        self.rebuild();
    }

    fn pick(self: *Recent, kind: mru.ItemKind) struct { *mru.List, [:0]const u16 } {
        return switch (kind) {
            .folder => .{ &self.folders, folders_value },
            .file => .{ &self.files, files_value },
        };
    }

    pub fn clear(self: *Recent) void {
        self.folders.clear(self.gpa);
        self.files.clear(self.gpa);
        mru.saveRegistry(self.gpa, settings_key, folders_value, &self.folders);
        mru.saveRegistry(self.gpa, settings_key, files_value, &self.files);
        self.rebuild();
    }

    pub fn count(self: *const Recent) usize {
        return self.folders.items.items.len + self.files.items.items.len;
    }

    /// Fills the submenus, the popup and the welcome list again (call while they're closed;
    /// the app posts it after a menu click).
    pub fn rebuild(self: *Recent) void {
        mru.refreshExists(&self.folders, true);
        mru.refreshExists(&self.files, false);
        self.folders_menu.clear();
        self.files_menu.clear();
        self.popup.menu.clear();
        self.fillMenu(self.folders_menu, .folder) catch {};
        self.fillMenu(self.files_menu, .file) catch {};
        self.fillPopup() catch {};

        self.freeRows();
        for ([_]mru.ItemKind{ .folder, .file }) |kind| {
            const list, _ = self.pick(kind);
            for (list.items.items) |e| {
                const row = self.label(e.path, false) catch continue;
                self.rows.append(self.gpa, row) catch self.gpa.free(row);
            }
        }
        self.list.itemsChanged();
        const any = self.rows.items.len > 0;
        self.list.widget().setVisible(any);
        self.list_title.widget().setVisible(any);
    }

    fn freeRows(self: *Recent) void {
        for (self.rows.items) |r| self.gpa.free(r);
        self.rows.clearRetainingCapacity();
    }

    fn fillMenu(self: *Recent, menu: *lt.Menu, kind: mru.ItemKind) !void {
        const list, _ = self.pick(kind);
        if (list.items.items.len == 0) {
            _ = try menu.add(.{ .text = "(none)", .enabled = false });
        }
        for (list.items.items, 0..) |e, i| try self.addItem(menu, kind, e, i);
        try menu.addSeparator();
        _ = try menu.add(.{ .text = "&Clear recent", .icon = lt.icons.delete, .on_click = .of(Recent, self, onClear), .enabled = self.count() > 0 });
    }

    fn fillPopup(self: *Recent) !void {
        const m = self.popup.menu;
        if (self.count() == 0) {
            _ = try m.add(.{ .text = "No recent folders or files", .enabled = false });
            return;
        }
        for (self.folders.items.items, 0..) |e, i| try self.addItem(m, .folder, e, i);
        if (self.folders.items.items.len > 0 and self.files.items.items.len > 0) try m.addSeparator();
        for (self.files.items.items, 0..) |e, i| try self.addItem(m, .file, e, i);
        try m.addSeparator();
        _ = try m.add(.{ .text = "&Clear recent", .icon = lt.icons.delete, .on_click = .of(Recent, self, onClear) });
    }

    fn addItem(self: *Recent, menu: *lt.Menu, kind: mru.ItemKind, e: mru.Entry, i: usize) !void {
        const text = try self.label(e.path, true);
        defer self.gpa.free(text);
        _ = try menu.add(.{
            .text = text,
            .icon = if (kind == .folder) lt.icons.folder else lt.icons.page,
            .enabled = e.exists,
            .tag = i | (@as(usize, @intFromEnum(kind)) << 16),
            .on_click = .of(Recent, self, onItem),
        });
    }

    /// "name — parent" in UTF-8; for a menu, "&" doubled so it isn't an access key.
    fn label(self: *Recent, path: []const u16, menu: bool) ![]u8 {
        const parts = mru.splitDisplay(path);
        var pbuf: [80]u16 = undefined;
        const parent = mru.truncateParent(parts.parent, 60, &pbuf);
        var nb: [600]u8 = undefined;
        var pb: [400]u8 = undefined;
        const name = util.utf16ToUtf8Buf(parts.name, &nb);
        const par = util.utf16ToUtf8Buf(parent, &pb);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.gpa);
        try appendText(self.gpa, &out, name, menu);
        if (par.len > 0) {
            try out.appendSlice(self.gpa, "  \u{2014}  ");
            try appendText(self.gpa, &out, par, menu);
        }
        return out.toOwnedSlice(self.gpa);
    }

    fn appendText(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8, menu: bool) !void {
        for (s) |c| {
            if (menu and c == '&') try out.append(gpa, '&');
            try out.append(gpa, c);
        }
    }

    /// Opens the popup under `button` (Ctrl+R or the toolbar button).
    pub fn showPopup(self: *Recent, button: *lt.Widget) void {
        self.rebuild();
        const o = button.absoluteOrigin();
        self.popup.showAt(button, .{ .x = o.x, .y = o.y + button.bounds.h });
    }

    fn choose(self: *Recent, kind: mru.ItemKind, i: usize) void {
        const list, _ = self.pick(kind);
        if (i >= list.items.items.len) return;
        const p = list.items.items[i].path;
        if (p.len >= self.chosen_buf.len) return;
        @memcpy(self.chosen_buf[0..p.len], p);
        self.chosen_buf[p.len] = 0;
        self.chosen = self.chosen_buf[0..p.len :0];
        self.chosen_kind = kind;
        self.on_open.call(self);
    }

    fn onItem(self: *Recent, it: *lt.MenuItem) void {
        self.choose(@enumFromInt(it.tag >> 16), it.tag & 0xFFFF);
    }

    fn onClear(self: *Recent, _: *lt.MenuItem) void {
        self.clear();
    }

    fn onRowActivated(self: *Recent, l: *lt.ListBox) void {
        const i = l.selectedIndex() orelse return;
        const nf = self.folders.items.items.len;
        if (i < nf) self.choose(.folder, i) else self.choose(.file, i - nf);
    }

    fn rowCount(self: *Recent) usize {
        return self.rows.items.len;
    }
    fn rowText(self: *Recent, i: usize) []const u8 {
        return self.rows.items[i];
    }
    fn rowIcon(self: *Recent, i: usize) ?lt.Icon {
        return if (i < self.folders.items.items.len) lt.icons.folder else lt.icons.page;
    }
};

test "recent labels double ampersands for menus" {
    var r: Recent = .{ .gpa = std.testing.allocator };
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    const m = try r.label(L("C:\\Notes & Co\\a&b.md"), true);
    defer std.testing.allocator.free(m);
    try std.testing.expectEqualStrings("a&&b.md  \u{2014}  C:\\Notes && Co", m);
    const plain = try r.label(L("C:\\Notes & Co\\a&b.md"), false);
    defer std.testing.allocator.free(plain);
    try std.testing.expectEqualStrings("a&b.md  \u{2014}  C:\\Notes & Co", plain);
}
