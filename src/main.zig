//! rubrikator: a Markdown viewer for Windows. The window, menus, side panels and trees are
//! lattice controls; the document is drawn by the renderer in `docview.zig` and its
//! supporting modules.
//!
//!     rubrikator [options] [file.md | folder]

const std = @import("std");
const lt = @import("lattice");
const w = @import("win32.zig");
const util = @import("util.zig");
const dm = @import("doc.zig");
const DocView = @import("docview.zig").DocView;
const warnbar = @import("warnbar.zig");
const contents = @import("contents.zig");
const files = @import("files.zig");
const filetree = @import("filetree.zig");
const searchpanel = @import("searchpanel.zig");
const recent = @import("recent.zig");
const shell = @import("shell.zig");
const settings = @import("settings.zig");
const expanded = @import("expanded.zig");

pub const app_name = "rubrikator";

const usage_lines = [_][]const u8{
    "rubrikator: a Markdown viewer",
    "",
    "Usage: rubrikator [options] [file.md | folder]",
    "",
    "  A folder opens in the sidebar's Files tab, with its README.md if it has one.",
    "  With no file or folder, rubrikator reopens the last folder.",
    "",
    "Options:",
    "  --register      Add rubrikator to Explorer's \"Open with\" for Markdown files,",
    "                  and \"Open in rubrikator\" for folders (per user, no admin)",
    "  --unregister    Remove those entries",
    "  --light         Light colours, whatever the Windows setting",
    "  --dark          Dark colours, whatever the Windows setting",
    "  --software      Draw with Direct2D's software rasterizer instead of the GPU",
    "  --trace         Startup timings and paint time in the title bar",
    "  -h, --help      Show this help",
};

/// The usage text with `sep` after every line.
fn usageText(comptime sep: []const u8) []const u8 {
    comptime var s: []const u8 = "";
    inline for (usage_lines) |l| s = s ++ l ++ sep;
    return s;
}

/// Prints the usage text: to redirected output (`rubrikator --help | more`), else to the
/// console it was started from (a GUI app has none of its own), else in a message box.
fn showUsage(platform: *lt.Platform) void {
    @setEvalBranchQuota(40000);
    const text = comptime usageText("\r\n");
    if (w.GetStdHandle(w.STD_OUTPUT_HANDLE)) |out| if (out != w.INVALID_HANDLE_VALUE) {
        if (w.WriteFile(out, text.ptr, text.len, null, null) != 0) return;
    };
    if (w.AttachConsole(w.ATTACH_PARENT_PROCESS) != 0) {
        const con = w.CreateFileW(w.L("CONOUT$"), w.GENERIC_WRITE, w.FILE_SHARE_WRITE, null, w.OPEN_EXISTING, 0, null);
        if (con != w.INVALID_HANDLE_VALUE) {
            // The shell has already printed its prompt (it doesn't wait for GUI apps): start below it.
            const wide = w.L("\r\n" ++ text);
            _ = w.WriteConsoleW(con, wide.ptr, wide.len, null, null);
            _ = w.CloseHandle(con);
            return;
        }
    }
    _ = platform.messageBox(null, .{ .title = app_name, .text = comptime usageText("\n"), .icon = .info });
}

/// Opens Explorer on `path`: the folder itself, or (`select`) its folder with it selected.
fn showInExplorer(path: []const u16, select: bool) void {
    var buf: [util.max_path + 16]u16 = undefined;
    if (!select) {
        if (path.len >= buf.len) return;
        @memcpy(buf[0..path.len], path);
        buf[path.len] = 0;
        _ = w.ShellExecuteW(null, w.L("open"), buf[0..path.len :0], null, null, w.SW_SHOWNORMAL);
        return;
    }
    const pre = w.L("/select,\"");
    if (pre.len + path.len + 2 > buf.len) return;
    @memcpy(buf[0..pre.len], pre);
    @memcpy(buf[pre.len..][0..path.len], path);
    buf[pre.len + path.len] = '"';
    buf[pre.len + path.len + 1] = 0;
    _ = w.ShellExecuteW(null, w.L("open"), w.L("explorer.exe"), buf[0 .. pre.len + path.len + 1 :0], null, w.SW_SHOWNORMAL);
}

/// Adds rubrikator to Explorer or removes it, and says how that went. False on failure.
fn registerShell(platform: *lt.Platform, owner: ?*lt.Window, what: enum { register, unregister }) bool {
    switch (what) {
        .register => if (shell.register()) |err| {
            _ = platform.messageBox(owner, .{ .title = app_name, .text = err, .icon = .warning });
            return false;
        } else {
            _ = platform.messageBox(owner, .{ .title = app_name, .text = shell.registered_text, .icon = .info });
        },
        .unregister => {
            shell.unregister();
            _ = platform.messageBox(owner, .{ .title = app_name, .text = shell.unregistered_text, .icon = .info });
        },
    }
    return true;
}

/// What the side panel shows.
pub const Side = enum(u32) { contents, files, search };

pub const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    platform: *lt.Platform,
    ui: *lt.Ui = undefined,
    status: *lt.Label = undefined,
    split: *lt.Splitter = undefined,
    tabs: *lt.TabView = undefined,
    doc: *DocView = undefined,
    warn_bar: *warnbar.Bar = undefined,
    contents: *contents.Contents = undefined,
    file_tree: *filetree.FileTree = undefined,
    search_panel: *searchpanel.SearchPanel = undefined,
    recent: ?*recent.Recent = null,
    /// Loaded at start, saved when the window closes.
    saved: settings.Settings = .{},
    /// The folders expanded in the Files tree, per top folder.
    expanded: expanded.Store = undefined,
    recent_button: *lt.Widget = undefined,
    /// Right-click menus: the Files tree, the Contents tree, the document (filled as they open).
    files_menu: ?*lt.ContextMenu = null,
    contents_menu: ?*lt.ContextMenu = null,
    doc_menu: ?*lt.ContextMenu = null,
    /// The link under the pointer when the document's menu opened.
    menu_link: ?u32 = null,
    /// Live reload: the Files folder (with its subfolders), and the document's folder when
    /// it isn't inside that one.
    root_watch: Watch = .{},
    doc_watch: Watch = .{},
    /// Every Markdown file under the folder at the top of the Files tree (wiki links).
    index: files.Index = .{},
    /// The document the contents were built for (rebuilt when it changes).
    contents_doc: ?*const dm.Doc = null,
    warn_path: [1024]u8 = undefined,
    find_bar: *lt.Widget = undefined,
    sidebar_item: ?*lt.MenuItem = null,
    /// View > Theme: System, Light, Dark (the one in use is checked).
    theme_items: [3]?*lt.MenuItem = .{ null, null, null },
    find_box: *lt.TextBox = undefined,
    find_count: *lt.Label = undefined,
    back_button: *lt.Widget = undefined,
    forward_button: *lt.Widget = undefined,
    /// What the status bar says when no link is under the pointer (owned copy).
    status_text: [1024]u8 = undefined,
    status_len: usize = 0,
    /// The document the status bar last named.
    shown_path: [util.max_path]u16 = undefined,
    shown_len: usize = 0,
    sidebar_shown: bool = true,
    trace: Trace = .{},
    /// When the first frame was drawn (ms since the process started); 0 when the window
    /// started with nothing open (the title then leaves it out).
    startup_ms: f64 = 0,
    /// A document was open when the window was first shown.
    timed_start: bool = false,
    /// `build` finished (the widgets exist).
    ui_built: bool = false,
    status_buf: [1024]u8 = undefined,
    title_buf: [1024]u8 = undefined,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, platform: *lt.Platform) App {
        return .{ .gpa = gpa, .io = io, .platform = platform, .expanded = .{ .gpa = gpa } };
    }

    /// After the Ui is destroyed.
    pub fn deinit(self: *App) void {
        // The panels' own state (their widgets went with the Ui).
        if (self.ui_built) {
            self.file_tree.destroy();
            self.contents.destroy();
            self.search_panel.destroy();
            self.warn_bar.destroy();
        }
        self.root_watch.stop();
        self.doc_watch.stop();
        self.index.deinit();
        if (self.recent) |r| r.destroy();
        for ([_]?*lt.ContextMenu{ self.files_menu, self.contents_menu, self.doc_menu }) |m| if (m) |cm| cm.destroy();
        self.expanded.deinit();
        // Drain any orphaned cleanup tasks (DirWatch, mdscan.Scanner, image/search batches)
        // before Platform.deinit() drops its queue.
        self.platform.runPostedTasks();
    }

    // ------------------------------------------------------------ building

    /// `theme_mode`: from the command line (--light/--dark), else the one last picked.
    pub fn build(self: *App, theme_override: ?lt.ThemeMode) !void {
        const gpa = self.gpa;
        self.saved = .load();
        self.sidebar_shown = self.saved.sidebar;
        self.expanded.load();
        const theme_mode = theme_override orelse @as(lt.ThemeMode, switch (self.saved.theme) {
            1 => .light,
            2 => .dark,
            else => .system,
        });
        self.recent = try recent.Recent.create(gpa, welcome_text);
        self.recentList().on_open = .of(App, self, onRecentOpen);
        self.ui = try lt.Ui.create(gpa, self.platform, .{
            .window = .{ .title = app_name, .width = 1100, .height = 760, .min_width = 480, .min_height = 320, .icon = 1, .accept_files = true, .placement = if (self.saved.placement) |pl| .{ .x = pl.x, .y = pl.y, .width = pl.width, .height = pl.height, .maximized = pl.maximized } else null },
            .theme_mode = theme_mode,
        });

        const menu = try lt.MenuBar.create(gpa, .{ .layout = .{ .row = 0 } });
        try self.buildMenus(menu);
        const tools = try self.buildToolBar();
        tools.layout.row = 1;

        self.status = try lt.Label.create(gpa, .{ .text = "Open a Markdown file or a folder", .ellipsis = true });
        const status_bar = try lt.StatusBar.create(gpa, .{ .children = &.{self.status.widget()}, .layout = .{ .row = 3, .padding = .{ .left = 12, .right = 12, .top = 3, .bottom = 3 } } });

        self.contents = try contents.Contents.create(gpa);
        self.contents.on_go = .of(App, self, onContentsGo);
        self.contents.on_filtered = .of(App, self, onContentsFiltered);
        self.file_tree = try filetree.FileTree.create(gpa, self.io);
        self.file_tree.on_open = .of(App, self, onFileChosen);
        self.file_tree.on_root = .of(App, self, onFilesRoot);
        self.file_tree.index = &self.index;
        self.file_tree.memory = &self.expanded;
        self.file_tree.platform = self.platform;
        self.file_tree.only_markdown = self.saved.only_markdown;
        self.search_panel = try searchpanel.SearchPanel.create(gpa, self.io, self.platform);
        self.search_panel.index = &self.index;
        self.search_panel.on_jump = .of(App, self, onSearchJump);
        self.tabs = try lt.TabView.create(gpa, .{ .pages = &.{
            .{ .title = "Contents", .icon = lt.icons.contents, .content = self.contents.widget() },
            .{ .title = "Files", .icon = lt.icons.folder, .content = self.file_tree.widget() },
            .{ .title = "Search", .icon = lt.icons.search, .content = self.search_panel.widget() },
        } });
        self.doc = try DocView.create(self.platform, self.io, self.ui.theme.is_dark);
        self.doc.message = welcome_text;
        if (self.saved.zoom != 100) self.doc.zoom(@as(f32, @floatFromInt(self.saved.zoom)) / 100);
        self.doc.on_change = .of(App, self, onDocChange);
        self.doc.on_before_load = .of(App, self, onDocBeforeLoad);
        self.doc.on_scroll = .of(App, self, onDocScroll);
        self.doc.find_by_name = .{ .ctx = self, .func = findByName };
        self.doc.on_jump = .of(App, self, onDocJump);
        self.doc.on_first_paint = .of(App, self, onFirstPaint);
        self.doc.on_hover = .of(App, self, onDocHover);
        self.doc.on_history = .of(App, self, onDocHistory);
        self.doc.on_notice = .of(App, self, onDocNotice);
        self.doc.on_find = .of(App, self, onDocFind);
        self.doc.on_warnings = .of(App, self, onDocWarnings);
        self.doc.on_open_folder = .of(App, self, onDocOpenFolder);
        self.warn_bar = try warnbar.Bar.create(gpa);
        self.warn_bar.ui = self.ui;
        self.warn_bar.on_jump = .of(App, self, onWarningJump);
        self.warn_bar.on_copied = .of(App, self, onWarningsCopied);
        self.warn_bar.widget().layout.row = 0;
        self.find_bar = try self.buildFindBar();
        self.doc.widget().layout.row = 2;
        const doc_pane = try lt.Grid.create(gpa, .{ .rows = &.{ .auto, .auto, .fill }, .children = &.{ self.warn_bar.widget(), self.find_bar, self.doc.widget(), self.recentList().widget() } });
        self.split = try lt.Splitter.create(gpa, .{ .first = self.tabs.widget(), .second = doc_pane.widget(), .position = @floatFromInt(self.saved.sidebar_width), .min_first = 160, .min_second = 300 });
        self.split.widget().layout.row = 2;

        const root = try lt.Grid.create(gpa, .{ .rows = &.{ .auto, .auto, .fill, .auto }, .children = &.{ menu.widget(), tools, self.split.widget(), status_bar.widget() } });
        self.ui.setRoot(root.widget());
        self.ui.on_theme_changed = .of(App, self, onThemeChanged);
        self.ui.on_unhandled_input = .of(App, self, onUnhandledInput);
        self.ui.on_files_dropped = .of(App, self, onFilesDropped);
        self.ui.on_close_requested = .of(App, self, onCloseRequested);
        try self.buildContextMenus();
        self.showSidebar(self.saved.sidebar);
        self.tabs.select(self.saved.tab);
        self.onDocHistory(self.doc);
        self.recentList().rebuild();
        self.updateWelcome();
        self.ui.setFocus(self.doc.widget());
        self.trace.mark("ui");
        self.ui_built = true;
    }

    const welcome_text = "Open a Markdown file (Ctrl+O) or a folder (Ctrl+Shift+O).";

    /// The find strip over the document (Ctrl+F): the query, "i of N", previous, next, close.
    fn buildFindBar(self: *App) !*lt.Widget {
        const gpa = self.gpa;
        self.find_box = try lt.TextBox.create(gpa, .{
            .placeholder = "Find in the document",
            .icon = lt.icons.search,
            .clearable = true,
            .on_change = .of(App, self, onFindChange),
            .on_submit = .of(App, self, onFindSubmit),
            .layout = .{ .col = 0, .align_y = .center },
        });
        try self.find_box.widget().setAccessibleName("Find");
        self.find_count = try lt.Label.create(gpa, .{ .text = "", .variant = .muted, .layout = .{ .col = 1, .align_y = .center, .min_width = 80 } });
        const prev = try lt.ToolBar.iconButton(gpa, lt.icons.up, "Previous match (Shift+F3)", .of(App, self, onFindPrev));
        prev.layout.col = 2;
        const next = try lt.ToolBar.iconButton(gpa, lt.icons.down, "Next match (F3)", .of(App, self, onFindNext));
        next.layout.col = 3;
        const close = try lt.ToolBar.iconButton(gpa, lt.icons.close, "Close (Esc)", .of(App, self, onFindClose));
        close.layout.col = 4;
        const bar = try lt.Grid.create(gpa, .{
            .columns = &.{ .fill, .auto, .auto, .auto, .auto },
            .column_spacing = 6,
            .children = &.{ self.find_box.widget(), self.find_count.widget(), prev, next, close },
            .layout = .{ .row = 1, .padding = .{ .left = 8, .right = 8, .top = 4, .bottom = 4 } },
        });
        bar.widget().setVisible(false);
        return bar.widget();
    }

    fn buildMenus(self: *App, bar: *lt.MenuBar) !void {
        const file = try bar.addMenu("&File");
        _ = try file.add(.{ .text = "&Open file…", .shortcut = "Ctrl+O", .icon = lt.icons.open, .on_click = .of(App, self, cmdOpenFile) });
        _ = try file.add(.{ .text = "Open &folder…", .shortcut = "Ctrl+Shift+O", .icon = lt.icons.folder_open, .on_click = .of(App, self, cmdOpenFolder) });
        try file.addSeparator();
        const r = self.recentList();
        r.folders_menu = try file.addSubmenu("Recent fol&ders");
        r.files_menu = try file.addSubmenu("Recent fil&es");
        _ = try file.add(.{ .text = "&Recent…", .shortcut = "Ctrl+R", .icon = lt.icons.history, .on_click = .of(App, self, cmdRecent) });
        try file.addSeparator();
        _ = try file.add(.{ .text = "&Close", .shortcut = "Ctrl+F4", .icon = lt.icons.close, .on_click = .of(App, self, cmdExit) });

        const edit = try bar.addMenu("&Edit");
        _ = try edit.add(.{ .text = "&Undo checkbox", .shortcut = "Ctrl+Z", .icon = lt.icons.undo, .on_click = .of(App, self, cmdUndo) });
        _ = try edit.add(.{ .text = "&Redo checkbox", .shortcut = "Ctrl+Y", .icon = lt.icons.redo, .on_click = .of(App, self, cmdRedo) });
        try edit.addSeparator();
        _ = try edit.add(.{ .text = "&Copy", .shortcut = "Ctrl+C", .icon = lt.icons.copy, .on_click = .of(App, self, cmdCopy) });
        try edit.addSeparator();
        _ = try edit.add(.{ .text = "&Find…", .shortcut = "Ctrl+F", .icon = lt.icons.search, .on_click = .of(App, self, cmdFind) });
        _ = try edit.add(.{ .text = "Find &next", .shortcut = "F3", .on_click = .of(App, self, cmdFindNext) });
        _ = try edit.add(.{ .text = "Find &previous", .shortcut = "Shift+F3", .on_click = .of(App, self, cmdFindPrev) });
        try edit.addSeparator();
        _ = try edit.add(.{ .text = "Select &all", .shortcut = "Ctrl+A", .on_click = .of(App, self, cmdSelectAll) });
        _ = try edit.add(.{ .text = "&Expand selection", .shortcut = "Ctrl+W", .on_click = .of(App, self, cmdExpand) });
        _ = try edit.add(.{ .text = "&Shrink selection", .shortcut = "Ctrl+Shift+W", .on_click = .of(App, self, cmdShrink) });
        try edit.addSeparator();
        _ = try edit.add(.{ .text = "Ca&ret browsing", .shortcut = "F7", .on_click = .of(App, self, cmdCaret) });

        const view = try bar.addMenu("&View");
        self.sidebar_item = try view.add(.{ .text = "&Sidebar", .shortcut = "Ctrl+B", .icon = lt.icons.sidebar, .checkable = true, .checked = self.sidebar_shown, .on_click = .of(App, self, cmdSidebar) });
        try view.addSeparator();
        _ = try view.add(.{ .text = "Zoom &in", .shortcut = "Ctrl+Plus", .icon = lt.icons.zoom_in, .on_click = .of(App, self, cmdZoomIn) });
        _ = try view.add(.{ .text = "Zoom &out", .shortcut = "Ctrl+Minus", .icon = lt.icons.zoom_out, .on_click = .of(App, self, cmdZoomOut) });
        _ = try view.add(.{ .text = "&Actual size", .shortcut = "Ctrl+0", .icon = lt.icons.fit, .on_click = .of(App, self, cmdZoomReset) });
        try view.addSeparator();
        const mode = try view.addSubmenu("&Markdown flavour");
        _ = try mode.add(.{ .text = "&CommonMark", .shortcut = "Ctrl+1", .on_click = .of(App, self, cmdCommonMark) });
        _ = try mode.add(.{ .text = "&GitHub", .shortcut = "Ctrl+2", .on_click = .of(App, self, cmdGitHub) });
        _ = try mode.add(.{ .text = "&Obsidian", .shortcut = "Ctrl+3", .on_click = .of(App, self, cmdObsidian) });
        _ = try view.add(.{ .text = "&Reload", .shortcut = "F5", .icon = lt.icons.refresh, .on_click = .of(App, self, cmdReload) });
        try view.addSeparator();
        _ = try view.add(.{ .text = "&Expand all", .shortcut = "Ctrl+Shift+Plus", .icon = lt.icons.expand_all, .on_click = .of(App, self, cmdExpandAll) });
        _ = try view.add(.{ .text = "Co&llapse all", .shortcut = "Ctrl+Shift+Minus", .icon = lt.icons.collapse_all, .on_click = .of(App, self, cmdCollapseAll) });
        const cmenu = try view.addSubmenu("&Contents");
        _ = try cmenu.add(.{ .text = "&Expand all", .icon = lt.icons.expand_all, .on_click = .of(App, self, cmdContentsExpand) });
        _ = try cmenu.add(.{ .text = "&Collapse all", .icon = lt.icons.collapse_all, .on_click = .of(App, self, cmdContentsCollapse) });
        _ = try cmenu.add(.{ .text = "&Filter headings…", .icon = lt.icons.filter, .on_click = .of(App, self, cmdFilterHeadings) });
        const fmenu = try view.addSubmenu("&Files");
        _ = try fmenu.add(.{ .text = "&Expand all", .icon = lt.icons.expand_all, .on_click = .of(App, self, cmdFilesExpand) });
        _ = try fmenu.add(.{ .text = "&Collapse all", .icon = lt.icons.collapse_all, .on_click = .of(App, self, cmdFilesCollapse) });
        try fmenu.addSeparator();
        _ = try fmenu.add(.{ .text = "Only folders with &Markdown", .checkable = true, .checked = self.saved.only_markdown, .on_click = .of(App, self, cmdOnlyMarkdown) });
        try view.addSeparator();
        const theme = try view.addSubmenu("&Theme");
        self.theme_items[0] = try theme.add(.{ .text = "&System", .checkable = true, .on_click = .of(App, self, cmdThemeSystem) });
        self.theme_items[1] = try theme.add(.{ .text = "&Light", .checkable = true, .on_click = .of(App, self, cmdThemeLight) });
        self.theme_items[2] = try theme.add(.{ .text = "&Dark", .checkable = true, .on_click = .of(App, self, cmdThemeDark) });
        self.checkTheme(self.ui.theme_mode);

        const go = try bar.addMenu("&Go");
        _ = try go.add(.{ .text = "&Back", .shortcut = "Alt+Left", .icon = lt.icons.back, .on_click = .of(App, self, cmdBack) });
        _ = try go.add(.{ .text = "&Forward", .shortcut = "Alt+Right", .icon = lt.icons.forward, .on_click = .of(App, self, cmdForward) });
        _ = try go.add(.{ .text = "&Up a folder", .shortcut = "Alt+Up", .icon = lt.icons.up, .on_click = .of(App, self, cmdUp) });
        _ = try go.add(.{ .text = "Filter &files…", .shortcut = "Ctrl+P", .icon = lt.icons.filter, .on_click = .of(App, self, cmdFilterFiles) });
        _ = try go.add(.{ .text = "&Search the folder…", .shortcut = "Ctrl+Shift+F", .icon = lt.icons.search, .on_click = .of(App, self, cmdSearchFolder) });

        const help = try bar.addMenu("&Help");
        _ = try help.add(.{ .text = "&Command line…", .icon = lt.icons.help, .on_click = .of(App, self, cmdUsage) });
        try help.addSeparator();
        _ = try help.add(.{ .text = "&Register with Explorer", .on_click = .of(App, self, cmdRegister) });
        _ = try help.add(.{ .text = "&Unregister from Explorer", .on_click = .of(App, self, cmdUnregister) });
    }

    fn buildToolBar(self: *App) !*lt.Widget {
        const gpa = self.gpa;
        const tb = try lt.ToolBar.create(gpa, .{ .children = &.{
            try lt.ToolBar.iconButton(gpa, lt.icons.sidebar, "Sidebar (Ctrl+B)", .of(App, self, onSidebarButton)),
            try lt.ToolBar.separator(gpa),
            try lt.ToolBar.iconButton(gpa, lt.icons.back, "Back (Alt+Left)", .of(App, self, onBackButton)),
            try lt.ToolBar.iconButton(gpa, lt.icons.forward, "Forward (Alt+Right)", .of(App, self, onForwardButton)),
            try lt.ToolBar.iconButton(gpa, lt.icons.history, "Recent folders and files (Ctrl+R)", .of(App, self, onRecentButton)),
            try lt.ToolBar.separator(gpa),
            try lt.ToolBar.iconButton(gpa, lt.icons.expand_all, "Expand all (Ctrl+Shift+Plus)", .of(App, self, onExpandAllButton)),
            try lt.ToolBar.iconButton(gpa, lt.icons.collapse_all, "Collapse all (Ctrl+Shift+Minus)", .of(App, self, onCollapseAllButton)),
        } });
        const kids = tb.widget().children.items;
        self.back_button = kids[2];
        self.forward_button = kids[3];
        self.recent_button = kids[4];
        return tb.widget();
    }

    // ------------------------------------------------------------ status

    /// Sets what the status bar says (a link under the pointer takes its place for a while).
    pub fn setStatus(self: *App, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&self.status_text, fmt, args) catch return;
        self.status_len = s.len;
        if (self.doc.hover_link == null) self.status.setText(s) catch {};
    }

    // ------------------------------------------------------------ sidebar

    fn showSidebar(self: *App, on: bool) void {
        self.sidebar_shown = on;
        if (self.sidebar_item) |it| it.checked = on;
        self.tabs.widget().setVisible(on);
        self.split.widget().invalidateLayout();
    }

    fn cmdSidebar(self: *App, item: *lt.MenuItem) void {
        self.showSidebar(item.checked);
    }
    fn onSidebarButton(self: *App, _: *lt.Button) void {
        self.showSidebar(!self.sidebar_shown);
    }

    // ------------------------------------------------------------ commands

    fn cmdOpenFile(self: *App, _: *lt.MenuItem) void {
        const picked = self.platform.openFiles(self.gpa, self.ui.window, .{
            .title = "Open a Markdown file",
            .filters = &.{ .{ .name = "Markdown files", .pattern = "*.md;*.markdown;*.mdown;*.mkd;*.mkdn;*.mdwn;*.mdx" }, .{ .name = "All files", .pattern = "*.*" } },
        }) catch return orelse return;
        defer freePicked(self.gpa, picked);
        if (picked.len > 0) self.openPath(picked[0]);
    }

    fn cmdOpenFolder(self: *App, _: *lt.MenuItem) void {
        const picked = self.platform.openFiles(self.gpa, self.ui.window, .{ .title = "Open a folder", .folders = true }) catch return orelse return;
        defer freePicked(self.gpa, picked);
        if (picked.len > 0) self.openPath(picked[0]);
    }

    fn freePicked(gpa: std.mem.Allocator, picked: [][]u8) void {
        for (picked) |p| gpa.free(p);
        gpa.free(picked);
    }

    /// Explorer's `"%V"` on a drive root (`D:\`) arrives as `D:"` because `\"` escapes `"`.
    fn normalizeInputPath(path: []const u8, buf: *[util.max_path]u8) []const u8 {
        if (path.len >= 3 and path.len <= buf.len and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and path[path.len - 1] == '"') {
            @memcpy(buf[0 .. path.len - 1], path[0 .. path.len - 1]);
            buf[path.len - 1] = '\\';
            return buf[0..path.len];
        }
        return path;
    }

    /// Opens a file or a folder (relative paths are resolved).
    pub fn openPath(self: *App, path: []const u8) void {
        var norm_buf: [util.max_path]u8 = undefined;
        const norm = normalizeInputPath(path, &norm_buf);
        var buf: [util.max_path]u16 = undefined;
        const full = util.fullPath(norm, &buf) orelse return self.setStatus("Can't open {s}", .{path});
        if (util.isFolder(full)) return self.openFolder(full);
        if (!util.exists(full)) return self.setStatus("{s} doesn't exist", .{path});
        self.openFile(full);
    }

    /// The README or index file inside `dir`, if there is one.
    fn findFolderDoc(dir: []const u8, buf: []u8) ?[]const u8 {
        for ([_][]const u8{ "README.md", "readme.md", "index.md" }) |leaf| {
            const p = files.join(dir, leaf, buf) orelse continue;
            if (util.existsUtf8(p) and !util.isFolderUtf8(p)) return p;
        }
        return null;
    }

    /// Opens a folder: its README or index file, if it has one.
    pub fn openFolder(self: *App, dir: []const u16) void {
        const dir_u8 = util.wideToUtf8Alloc(self.gpa, dir) catch return;
        defer self.gpa.free(dir_u8);
        self.openFolderUtf8(dir_u8);
    }

    pub fn openFolderUtf8(self: *App, dir: []const u8) void {
        const clean = files.trimSlash(dir);
        self.setRootUtf8(clean);
        var name: [4096]u8 = undefined;
        const readme = findFolderDoc(clean, &name);
        if (readme == null) self.file_tree.clearCurrent();
        self.file_tree.open(clean);
        self.syncWatches();
        self.recentList().record(.folder, clean);
        self.updateWelcome();
        if (readme) |p| {
            var wp = util.WidePath.init(self.gpa, p) catch return;
            defer wp.deinit(self.gpa);
            return self.openFile(wp.slice());
        }
        self.doc.clear("Pick a Markdown file from the folder.");
        if (!self.sidebar_shown) self.showSidebar(true);
        self.tabs.select(1);
        self.setStatus("{s}", .{clean});
    }

    fn onDocOpenFolder(self: *App, d: *DocView) void {
        self.openFolder(d.open_folder);
    }

    pub fn openFile(self: *App, path: []const u16) void {
        if (self.doc.loadFile(path, false)) {
            self.trace.mark("file");
        } else {
            var u8buf: [1024]u8 = undefined;
            self.setStatus("Can't read {s}", .{util.utf16ToUtf8Buf(path, &u8buf)});
        }
    }

    // ------------------------------------------------------------ document

    /// Ensures `doc.root` and `index` match the incoming document's folder before stylesheets,
    /// macros and wiki links are resolved during `loadFile`.
    fn onDocBeforeLoad(self: *App, d: *DocView) void {
        const file_u8 = util.wideToUtf8Alloc(self.gpa, d.docPath()) catch return;
        defer self.gpa.free(file_u8);
        const slash = std.mem.lastIndexOfScalar(u8, file_u8, '\\') orelse return;
        const parent = if (slash == 2 and file_u8.len > 2 and file_u8[1] == ':') file_u8[0..3] else file_u8[0..slash];
        if (!self.file_tree.hasFolder() or !files.isUnder(parent, self.file_tree.folder())) {
            self.setRootUtf8(parent);
        }
    }

    fn onDocChange(self: *App, d: *DocView) void {
        self.updateTitle();
        if (d.doc != self.contents_doc) {
            self.contents_doc = d.doc;
            self.contents.build(d.doc);
        }
        self.trackContents();
        // The status bar names the document (a link may have opened another one).
        if (d.path_len == 0) {
            self.shown_len = 0;
        } else if (!util.eqlPath(d.docPath(), self.shown_path[0..self.shown_len])) {
            self.shown_len = d.path_len;
            @memcpy(self.shown_path[0..d.path_len], d.docPath());
            if (util.wideToUtf8Alloc(self.gpa, d.docPath())) |u8_doc| {
                defer self.gpa.free(u8_doc);
                self.setStatus("{s}", .{u8_doc});
                self.file_tree.showFile(u8_doc);
                self.recentList().record(.file, u8_doc);
            } else |_| {}
            self.syncWatches();
        }
        self.updateWelcome();
    }

    fn onFirstPaint(self: *App, _: *DocView) void {
        self.trace.mark("drawn");
        if (self.timed_start and self.startup_ms == 0) self.startup_ms = util.msSinceProcessStart();
        self.updateTitle();
    }

    fn onDocHover(self: *App, d: *DocView) void {
        const t = d.hoverText(&self.status_buf);
        self.status.setText(if (t.len > 0) t else self.status_text[0..self.status_len]) catch {};
    }

    fn onDocHistory(self: *App, d: *DocView) void {
        self.back_button.setEnabled(d.canGoBack());
        self.forward_button.setEnabled(d.canGoForward());
    }

    fn onDocNotice(self: *App, d: *DocView) void {
        self.setStatus("{s}", .{d.notice});
    }

    /// The mouse's back and forward buttons anywhere in the window.
    fn onUnhandledInput(self: *App, in: lt.Ui.UnhandledInput) void {
        switch (in.input) {
            .pointer_down => |b| switch (b.button) {
                .back => self.doc.navigate(.back),
                .forward => self.doc.navigate(.forward),
                // Right-click on a warning row copies it.
                .right => if (in.within(self.warn_bar.rows.widget())) {
                    if (self.warn_bar.rows.itemAt(b.pos)) |i| self.warn_bar.copyRow(i);
                },
                else => {},
            },
            .key_down => |k| {
                if (k.key == .escape and in.within(self.find_bar)) return self.closeFind();
                if (in.within(self.search_panel.box.widget())) switch (k.key) {
                    .up => return self.search_panel.moveSelection(-1),
                    .down => return self.search_panel.moveSelection(1),
                    .escape => {
                        if (!self.search_panel.clearQuery()) self.ui.setFocus(self.doc.widget());
                        return;
                    },
                    else => {},
                };
                if (in.within(self.contents.filter_box.widget())) switch (k.key) {
                    .up => return self.contents.moveSelection(-1),
                    .down => return self.contents.moveSelection(1),
                    .escape => {
                        if (!self.contents.clearFilter()) self.ui.setFocus(self.doc.widget());
                        return;
                    },
                    else => {},
                };
                if (in.within(self.file_tree.filter_box.widget())) switch (k.key) {
                    .up => return self.file_tree.moveSelection(-1),
                    .down => return self.file_tree.moveSelection(1),
                    .escape => {
                        if (!self.file_tree.clearFilter()) self.ui.setFocus(self.doc.widget());
                        return;
                    },
                    else => {},
                };
                if (k.key == .escape and self.warn_bar.close()) return;
                // Esc with nothing left to close or clear closes the window.
                if (k.key == .escape and !(k.mods.ctrl or k.mods.alt or k.mods.shift) and in.within(self.doc.widget())) {
                    if (self.ui.window) |win| win.close();
                }
            },
        }
    }

    /// With no file or folder on the command line: the folder open when rubrikator last
    /// closed, if it's still there (else the welcome screen).
    pub fn openLastFolder(self: *App) void {
        const dir = self.saved.lastFolder();
        if (dir.len == 0) return;
        var wp = util.WidePath.init(self.gpa, dir) catch return;
        defer wp.deinit(self.gpa);
        if (util.isFolder(wp.slice())) self.openFolder(wp.slice());
    }

    fn onCloseRequested(self: *App, _: *bool) void {
        self.saved.sidebar = self.sidebar_shown;
        self.saved.tab = @intCast(@min(self.tabs.selected, 2));
        self.saved.setFolder(self.file_tree.folder());
        self.saved.sidebar_width = @intFromFloat(std.math.clamp(self.split.firstSize(), 120, 4000));
        self.saved.zoom = @intFromFloat(std.math.clamp(@round(self.doc.res.zoom * 100), 50, 300));
        if (self.ui.window) |win| if (win.placement()) |pl| {
            self.saved.placement = .{ .x = pl.x, .y = pl.y, .width = pl.width, .height = pl.height, .maximized = pl.maximized };
        };
        self.saved.save();
        self.file_tree.rememberExpanded();
        self.expanded.save();
    }

    /// Files dropped from Explorer: the first folder or Markdown file among them opens.
    fn onFilesDropped(self: *App, drop: lt.FileDrop) void {
        for (drop.paths) |p| {
            var buf: [util.max_path]u16 = undefined;
            const full = util.fullPath(p, &buf) orelse continue;
            if (util.isFolder(full)) return self.openFolder(full);
            const dot = std.mem.lastIndexOfScalar(u8, p, '.') orelse continue;
            if (std.mem.indexOfScalar(u8, p[dot..], '\\') != null or !dm.isMarkdownExt(p[dot..])) continue;
            if (self.doc.doc != null) self.doc.pushHistory();
            return self.openFile(full);
        }
        self.setStatus("Not a Markdown file: " ++ app_name ++ " opens folders and .md, .markdown, .mdown, .mkd, .mkdn, .mdwn, .mdx and .txt files", .{});
    }

    // ------------------------------------------------------------ context menus

    fn buildContextMenus(self: *App) !void {
        self.files_menu = try lt.ContextMenu.create(self.gpa);
        self.contents_menu = try lt.ContextMenu.create(self.gpa);
        self.doc_menu = try lt.ContextMenu.create(self.gpa);
        self.file_tree.tree.widget().context_menu = .{ .ctx = self, .show = showFilesMenu };
        self.contents.tree.widget().context_menu = .{ .ctx = self, .show = showContentsMenu };
        self.doc.widget().context_menu = .{ .ctx = self, .show = showDocMenu };
    }

    /// Open, Open in Explorer, Copy path, Expand / Collapse (the row was selected by the
    /// right click).
    fn showFilesMenu(ctx: *anyopaque, owner: *lt.Widget, pos: lt.Point) void {
        const self: *App = @ptrCast(@alignCast(ctx));
        const it = self.file_tree.selectedItem() orelse return;
        const m = self.files_menu.?;
        m.menu.clear();
        _ = m.add(.{ .text = if (it.dir) "&Expand" else "&Open", .icon = if (it.dir) lt.icons.folder_open else lt.icons.open, .on_click = .of(App, self, ctxFilesOpen) }) catch {};
        _ = m.add(.{ .text = "Open in E&xplorer", .icon = lt.icons.folder, .on_click = .of(App, self, ctxFilesExplorer) }) catch {};
        _ = m.add(.{ .text = "&Copy path", .icon = lt.icons.copy, .on_click = .of(App, self, ctxFilesCopyPath) }) catch {};
        if (it.dir) {
            m.addSeparator() catch {};
            _ = m.add(.{ .text = "Expand &all below", .icon = lt.icons.expand_all, .on_click = .of(App, self, ctxFilesExpand) }) catch {};
            _ = m.add(.{ .text = "Co&llapse all below", .icon = lt.icons.collapse_all, .on_click = .of(App, self, ctxFilesCollapse) }) catch {};
        }
        m.showAt(owner, pos);
    }

    fn ctxFilesOpen(self: *App, _: *lt.MenuItem) void {
        self.file_tree.openSelected();
    }
    fn ctxFilesExplorer(self: *App, _: *lt.MenuItem) void {
        const it = self.file_tree.selectedItem() orelse return;
        var wp = util.WidePath.init(self.gpa, it.path) catch return;
        defer wp.deinit(self.gpa);
        showInExplorer(wp.slice(), !it.dir);
    }
    fn ctxFilesCopyPath(self: *App, _: *lt.MenuItem) void {
        const it = self.file_tree.selectedItem() orelse return;
        self.copyText(it.path, "Copied the path");
    }
    fn ctxFilesExpand(self: *App, _: *lt.MenuItem) void {
        self.file_tree.expandSelected();
    }
    fn ctxFilesCollapse(self: *App, _: *lt.MenuItem) void {
        self.file_tree.collapseSelected();
    }

    /// Go to, Copy link to heading, Expand / Collapse.
    fn showContentsMenu(ctx: *anyopaque, owner: *lt.Widget, pos: lt.Point) void {
        const self: *App = @ptrCast(@alignCast(ctx));
        if (self.contents.selectedBlock() == null) return;
        const m = self.contents_menu.?;
        m.menu.clear();
        _ = m.add(.{ .text = "&Go to", .icon = lt.icons.forward, .on_click = .of(App, self, ctxContentsGo) }) catch {};
        _ = m.add(.{ .text = "Copy &link to heading", .icon = lt.icons.copy, .on_click = .of(App, self, ctxContentsCopyLink) }) catch {};
        m.addSeparator() catch {};
        _ = m.add(.{ .text = "Expand &all below", .icon = lt.icons.expand_all, .on_click = .of(App, self, ctxContentsExpand) }) catch {};
        _ = m.add(.{ .text = "Co&llapse all below", .icon = lt.icons.collapse_all, .on_click = .of(App, self, ctxContentsCollapse) }) catch {};
        m.showAt(owner, pos);
    }

    fn ctxContentsGo(self: *App, _: *lt.MenuItem) void {
        self.contents.goSelected();
    }
    fn ctxContentsCopyLink(self: *App, _: *lt.MenuItem) void {
        if (self.contents.selectedBlock()) |b| self.copyHeadingLink(b);
    }
    fn ctxContentsExpand(self: *App, _: *lt.MenuItem) void {
        self.contents.expandSelected();
    }
    fn ctxContentsCollapse(self: *App, _: *lt.MenuItem) void {
        self.contents.collapseSelected();
    }

    /// Copy, Select all, Copy link address (on a link), Copy link to this section, Open
    /// containing folder.
    fn showDocMenu(ctx: *anyopaque, owner: *lt.Widget, pos: lt.Point) void {
        const self: *App = @ptrCast(@alignCast(ctx));
        const d = self.doc.doc orelse return;
        if (self.doc.lb.open) return;
        self.menu_link = self.doc.hover_link;
        const m = self.doc_menu.?;
        m.menu.clear();
        _ = m.add(.{ .text = "&Copy", .shortcut = "Ctrl+C", .icon = lt.icons.copy, .enabled = self.doc.hasSelection(), .on_click = .of(App, self, ctxDocCopy) }) catch {};
        _ = m.add(.{ .text = "Select &all", .shortcut = "Ctrl+A", .on_click = .of(App, self, ctxDocSelectAll) }) catch {};
        m.addSeparator() catch {};
        if (self.menu_link) |i| if (i < d.links.items.len) {
            _ = m.add(.{ .text = "Copy link a&ddress", .on_click = .of(App, self, ctxDocCopyLinkAddress) }) catch {};
        };
        _ = m.add(.{ .text = "Copy link to this &section", .enabled = self.contents.currentBlock() != null, .on_click = .of(App, self, ctxDocCopySectionLink) }) catch {};
        _ = m.add(.{ .text = "Open containing &folder", .icon = lt.icons.folder, .on_click = .of(App, self, ctxDocOpenFolder) }) catch {};
        m.showAt(owner, pos);
    }

    fn ctxDocCopy(self: *App, _: *lt.MenuItem) void {
        _ = self.doc.copySelection();
    }
    fn ctxDocSelectAll(self: *App, _: *lt.MenuItem) void {
        self.doc.selectAll();
    }
    fn ctxDocCopyLinkAddress(self: *App, _: *lt.MenuItem) void {
        const d = self.doc.doc orelse return;
        const i = self.menu_link orelse return;
        if (i >= d.links.items.len) return;
        self.copyText(d.links.items[i].target, "Copied the link address");
    }
    fn ctxDocCopySectionLink(self: *App, _: *lt.MenuItem) void {
        if (self.contents.currentBlock()) |b| self.copyHeadingLink(b);
    }
    fn ctxDocOpenFolder(self: *App, _: *lt.MenuItem) void {
        if (self.doc.path_len > 0) showInExplorer(self.doc.docPath(), true);
    }

    /// "name.md#slug" for a heading of the open document.
    fn copyHeadingLink(self: *App, block: u32) void {
        const d = self.doc.doc orelse return;
        if (block >= d.blocks.items.len) return;
        var wbuf: [512]u16 = undefined;
        const text = std.mem.trim(u16, d.plainText(d.blocks.items[block], &wbuf), &.{ ' ', 0x2028 });
        var sbuf: [512]u8 = undefined;
        var slug: []const u8 = dm.slugify(text, &sbuf);
        // The slug the document resolves to this heading (an explicit {#id}, or a
        // de-duplicated "-1" slug, when the plain one points elsewhere).
        if (d.anchors.get(slug) != block) {
            var it = d.anchors.iterator();
            while (it.next()) |e| if (e.value_ptr.* == block) {
                slug = e.key_ptr.*;
                break;
            };
        }
        const path = self.doc.docPath();
        const name16 = path[if (std.mem.lastIndexOfScalar(u16, path, '\\')) |i| i + 1 else 0..];
        var nbuf: [512]u8 = undefined;
        const name = util.utf16ToUtf8Buf(name16, &nbuf);
        var out: [1100]u8 = undefined;
        const link = std.fmt.bufPrint(&out, "{s}#{s}", .{ name, slug }) catch return;
        self.copyText(link, "Copied the link to the heading");
    }

    fn copyPath(self: *App, path: []const u16) void {
        var buf: [util.max_path * 3]u8 = undefined;
        self.copyText(util.utf16ToUtf8Buf(path, &buf), "Copied the path");
    }

    fn copyText(self: *App, text: []const u8, done: []const u8) void {
        self.platform.setClipboardText(text) catch return self.setStatus("Couldn't copy to the clipboard", .{});
        self.setStatus("{s}: {s}", .{ done, text });
    }

    // ------------------------------------------------------------ recent

    fn recentList(self: *App) *recent.Recent {
        return self.recent.?;
    }

    /// The welcome screen takes the document's place while nothing is open.
    fn updateWelcome(self: *App) void {
        const show = self.doc.doc == null and self.file_tree.folder().len == 0;
        const wel = self.recentList().widget();
        if (wel.isVisible() == show and self.doc.widget().isVisible() == !show) return;
        wel.setVisible(show);
        self.doc.widget().setVisible(!show);
        if (show) {
            if (self.recentList().count() > 0) self.ui.setFocus(self.recentList().list.widget());
        } else if (self.ui.focused) |f| {
            if (wel.isAncestorOrSelf(f)) self.ui.setFocus(self.doc.widget());
        }
    }

    fn onRecentOpen(self: *App, r: *recent.Recent) void {
        if (!util.existsUtf8(r.chosen)) return self.setStatus("That {s} no longer exists", .{if (r.chosen_kind == .folder) "folder" else "file"});
        var wp = util.WidePath.init(self.gpa, r.chosen) catch return;
        defer wp.deinit(self.gpa);
        switch (r.chosen_kind) {
            .folder => self.openFolder(wp.slice()),
            .file => {
                if (self.doc.doc != null) self.doc.pushHistory();
                self.openFile(wp.slice());
            },
        }
    }

    fn cmdRecent(self: *App, _: *lt.MenuItem) void {
        self.recentList().showPopup(self.recent_button);
    }
    fn onRecentButton(self: *App, _: *lt.Button) void {
        self.recentList().showPopup(self.recent_button);
    }

    // ------------------------------------------------------------ contents

    fn trackContents(self: *App) void {
        self.contents.track(self.doc.scroll, self.doc, DocView.blockTop);
    }

    fn onDocScroll(self: *App, _: *DocView) void {
        self.trackContents();
    }

    fn onDocJump(self: *App, d: *DocView) void {
        self.contents.pinBlock(d.jumped_block, d.scroll);
    }

    fn onContentsFiltered(self: *App, _: *contents.Contents) void {
        self.trackContents();
    }

    fn onContentsGo(self: *App, c: *contents.Contents) void {
        self.doc.jumpToBlock(c.go_block);
    }

    /// The sidebar tab showing: what Expand all / Collapse all act on.
    const SideTree = enum { contents, files, none };

    fn visibleTree(self: *App) SideTree {
        if (!self.sidebar_shown) return .contents;
        return switch (self.tabs.selected) {
            0 => .contents,
            1 => .files,
            else => .none,
        };
    }

    fn expandAll(self: *App) void {
        switch (self.visibleTree()) {
            .contents => self.contents.expandAll(),
            .files => self.file_tree.expandAll(),
            .none => {},
        }
    }

    fn collapseAll(self: *App) void {
        switch (self.visibleTree()) {
            .contents => self.contents.collapseAll(),
            .files => self.file_tree.collapseAll(),
            .none => {},
        }
    }

    fn cmdExpandAll(self: *App, _: *lt.MenuItem) void {
        self.expandAll();
    }
    fn cmdCollapseAll(self: *App, _: *lt.MenuItem) void {
        self.collapseAll();
    }
    fn onExpandAllButton(self: *App, _: *lt.Button) void {
        self.expandAll();
    }
    fn onCollapseAllButton(self: *App, _: *lt.Button) void {
        self.collapseAll();
    }
    fn cmdContentsExpand(self: *App, _: *lt.MenuItem) void {
        self.contents.expandAll();
    }
    fn cmdContentsCollapse(self: *App, _: *lt.MenuItem) void {
        self.contents.collapseAll();
    }
    fn cmdFilterHeadings(self: *App, _: *lt.MenuItem) void {
        if (!self.sidebar_shown) self.showSidebar(true);
        self.tabs.select(0);
        self.contents.focusFilter(self.ui);
    }

    // ------------------------------------------------------------ files

    /// The folder links, stylesheets and the wiki index are relative to.
    fn setRootUtf8(self: *App, dir: []const u8) void {
        var wp = util.WidePath.init(self.gpa, dir) catch return;
        defer wp.deinit(self.gpa);
        self.doc.setRoot(wp.slice());
        self.index.setRoot(dir);
        self.search_panel.rerun();
    }

    fn onFilesRoot(self: *App, t: *filetree.FileTree) void {
        self.setRootUtf8(t.folder());
        self.syncWatches();
    }

    // ------------------------------------------------------------ live reload

    /// Watches the Files folder and, if the document is outside it, the document's folder.
    fn syncWatches(self: *App) void {
        const root = self.file_tree.folder();
        // A whole drive with its subfolders changes all the time: only its top level.
        self.root_watch.set(self.platform, root, .{ .subtree = root.len > 3, .debounce_ms = 200 }, .of(App, self, onRootChanged));
        const doc_u8 = util.wideToUtf8Alloc(self.gpa, self.doc.docPath()) catch return;
        defer self.gpa.free(doc_u8);
        const dir = if (std.mem.lastIndexOfScalar(u8, doc_u8, '\\')) |i| doc_u8[0..if (i == 2) 3 else i] else doc_u8[0..0];
        const inside = root.len > 0 and util.isUnderUtf8(dir, root) and (root.len > 3 or util.eqlPathUtf8(dir, root));
        self.doc_watch.set(self.platform, if (inside) "" else dir, .{ .debounce_ms = 200 }, .of(App, self, onDocFolderChanged));
    }

    fn onRootChanged(self: *App) void {
        self.index.invalidate();
        self.file_tree.refresh();
        self.search_panel.rerun();
        self.reloadIfChanged();
    }

    fn onDocFolderChanged(self: *App) void {
        self.reloadIfChanged();
    }

    /// The document, a stylesheet or macro file it uses, or one of its images changed.
    fn reloadIfChanged(self: *App) void {
        if (self.doc.changedOnDisk()) self.doc.reload();
    }

    fn onFileChosen(self: *App, t: *filetree.FileTree) void {
        var wp = util.WidePath.init(self.gpa, t.chosen) catch return;
        defer wp.deinit(self.gpa);
        if (util.eqlPath(wp.slice(), self.doc.docPath())) return;
        self.doc.pushHistory();
        self.openFile(wp.slice());
    }

    fn findByName(ctx: *anyopaque, name: []const u16, buf: *[util.max_path]u16) ?[:0]const u16 {
        const self: *App = @ptrCast(@alignCast(ctx));
        const name_u8 = util.wideToUtf8Alloc(self.gpa, name) catch return null;
        defer self.gpa.free(name_u8);
        const p = self.index.findByName(name_u8) orelse return null;
        return util.utf8ToUtf16z(p, buf);
    }

    /// Ctrl+Shift+F: the Search tab, the selection (a short one, on one line) as the query.
    fn cmdSearchFolder(self: *App, _: *lt.MenuItem) void {
        if (!self.sidebar_shown) self.showSidebar(true);
        self.tabs.select(2);
        var prefill: ?[]const u8 = null;
        const sel = if (self.doc.hasSelection()) self.doc.selectedText(self.gpa) else null;
        defer if (sel) |t| self.gpa.free(t);
        if (sel) |t| {
            const trimmed = std.mem.trim(u8, t, " \t");
            if (trimmed.len > 0 and trimmed.len <= 120 and std.mem.indexOfAny(u8, trimmed, "\r\n\t") == null) prefill = trimmed;
        }
        self.search_panel.focus(self.ui, prefill);
    }

    fn onSearchJump(self: *App, p: *searchpanel.SearchPanel) void {
        const j = p.jump;
        var wp = util.WidePath.init(self.gpa, j.path) catch return;
        defer wp.deinit(self.gpa);
        self.doc.pushHistory();
        if (!util.eqlPath(wp.slice(), self.doc.docPath())) {
            if (!self.doc.loadFile(wp.slice(), false)) return self.setStatus("Can't read the file", .{});
        }
        self.doc.jumpToSourceMatch(j.byte_offset, j.query, j.before, j.after);
    }

    /// Ctrl+P: the Files tab's filter box.
    fn cmdFilterFiles(self: *App, _: *lt.MenuItem) void {
        if (!self.sidebar_shown) self.showSidebar(true);
        self.tabs.select(1);
        self.file_tree.focusFilter(self.ui);
    }

    fn cmdUp(self: *App, _: *lt.MenuItem) void {
        self.file_tree.goUp();
    }
    fn cmdFilesExpand(self: *App, _: *lt.MenuItem) void {
        self.file_tree.expandAll();
    }
    fn cmdFilesCollapse(self: *App, _: *lt.MenuItem) void {
        self.file_tree.collapseAll();
    }
    /// Hides folders with no Markdown beneath them (a background scan decides).
    fn cmdOnlyMarkdown(self: *App, item: *lt.MenuItem) void {
        self.saved.only_markdown = item.checked;
        self.file_tree.setOnlyMarkdown(item.checked);
    }

    // ------------------------------------------------------------ warnings

    fn onDocWarnings(self: *App, d: *DocView) void {
        const path = util.utf16ToUtf8Buf(d.docPath(), &self.warn_path);
        self.warn_bar.refresh(d.warningList(), path, self.ui.theme.is_dark);
    }

    fn onWarningJump(self: *App, bar: *warnbar.Bar) void {
        self.doc.jumpToBlock(bar.jump_block);
    }

    fn onWarningsCopied(self: *App, msg: []const u8) void {
        self.setStatus("{s}", .{msg});
    }

    // ------------------------------------------------------------ find

    fn openFind(self: *App) void {
        if (self.doc.doc == null) return;
        self.find_bar.setVisible(true);
        self.ui.setFocus(self.find_box.widget());
        self.find_box.selectAll();
        self.doc.find(self.find_box.text());
    }

    fn closeFind(self: *App) void {
        self.doc.closeFind();
    }

    fn onDocFind(self: *App, d: *DocView) void {
        var buf: [64]u8 = undefined;
        self.find_count.setText(d.findStatus(&buf)) catch {};
        if (!d.find_open and self.find_bar.isVisible()) {
            const had_focus = if (self.ui.focused) |f| self.find_bar.isAncestorOrSelf(f) else false;
            self.find_bar.setVisible(false);
            if (had_focus) self.ui.setFocus(d.widget());
        }
    }

    fn onFindChange(self: *App, tb: *lt.TextBox) void {
        self.doc.find(tb.text());
    }
    /// Enter: the next match; Shift+Enter: the previous one.
    fn onFindSubmit(self: *App, _: *lt.TextBox) void {
        self.doc.findStep(if (w.GetKeyState(w.VK_SHIFT) < 0) -1 else 1);
    }
    fn onFindPrev(self: *App, _: *lt.Button) void {
        self.doc.findStep(-1);
    }
    fn onFindNext(self: *App, _: *lt.Button) void {
        self.doc.findStep(1);
    }
    fn onFindClose(self: *App, _: *lt.Button) void {
        self.closeFind();
    }
    fn cmdFind(self: *App, _: *lt.MenuItem) void {
        self.openFind();
    }
    fn cmdFindNext(self: *App, _: *lt.MenuItem) void {
        if (self.doc.find_open and self.doc.find_len > 0) self.doc.findStep(1) else self.openFind();
    }
    fn cmdFindPrev(self: *App, _: *lt.MenuItem) void {
        if (self.doc.find_open and self.doc.find_len > 0) self.doc.findStep(-1) else self.openFind();
    }

    fn cmdUndo(self: *App, _: *lt.MenuItem) void {
        self.doc.stepUndo(false);
    }
    fn cmdRedo(self: *App, _: *lt.MenuItem) void {
        self.doc.stepUndo(true);
    }

    fn cmdCopy(self: *App, _: *lt.MenuItem) void {
        if (self.ui.focused) |f| if (self.warn_bar.widget().isAncestorOrSelf(f)) return self.warn_bar.copySelectedOrAll();
        _ = self.doc.copySelection();
    }
    fn cmdSelectAll(self: *App, _: *lt.MenuItem) void {
        self.doc.selectAll();
    }
    fn cmdExpand(self: *App, _: *lt.MenuItem) void {
        self.doc.expandSelection();
    }
    fn cmdShrink(self: *App, _: *lt.MenuItem) void {
        self.doc.shrinkSelection();
    }
    fn cmdCaret(self: *App, _: *lt.MenuItem) void {
        self.doc.toggleCaretBrowsing();
    }

    fn cmdBack(self: *App, _: *lt.MenuItem) void {
        self.doc.navigate(.back);
    }
    fn cmdForward(self: *App, _: *lt.MenuItem) void {
        self.doc.navigate(.forward);
    }
    fn onBackButton(self: *App, _: *lt.Button) void {
        self.doc.navigate(.back);
    }
    fn onForwardButton(self: *App, _: *lt.Button) void {
        self.doc.navigate(.forward);
    }

    fn onThemeChanged(self: *App, ui: *lt.Ui) void {
        self.doc.setDark(ui.theme.is_dark);
        self.onDocWarnings(self.doc);
    }

    /// "name — rubrikator · mode · timings" (with --trace: the startup marks and paint time).
    fn updateTitle(self: *App) void {
        const win = self.ui.window orelse return;
        var name_buf: [512]u8 = undefined;
        const shown = self.doc.docPath();
        const name_start = if (std.mem.lastIndexOfScalar(u16, shown, '\\')) |i| i + 1 else 0;
        const name = util.utf16ToUtf8Buf(shown[name_start..], &name_buf);
        const sep: []const u8 = if (name.len > 0) " \u{2014} " else "";
        var info_buf: [400]u8 = undefined;
        const info: []const u8 = if (self.doc.doc == null) "" else if (self.trace.on)
            self.trace.text(&info_buf, self.doc.paint_ms)
        else
            self.timings(&info_buf);
        const t = std.fmt.bufPrint(&self.title_buf, "{s}{s}" ++ app_name ++ "{s}", .{ name, sep, info }) catch app_name;
        win.setTitle(t) catch {};
    }

    fn timings(self: *App, buf: []u8) []const u8 {
        var start_buf: [40]u8 = undefined;
        const start = if (self.startup_ms > 0) std.fmt.bufPrint(&start_buf, "start {d:.1} ms, ", .{self.startup_ms}) catch "" else "";
        return std.fmt.bufPrint(buf, "  \u{00b7}  {s}  \u{00b7}  {s}parse {d:.2} ms, layout {d:.1} ms", .{ self.doc.dialect.name(), start, self.doc.parse_ms, self.doc.layout_ms }) catch "";
    }

    fn cmdZoomIn(self: *App, _: *lt.MenuItem) void {
        self.doc.zoom(1.1);
    }
    fn cmdZoomOut(self: *App, _: *lt.MenuItem) void {
        self.doc.zoom(1.0 / 1.1);
    }
    fn cmdZoomReset(self: *App, _: *lt.MenuItem) void {
        self.doc.resetZoom();
    }
    fn cmdCommonMark(self: *App, _: *lt.MenuItem) void {
        self.doc.setDialect(.commonmark);
    }
    fn cmdGitHub(self: *App, _: *lt.MenuItem) void {
        self.doc.setDialect(.github);
    }
    fn cmdObsidian(self: *App, _: *lt.MenuItem) void {
        self.doc.setDialect(.obsidian);
    }
    fn cmdReload(self: *App, _: *lt.MenuItem) void {
        self.doc.reload();
    }

    fn cmdExit(self: *App, _: *lt.MenuItem) void {
        if (self.ui.window) |win| win.close();
    }
    /// Help > Register / Unregister: the same as --register / --unregister.
    fn cmdRegister(self: *App, _: *lt.MenuItem) void {
        _ = registerShell(self.platform, self.ui.window, .register);
    }
    fn cmdUnregister(self: *App, _: *lt.MenuItem) void {
        _ = registerShell(self.platform, self.ui.window, .unregister);
    }
    fn cmdUsage(self: *App, _: *lt.MenuItem) void {
        _ = self.platform.messageBox(self.ui.window, .{ .title = app_name, .text = comptime usageText("\n"), .icon = .info });
    }
    /// System follows Windows' app mode (lattice also darkens the title bar to match).
    fn setThemeMode(self: *App, mode: lt.ThemeMode) void {
        self.ui.setThemeMode(mode);
        self.checkTheme(mode);
        // Remembered (unlike --light / --dark, which last one run).
        self.saved.theme = switch (mode) {
            .system => 0,
            .light => 1,
            .dark => 2,
        };
    }
    fn checkTheme(self: *App, mode: lt.ThemeMode) void {
        for (self.theme_items, [_]lt.ThemeMode{ .system, .light, .dark }) |it, m| {
            if (it) |item| item.checked = m == mode;
        }
    }
    fn cmdThemeSystem(self: *App, _: *lt.MenuItem) void {
        self.setThemeMode(.system);
    }
    fn cmdThemeLight(self: *App, _: *lt.MenuItem) void {
        self.setThemeMode(.light);
    }
    fn cmdThemeDark(self: *App, _: *lt.MenuItem) void {
        self.setThemeMode(.dark);
    }
};

/// One folder watched for live reload (Platform.watchDirectory), replaced when the folder
/// changes.
const Watch = struct {
    dw: ?*lt.DirWatch = null,
    path: [4096]u8 = undefined,
    len: usize = 0,
    subtree: bool = false,

    /// Watches `dir` (UTF-8; nothing when empty); keeps the current watch if it's the same.
    fn set(self: *Watch, platform: *lt.Platform, dir: []const u8, opts: lt.DirWatchOptions, task: lt.Task) void {
        if (self.dw != null and self.subtree == opts.subtree and util.eqlPathUtf8(dir, self.path[0..self.len])) return;
        self.stop();
        if (dir.len == 0 or dir.len > self.path.len) return;
        self.dw = platform.watchDirectory(dir, opts, task) catch null;
        if (self.dw == null) return;
        @memcpy(self.path[0..dir.len], dir);
        self.len = dir.len;
        self.subtree = opts.subtree;
    }

    fn stop(self: *Watch) void {
        if (self.dw) |d| d.destroy();
        self.dw = null;
        self.len = 0;
    }
};

/// `--trace`: when each startup step finished (ms since the process started), for the
/// title bar.
pub const Trace = struct {
    on: bool = false,
    marks: [12]Mark = undefined,
    n: usize = 0,

    const Mark = struct { name: []const u8, ms: f64 };

    pub fn mark(t: *Trace, name: []const u8) void {
        if (!t.on or t.n >= t.marks.len) return;
        t.marks[t.n] = .{ .name = name, .ms = util.msSinceProcessStart() };
        t.n += 1;
    }

    fn text(t: *const Trace, buf: []u8, paint_ms: f64) []const u8 {
        var n: usize = 0;
        n += (std.fmt.bufPrint(buf[n..], " | ", .{}) catch return "").len;
        for (t.marks[0..t.n]) |m| n += (std.fmt.bufPrint(buf[n..], "{s} {d:.0}  ", .{ m.name, m.ms }) catch break).len;
        n += (std.fmt.bufPrint(buf[n..], "| paint {d:.1} ms", .{paint_ms}) catch return buf[0..n]).len;
        return buf[0..n];
    }
};

/// The command line.
pub const Args = struct {
    path: ?[]const u8 = null,
    theme: ?lt.ThemeMode = null,
    software: bool = false,
    trace: bool = false,
    help: bool = false,
    shell: enum { none, register, unregister } = .none,

    pub fn parse(args: []const []const u8) Args {
        var a: Args = .{};
        for (args) |arg| {
            if (eqlAny(arg, &.{ "-h", "--help", "-?", "/?" })) {
                a.help = true;
            } else if (std.mem.eql(u8, arg, "--register")) {
                a.shell = .register;
            } else if (std.mem.eql(u8, arg, "--unregister")) {
                a.shell = .unregister;
            } else if (std.mem.eql(u8, arg, "--light")) {
                a.theme = .light;
            } else if (std.mem.eql(u8, arg, "--dark")) {
                a.theme = .dark;
            } else if (std.mem.eql(u8, arg, "--software")) {
                a.software = true;
            } else if (std.mem.eql(u8, arg, "--gpu")) {
                a.software = false; // the default, still accepted
            } else if (std.mem.eql(u8, arg, "--trace")) {
                a.trace = true;
            } else if (std.mem.startsWith(u8, arg, "--")) {
                a.help = true;
            } else {
                a.path = arg;
            }
        }
        return a;
    }

    fn eqlAny(s: []const u8, list: []const []const u8) bool {
        for (list) |x| if (std.mem.eql(u8, s, x)) return true;
        return false;
    }
};

pub fn main(init: std.process.Init) !void {
    const entry_ms = util.msSinceProcessStart();
    const gpa = init.gpa;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    const args = Args.parse(argv[1..]);

    var platform: lt.Platform = undefined;
    try platform.init(gpa, init.io, .{ .software = args.software });
    defer platform.deinit();

    if (args.help) return showUsage(&platform);
    if (args.shell != .none) {
        if (!registerShell(&platform, null, if (args.shell == .register) .register else .unregister)) std.process.exit(1);
        return;
    }

    var app: App = .init(gpa, init.io, &platform);
    defer app.deinit();
    app.trace.on = args.trace;
    if (args.trace) {
        app.trace.marks[0] = .{ .name = "entry", .ms = entry_ms };
        app.trace.n = 1;
    }
    try app.build(args.theme);
    defer app.ui.destroy();

    if (args.path) |p| app.openPath(p) else app.openLastFolder();
    app.timed_start = app.doc.doc != null;
    app.updateTitle();
    app.ui.show();
    app.trace.mark("shown");
    platform.run();
}

test "command line" {
    const a = Args.parse(&.{ "--dark", "--software", "notes" });
    try std.testing.expectEqual(lt.ThemeMode.dark, a.theme.?);
    try std.testing.expect(a.software and !a.help);
    try std.testing.expectEqualStrings("notes", a.path.?);
    try std.testing.expect(Args.parse(&.{"/?"}).help);
    try std.testing.expect(Args.parse(&.{"--bogus"}).help);
    try std.testing.expect(!Args.parse(&.{ "--software", "--gpu" }).software);
}

test "relative folder link resolution and README lookup" {
    var full: [util.max_path]u16 = undefined;
    const base_doc = w.L("C:\\repo\\rubrikator\\README.md");

    const sibling = DocView.resolveLocalFrom(base_doc, .{ .target = "../lattice" }, null, &full).?;
    try std.testing.expectEqualSlices(u16, w.L("C:\\repo\\lattice"), sibling);

    const sub = DocView.resolveLocalFrom(base_doc, .{ .target = "docs/#section" }, null, &full).?;
    const sub_u8 = try util.wideToUtf8Alloc(std.testing.allocator, sub);
    defer std.testing.allocator.free(sub_u8);
    try std.testing.expectEqualStrings("C:\\repo\\rubrikator\\docs", files.trimSlash(sub_u8));

    const parent = DocView.resolveLocalFrom(base_doc, .{ .target = ".." }, null, &full).?;
    try std.testing.expectEqualSlices(u16, w.L("C:\\repo"), parent);

    // Real workspace folders: root has README.md, docs/ has none.
    const root_dir = util.fullPathUtf8Alloc(std.testing.allocator, ".").?;
    defer std.testing.allocator.free(root_dir);
    var doc_buf: [4096]u8 = undefined;
    const readme = App.findFolderDoc(root_dir, &doc_buf).?;
    try std.testing.expect(std.mem.endsWith(u8, readme, "\\README.md"));

    const docs_dir = util.fullPathUtf8Alloc(std.testing.allocator, "docs").?;
    defer std.testing.allocator.free(docs_dir);
    try std.testing.expect(util.isFolderUtf8(docs_dir));
    try std.testing.expect(App.findFolderDoc(docs_dir, &doc_buf) == null);

    // Explorer `"%V"` on a drive root arrives as `D:"` due to `\"` quote escaping.
    var nbuf: [util.max_path]u8 = undefined;
    try std.testing.expectEqualStrings("D:\\", App.normalizeInputPath("D:\"", &nbuf));
    try std.testing.expectEqualStrings("notes", App.normalizeInputPath("notes", &nbuf));
}
