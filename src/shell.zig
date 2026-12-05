//! Per-user Explorer integration (HKCU, no admin): `rubrikator --register` / `--unregister`,
//! and the same two commands in the Help menu. Windows won't let an app make itself the
//! default; this adds rubrikator to "Open with" for the Markdown extensions, so you can pick
//! it once and tick "Always", and an "Open in rubrikator" command for folders (on a folder,
//! and on the background inside one).

const std = @import("std");
const w = @import("win32.zig");
const L = w.L;

pub const progid = "rubrikator.markdown";
pub const exts = [_][]const u8{ ".md", ".markdown", ".mdown", ".mkd", ".mkdn", ".mdwn", ".mdx" };
const classes = "Software\\Classes\\";
const app_key = classes ++ "Applications\\rubrikator.exe";
const folder_verbs = [_][]const u8{ "Directory\\shell\\rubrikator", "Directory\\Background\\shell\\rubrikator" };

pub const registered_text = "rubrikator is registered for Markdown files, and folders have an \"Open in rubrikator\" command.\n\n" ++
    "To make it the default: right-click a .md file \u{2192} Open with \u{2192} Choose another app \u{2192} rubrikator, and tick \"Always use this app\".\n\n" ++
    "Register again if you move rubrikator.exe.";
pub const unregistered_text = "rubrikator's file associations and folder command were removed.";

fn setStr(key: w.WSTR, name: ?w.WSTR, value: []const u16) bool {
    // `value` is followed by a NUL in memory; the size includes it.
    return w.RegSetKeyValueW(w.HKEY_CURRENT_USER, key, name, w.REG_SZ, value.ptr, @intCast((value.len + 1) * 2)) == 0;
}

/// Writes the entries for the running exe. Returns an error message, or null.
pub fn register() ?[]const u8 {
    @setEvalBranchQuota(20000);
    var exe: [1024]u16 = undefined;
    const n = w.GetModuleFileNameW(null, &exe, exe.len);
    if (n == 0 or n >= exe.len) return "Could not find where rubrikator.exe is.";

    var cmd: [1100]u16 = undefined;
    var dir_cmd: [1100]u16 = undefined;
    var icon: [1100]u16 = undefined;
    const cmd_s = join(&cmd, &.{ L("\""), exe[0..n], L("\" \"%1\"") });
    const dir_cmd_s = join(&dir_cmd, &.{ L("\""), exe[0..n], L("\" \"%V\"") }); // %V: the folder
    const icon_s = join(&icon, &.{ L("\""), exe[0..n], L("\",0") });

    var ok = true;
    ok = ok and setStr(L(classes ++ progid), null, L("Markdown document"));
    ok = ok and setStr(L(classes ++ progid ++ "\\DefaultIcon"), null, icon_s);
    ok = ok and setStr(L(classes ++ progid ++ "\\shell\\open\\command"), null, cmd_s);
    ok = ok and setStr(L(app_key ++ "\\shell\\open\\command"), null, cmd_s);
    inline for (exts) |ext| {
        ok = ok and w.RegSetKeyValueW(w.HKEY_CURRENT_USER, L(classes ++ ext ++ "\\OpenWithProgids"), L(progid), w.REG_NONE, null, 0) == 0;
        ok = ok and setStr(L(app_key ++ "\\SupportedTypes"), L(ext), L(""));
    }
    // Folders: right-click a folder, or the empty space inside one.
    inline for (folder_verbs) |verb| {
        ok = ok and setStr(L(classes ++ verb), null, L("Open in rubrikator"));
        ok = ok and setStr(L(classes ++ verb), L("Icon"), icon_s);
        ok = ok and setStr(L(classes ++ verb ++ "\\command"), null, dir_cmd_s);
    }
    if (!ok) return "Writing the registry entries failed.";
    w.SHChangeNotify(w.SHCNE_ASSOCCHANGED, 0, null, null);
    return null;
}

/// Removes everything `register` wrote.
pub fn unregister() void {
    @setEvalBranchQuota(20000);
    _ = w.RegDeleteTreeW(w.HKEY_CURRENT_USER, L(classes ++ progid));
    _ = w.RegDeleteTreeW(w.HKEY_CURRENT_USER, L(app_key));
    inline for (folder_verbs) |verb| _ = w.RegDeleteTreeW(w.HKEY_CURRENT_USER, L(classes ++ verb));
    inline for (exts) |ext| {
        _ = w.RegDeleteKeyValueW(w.HKEY_CURRENT_USER, L(classes ++ ext ++ "\\OpenWithProgids"), L(progid));
    }
    w.SHChangeNotify(w.SHCNE_ASSOCCHANGED, 0, null, null);
}

/// Concatenates into `buf`, NUL-terminates, returns the slice without the NUL.
fn join(buf: []u16, parts: []const []const u16) []const u16 {
    var n: usize = 0;
    for (parts) |p| {
        @memcpy(buf[n..][0..p.len], p);
        n += p.len;
    }
    buf[n] = 0;
    return buf[0..n];
}

test "join" {
    var buf: [32]u16 = undefined;
    const s = join(&buf, &.{ L("\""), L("a.exe"), L("\" \"%1\"") });
    try std.testing.expectEqualSlices(u16, L("\"a.exe\" \"%1\""), s);
    try std.testing.expectEqual(@as(u16, 0), buf[s.len]);
}
