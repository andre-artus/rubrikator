//! What rubrikator remembers between runs, in HKCU\Software\rubrikator (the recent lists
//! live there too, see recent.zig): the sidebar, its tab and the last folder. Missing or
//! odd values fall back to the defaults.

const std = @import("std");
const w = @import("win32.zig");
const util = @import("util.zig");
const L = w.L;

pub const key = L("Software\\rubrikator");

pub const Settings = struct {
    sidebar: bool = true,
    /// The sidebar tab: 0 Contents, 1 Files, 2 Search.
    tab: u32 = 0,
    /// The folder at the top of the Files tree when rubrikator closed (empty: none).
    folder: [util.max_path]u16 = undefined,
    folder_len: usize = 0,

    pub fn load() Settings {
        var s: Settings = .{};
        s.sidebar = getDword(L("Sidebar"), 1, 0, 1) != 0;
        s.tab = getDword(L("Tab"), s.tab, 0, 2);
        s.folder_len = getString(L("Folder"), &s.folder);
        return s;
    }

    pub fn save(s: *const Settings) void {
        setDword(L("Sidebar"), @intFromBool(s.sidebar));
        setDword(L("Tab"), s.tab);
        setString(L("Folder"), s.lastFolder());
    }

    pub fn lastFolder(s: *const Settings) []const u16 {
        return s.folder[0..s.folder_len];
    }

    pub fn setFolder(s: *Settings, dir: []const u16) void {
        s.folder_len = if (dir.len < s.folder.len) dir.len else 0;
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

/// Reads a string value into `buf` (no NUL); returns its length, 0 when missing.
pub fn getString(name: w.WSTR, buf: []u16) usize {
    var len: u32 = @intCast(buf.len * 2);
    if (w.RegGetValueW(w.HKEY_CURRENT_USER, key, name, w.RRF_RT_REG_SZ, null, buf.ptr, &len) != 0) return 0;
    return std.mem.indexOfScalar(u16, buf[0 .. len / 2], 0) orelse len / 2;
}

/// Writes a string value (removes it when empty).
pub fn setString(name: w.WSTR, v: []const u16) void {
    if (v.len == 0) {
        _ = w.RegDeleteKeyValueW(w.HKEY_CURRENT_USER, key, name);
        return;
    }
    var buf: [util.max_path + 1]u16 = undefined;
    if (v.len >= buf.len) return;
    @memcpy(buf[0..v.len], v);
    buf[v.len] = 0;
    _ = w.RegSetKeyValueW(w.HKEY_CURRENT_USER, key, name, w.REG_SZ, &buf, @intCast((v.len + 1) * 2));
}
