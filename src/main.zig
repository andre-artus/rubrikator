//! rubrikator: a Markdown viewer for Windows. The window, menus, side panels and trees are
//! lattice controls; the document is drawn by the renderer in `docview.zig` and the files it
//! uses (copied from mdview).
//!
//!     rubrikator [options] [file.md | folder]

const std = @import("std");
const lt = @import("lattice");
const w = @import("win32.zig");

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
    /// The document area (the welcome text until the renderer arrives).
    doc_area: *lt.Widget = undefined,
    sidebar_shown: bool = true,
    trace: bool = false,
    status_buf: [1024]u8 = undefined,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, platform: *lt.Platform) App {
        return .{ .gpa = gpa, .io = io, .platform = platform };
    }

    pub fn deinit(self: *App) void {
        _ = self;
    }

    // ------------------------------------------------------------ building

    pub fn build(self: *App, theme_mode: lt.ThemeMode) !void {
        const gpa = self.gpa;
        self.ui = try lt.Ui.create(gpa, self.platform, .{
            .window = .{ .title = app_name, .width = 1100, .height = 760, .min_width = 480, .min_height = 320, .icon = 1, .accept_files = true },
            .theme_mode = theme_mode,
        });

        const menu = try lt.MenuBar.create(gpa, .{ .layout = .{ .row = 0 } });
        try self.buildMenus(menu);
        const tools = try self.buildToolBar();
        tools.layout.row = 1;

        self.status = try lt.Label.create(gpa, .{ .text = "Open a Markdown file or a folder", .ellipsis = true });
        const status_bar = try lt.StatusBar.create(gpa, .{ .children = &.{self.status.widget()}, .layout = .{ .row = 3, .padding = .{ .left = 12, .right = 12, .top = 3, .bottom = 3 } } });

        self.tabs = try lt.TabView.create(gpa, .{ .pages = &.{
            .{ .title = "Contents", .icon = lt.icons.contents, .content = try placeholder(gpa, "No headings") },
            .{ .title = "Files", .icon = lt.icons.folder, .content = try placeholder(gpa, "No folder open") },
            .{ .title = "Search", .icon = lt.icons.search, .content = try placeholder(gpa, "Search the folder") },
        } });
        self.doc_area = try placeholder(gpa, "Open a Markdown file (Ctrl+O) or a folder (Ctrl+Shift+O)");
        self.split = try lt.Splitter.create(gpa, .{ .first = self.tabs.widget(), .second = self.doc_area, .position = 260, .min_first = 160, .min_second = 300 });
        self.split.widget().layout.row = 2;

        const root = try lt.Grid.create(gpa, .{ .rows = &.{ .auto, .auto, .fill, .auto }, .children = &.{ menu.widget(), tools, self.split.widget(), status_bar.widget() } });
        self.ui.setRoot(root.widget());
    }

    fn placeholder(gpa: std.mem.Allocator, text: []const u8) !*lt.Widget {
        const l = try lt.Label.create(gpa, .{ .text = text, .variant = .muted, .wrap = true, .layout = .{ .align_x = .center, .align_y = .center, .padding = .all(16) } });
        return l.widget();
    }

    fn buildMenus(self: *App, bar: *lt.MenuBar) !void {
        const file = try bar.addMenu("&File");
        _ = try file.add(.{ .text = "&Open file…", .shortcut = "Ctrl+O", .icon = lt.icons.open, .on_click = .of(App, self, cmdOpenFile) });
        _ = try file.add(.{ .text = "Open &folder…", .shortcut = "Ctrl+Shift+O", .icon = lt.icons.folder_open, .on_click = .of(App, self, cmdOpenFolder) });
        try file.addSeparator();
        _ = try file.add(.{ .text = "&Close", .shortcut = "Ctrl+F4", .icon = lt.icons.close, .on_click = .of(App, self, cmdExit) });

        const view = try bar.addMenu("&View");
        _ = try view.add(.{ .text = "&Sidebar", .shortcut = "Ctrl+B", .icon = lt.icons.sidebar, .checkable = true, .checked = self.sidebar_shown, .on_click = .of(App, self, cmdSidebar) });
        try view.addSeparator();
        const theme = try view.addSubmenu("&Theme");
        _ = try theme.add(.{ .text = "&System", .on_click = .of(App, self, cmdThemeSystem) });
        _ = try theme.add(.{ .text = "&Light", .on_click = .of(App, self, cmdThemeLight) });
        _ = try theme.add(.{ .text = "&Dark", .on_click = .of(App, self, cmdThemeDark) });

        const help = try bar.addMenu("&Help");
        _ = try help.add(.{ .text = "&Command line…", .icon = lt.icons.help, .on_click = .of(App, self, cmdUsage) });
    }

    fn buildToolBar(self: *App) !*lt.Widget {
        const gpa = self.gpa;
        const tb = try lt.ToolBar.create(gpa, .{ .children = &.{
            try lt.ToolBar.iconButton(gpa, lt.icons.sidebar, "Sidebar (Ctrl+B)", .of(App, self, onSidebarButton)),
        } });
        return tb.widget();
    }

    // ------------------------------------------------------------ status

    pub fn setStatus(self: *App, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&self.status_buf, fmt, args) catch return;
        self.status.setText(s) catch {};
    }

    // ------------------------------------------------------------ sidebar

    fn showSidebar(self: *App, on: bool) void {
        self.sidebar_shown = on;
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

    /// Opens a file or a folder (relative paths are resolved).
    pub fn openPath(self: *App, path: []const u8) void {
        self.setStatus("{s}", .{path});
    }

    fn cmdExit(self: *App, _: *lt.MenuItem) void {
        if (self.ui.window) |win| win.close();
    }
    fn cmdUsage(self: *App, _: *lt.MenuItem) void {
        _ = self.platform.messageBox(self.ui.window, .{ .title = app_name, .text = comptime usageText("\n"), .icon = .info });
    }
    fn cmdThemeSystem(self: *App, _: *lt.MenuItem) void {
        self.ui.setThemeMode(.system);
    }
    fn cmdThemeLight(self: *App, _: *lt.MenuItem) void {
        self.ui.setThemeMode(.light);
    }
    fn cmdThemeDark(self: *App, _: *lt.MenuItem) void {
        self.ui.setThemeMode(.dark);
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
    const gpa = init.gpa;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    const args = Args.parse(argv[1..]);

    var platform: lt.Platform = undefined;
    try platform.init(gpa, .{ .software = args.software });
    defer platform.deinit();

    if (args.help) return showUsage(&platform);

    var app: App = .init(gpa, init.io, &platform);
    defer app.deinit();
    app.trace = args.trace;
    try app.build(args.theme orelse .system);
    defer app.ui.destroy();

    if (args.path) |p| app.openPath(p);
    app.ui.show();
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
