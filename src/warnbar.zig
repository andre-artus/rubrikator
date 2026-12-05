//! The warning bar above the document: everything the renderer couldn't do as written
//! (bad UTF-8, Markdown, math, SVG, CSS and font problems, checkbox write errors), as in
//! mdview. Collapsed, it shows a one-line summary with Copy, and Go to (one problem) or
//! Details (several). Details opens a list with a row per problem, repeats counted; a click
//! on a row goes to where it is, right-click or Ctrl+C copies rows with full paths.

const std = @import("std");
const lt = @import("lattice");
const warnings = @import("warnings.zig");

pub const Bar = struct {
    gpa: std.mem.Allocator,
    ui: ?*lt.Ui = null,
    /// The list shown (owned by the document; valid until its next `on_warnings`).
    list: ?*const warnings.List = null,
    /// The document's path, for copies (UTF-8).
    doc_path: []const u8 = "",
    panel: *lt.Panel,
    summary: *lt.Label,
    go: *lt.Button,
    details: *lt.Button,
    copy: *lt.Button,
    rows: *lt.ListBox,
    open: bool = false,
    summary_buf: [1024]u8 = undefined,
    row_buf: [1024]u8 = undefined,
    /// A row (or Go to) was clicked for a problem at block `jump_block`.
    on_jump: lt.Callback(*Bar) = .none,
    jump_block: u32 = 0,
    /// Says what was copied (or that copying failed).
    on_copied: lt.Callback([]const u8) = .none,

    /// The bar is heap-allocated: the controls' callbacks point at it.
    pub fn create(gpa: std.mem.Allocator) !*Bar {
        const self = try gpa.create(Bar);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .panel = undefined, .summary = undefined, .go = undefined, .details = undefined, .copy = undefined, .rows = undefined };
        const icon = try lt.IconView.create(gpa, .{ .icon = lt.icons.warning, .color = lt.Color.hex(0xD69E2E), .description = "Warning", .layout = .{ .col = 0, .align_y = .center, .margin = .{ .right = 8 } } });
        errdefer icon.widget().destroy();
        self.summary = try lt.Label.create(gpa, .{ .text = "", .ellipsis = true, .layout = .{ .col = 1, .align_y = .center } });
        errdefer self.summary.widget().destroy();
        self.go = try lt.Button.create(gpa, .{ .text = "Go to \u{2197}", .variant = .subtle, .on_click = .of(Bar, self, onGo), .layout = .{ .col = 2, .align_y = .center, .margin = .{ .left = 8 } } });
        errdefer self.go.widget().destroy();
        self.details = try lt.Button.create(gpa, .{ .text = "Details \u{25BE}", .variant = .subtle, .on_click = .of(Bar, self, onDetails), .layout = .{ .col = 3, .align_y = .center, .margin = .{ .left = 4 } } });
        errdefer self.details.widget().destroy();
        self.copy = try lt.Button.create(gpa, .{ .text = "Copy all", .variant = .subtle, .on_click = .of(Bar, self, onCopy), .layout = .{ .col = 4, .align_y = .center, .margin = .{ .left = 4 } } });
        errdefer self.copy.widget().destroy();
        const head = try lt.Grid.create(gpa, .{ .columns = &.{ .auto, .fill, .auto, .auto, .auto }, .children = &.{ icon.widget(), self.summary.widget(), self.go.widget(), self.details.widget(), self.copy.widget() }, .layout = .{ .row = 0 } });
        errdefer head.widget().destroy();
        self.rows = try lt.ListBox.create(gpa, .{
            .source = .of(Bar, self, rowCount, rowText),
            .multiple = true,
            .visible_rows = 6,
            .on_select = .of(Bar, self, onRowsSelected),
            .on_activate = .of(Bar, self, onRowActivated),
            .layout = .{ .row = 1, .margin = .{ .top = 6 } },
        });
        errdefer self.rows.widget().destroy();
        try self.rows.widget().setAccessibleName("Warnings");
        self.rows.widget().setVisible(false);
        const grid = try lt.Grid.create(gpa, .{ .rows = &.{ .auto, .auto }, .children = &.{ head.widget(), self.rows.widget() } });
        errdefer grid.widget().destroy();
        self.panel = try lt.Panel.create(gpa, .{ .children = &.{grid.widget()}, .layout = .{ .padding = .{ .left = 12, .right = 8, .top = 4, .bottom = 4 } } });
        self.panel.widget().setVisible(false);
        return self;
    }

    /// Frees the bar's own state; its widgets belong to the window's tree.
    pub fn destroy(self: *Bar) void {
        self.gpa.destroy(self);
    }

    pub fn widget(self: *Bar) *lt.Widget {
        return self.panel.widget();
    }

    fn count(self: *const Bar) usize {
        const l = self.list orelse return 0;
        return l.items.items.len;
    }

    /// The list changed: show it (or hide the bar when it's empty).
    pub fn refresh(self: *Bar, list: *const warnings.List, doc_path: []const u8, dark: bool) void {
        self.list = list;
        self.doc_path = doc_path;
        const n = self.count();
        const any = n > 0 or list.dropped > 0;
        self.panel.widget().setVisible(any);
        // Windows' warning InfoBar colours.
        self.panel.setBackground(if (dark) lt.Color.hex(0x433519) else lt.Color.hex(0xFFF4CE));
        // The summary starts with a warning sign of its own; the icon shows it here.
        var s = list.formatSummary(&self.summary_buf);
        if (std.mem.startsWith(u8, s, "\u{26A0}")) s = std.mem.trimStart(u8, s["\u{26A0}".len..], " ");
        self.summary.setText(s) catch {};
        self.go.widget().setVisible(n == 1 and list.items.items[0].block != null);
        self.details.widget().setVisible(n > 1);
        if (n <= 1) self.setOpen(false);
        self.rows.setSelectedIndex(null);
        self.rows.itemsChanged();
        self.copy.setText(if (n > 1) "Copy all" else "Copy") catch {};
    }

    fn setOpen(self: *Bar, open: bool) void {
        self.open = open;
        self.rows.widget().setVisible(open);
        self.details.setText(if (open) "Hide \u{25B4}" else "Details \u{25BE}") catch {};
    }

    /// Esc: closes the drawer. False when it was already closed.
    pub fn close(self: *Bar) bool {
        if (!self.open) return false;
        self.setOpen(false);
        return true;
    }

    fn onDetails(self: *Bar, _: *lt.Button) void {
        self.setOpen(!self.open);
    }

    fn jumpTo(self: *Bar, i: usize) void {
        const l = self.list orelse return;
        if (i >= l.items.items.len) return;
        const b = l.items.items[i].block orelse return;
        self.jump_block = b;
        self.on_jump.call(self);
    }

    fn onGo(self: *Bar, _: *lt.Button) void {
        self.jumpTo(0);
    }

    fn onRowsSelected(self: *Bar, l: *lt.ListBox) void {
        self.copy.setText(if (l.selectedCount() > 0) "Copy selected" else "Copy all") catch {};
        // A click on one row goes to where the problem is.
        if (l.selectedCount() == 1) if (l.selectedIndex()) |i| self.jumpTo(i);
    }

    fn onRowActivated(self: *Bar, l: *lt.ListBox) void {
        if (l.selectedIndex()) |i| self.jumpTo(i);
    }

    fn onCopy(self: *Bar, _: *lt.Button) void {
        self.copySelectedOrAll();
    }

    /// Copies the selected rows (when the drawer is open and some are), else every problem.
    pub fn copySelectedOrAll(self: *Bar) void {
        const l = self.list orelse return;
        const picked = self.open and self.rows.selectedCount() > 0;
        const text = (if (picked) self.copyPicked(l) else l.formatAllForCopy(self.doc_path, self.gpa)) catch
            return self.on_copied.call("Couldn't copy the warnings: out of memory");
        defer self.gpa.free(text);
        self.put(text, if (picked) "Copied the selected warnings" else "Copied the warnings");
    }

    /// Copies row `i` (right-click on a row).
    pub fn copyRow(self: *Bar, i: usize) void {
        const l = self.list orelse return;
        if (i >= l.items.items.len) return;
        const text = warnings.List.formatSingleForCopy(l.items.items[i], self.doc_path, self.gpa) catch
            return self.on_copied.call("Couldn't copy the warning: out of memory");
        defer self.gpa.free(text);
        self.put(text, "Copied the warning");
    }

    fn copyPicked(self: *Bar, l: *const warnings.List) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.gpa);
        for (l.items.items, 0..) |e, i| {
            if (!self.rows.isSelected(i)) continue;
            if (out.items.len > 0) try out.appendSlice(self.gpa, "\r\n");
            const one = try warnings.List.formatSingleForCopy(e, self.doc_path, self.gpa);
            defer self.gpa.free(one);
            try out.appendSlice(self.gpa, one);
        }
        return out.toOwnedSlice(self.gpa);
    }

    fn put(self: *Bar, text: []const u8, done: []const u8) void {
        const ui = self.ui orelse return;
        ui.platform.setClipboardText(text) catch return self.on_copied.call("Couldn't copy to the clipboard");
        self.on_copied.call(done);
    }

    fn rowCount(self: *Bar) usize {
        return self.count();
    }

    fn rowText(self: *Bar, i: usize) []const u8 {
        const l = self.list orelse return "";
        return warnings.List.formatEntry(l.items.items[i], &self.row_buf);
    }
};
