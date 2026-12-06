//! What rubrikator remembers between runs, in HKCU\Software\rubrikator (the recent lists
//! live there too, see recent.zig, and so do the expanded folders, see expanded.zig): the
//! sidebar, its tab and width, the last folder, the window's place, the zoom, the theme
//! and whether the Files tree shows only folders with Markdown. Missing or odd values fall back to the defaults.

const std = @import("std");
const w = @import("win32.zig");
const util = @import("util.zig");
const L = w.L;

pub const key = L("Software\\rubrikator");

pub const Settings = struct {
    sidebar: bool = true,
    /// The sidebar tab: 0 Contents, 1 Files, 2 Search.
    tab: u32 = 0,
    /// The folder at the top of the Files tree when rubrikator closed (empty: none), UTF-8.
    folder: [4096]u8 = undefined,
    folder_len: usize = 0,
    /// The sidebar's width in DIPs.
    sidebar_width: u32 = 260,
    /// The document's zoom in percent (50..300).
    zoom: u32 = 100,
    /// 0 system, 1 light, 2 dark.
    theme: u32 = 0,
    /// View > Files > Only folders with Markdown.
    only_markdown: bool = false,
    /// The window's restored frame (screen pixels) and whether it was maximized.
    placement: ?Placement = null,

    pub const Placement = struct { x: i32, y: i32, width: i32, height: i32, maximized: bool };

    pub fn load() Settings {
        var s: Settings = .{};
        s.sidebar = getDword(L("Sidebar"), 1, 0, 1) != 0;
        s.tab = getDword(L("Tab"), s.tab, 0, 2);
        s.folder_len = getString(L("Folder"), &s.folder);
        s.sidebar_width = getDword(L("SidebarWidth"), s.sidebar_width, 120, 4000);
        s.zoom = getDword(L("Zoom"), s.zoom, 50, 300);
        s.theme = getDword(L("Theme"), s.theme, 0, 2);
        s.only_markdown = getDword(L("OnlyMarkdownFolders"), 0, 0, 1) != 0;
        const width = getDword(L("WindowWidth"), 0, 200, 100_000);
        const height = getDword(L("WindowHeight"), 0, 150, 100_000);
        if (width > 0 and height > 0) s.placement = .{
            .x = @bitCast(getDword(L("WindowX"), 0, 0, std.math.maxInt(u32))),
            .y = @bitCast(getDword(L("WindowY"), 0, 0, std.math.maxInt(u32))),
            .width = @intCast(width),
            .height = @intCast(height),
            .maximized = getDword(L("WindowMaximized"), 0, 0, 1) != 0,
        };
        return s;
    }

    pub fn save(s: *const Settings) void {
        setDword(L("Sidebar"), @intFromBool(s.sidebar));
        setDword(L("Tab"), s.tab);
        setString(L("Folder"), s.lastFolder());
        setDword(L("SidebarWidth"), s.sidebar_width);
        setDword(L("Zoom"), s.zoom);
        setDword(L("Theme"), s.theme);
        setDword(L("OnlyMarkdownFolders"), @intFromBool(s.only_markdown));
        if (s.placement) |pl| {
            setDword(L("WindowX"), @bitCast(pl.x));
            setDword(L("WindowY"), @bitCast(pl.y));
            setDword(L("WindowWidth"), @intCast(@max(pl.width, 0)));
            setDword(L("WindowHeight"), @intCast(@max(pl.height, 0)));
            setDword(L("WindowMaximized"), @intFromBool(pl.maximized));
        }
    }

    pub fn lastFolder(s: *const Settings) []const u8 {
        return s.folder[0..s.folder_len];
    }

    pub fn setFolder(s: *Settings, dir: []const u8) void {
        s.folder_len = if (dir.len <= s.folder.len) dir.len else 0;
        @memcpy(s.folder[0..s.folder_len], dir[0..s.folder_len]);
    }
};

pub fn getDword(name: w.WSTR, default: u32, min: u32, max: u32) u32 {
    var v: u32 = 0;
    var len: u32 = @sizeOf(u32);
    if (w.RegGetValueW(w.HKEY_CURRENT_USER, key, name, w.RRF_RT_REG_DWORD, null, &v, &len) != 0) return default;
    if (v < min or v > max) return default;
    return v;
}

pub fn setDword(name: w.WSTR, v: u32) void {
    _ = w.RegSetKeyValueW(w.HKEY_CURRENT_USER, key, name, w.REG_DWORD, &v, @sizeOf(u32));
}

/// Reads a REG_SZ UTF-16 value and converts to UTF-8 in `buf`; returns its byte length, 0 when missing.
pub fn getString(name: w.WSTR, buf: []u8) usize {
    var size: u32 = 0;
    if (w.RegGetValueW(w.HKEY_CURRENT_USER, key, name, w.RRF_RT_REG_SZ, null, null, &size) != 0 or size < 2) return 0;
    const units = size / 2;
    const wide = std.heap.smp_allocator.alloc(u16, units) catch return 0;
    defer std.heap.smp_allocator.free(wide);
    var got: u32 = size;
    if (w.RegGetValueW(w.HKEY_CURRENT_USER, key, name, w.RRF_RT_REG_SZ, null, wide.ptr, &got) != 0) return 0;
    const trimmed = std.mem.sliceTo(wide[0..@min(units, got / 2)], 0);
    const utf8 = util.wideToUtf8Alloc(std.heap.smp_allocator, trimmed) catch return 0;
    defer std.heap.smp_allocator.free(utf8);
    if (utf8.len > buf.len) return 0;
    @memcpy(buf[0..utf8.len], utf8);
    return utf8.len;
}

/// Writes a UTF-8 string value as REG_SZ UTF-16 (removes it when empty).
pub fn setString(name: w.WSTR, v: []const u8) void {
    if (v.len == 0) {
        _ = w.RegDeleteKeyValueW(w.HKEY_CURRENT_USER, key, name);
        return;
    }
    var wp = util.WidePath.init(std.heap.smp_allocator, v) catch return;
    defer wp.deinit(std.heap.smp_allocator);
    const z = wp.slice();
    _ = w.RegSetKeyValueW(w.HKEY_CURRENT_USER, key, name, w.REG_SZ, z.ptr, @intCast((z.len + 1) * 2));
}
