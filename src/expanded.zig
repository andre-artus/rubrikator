//! Which folders were expanded in the Files tree, per top folder: the eight most recent top
//! folders, each with up to 64 expanded subfolders (relative to it), kept in HKCU as one
//! string value ("root\n\trel\n\trel\nroot\n...").

const std = @import("std");
const w = @import("win32.zig");
const util = @import("util.zig");
const settings = @import("settings.zig");
const L = w.L;

pub const max_roots = 8;
pub const max_rels = 64;
const value = L("ExpandedFolders");

pub const Root = struct {
    path: []u16,
    /// Expanded folders relative to `path`, no leading backslash.
    rels: std.ArrayList([]u16) = .empty,

    fn deinit(r: *Root, gpa: std.mem.Allocator) void {
        for (r.rels.items) |x| gpa.free(x);
        r.rels.deinit(gpa);
        gpa.free(r.path);
    }
};

pub const Store = struct {
    gpa: std.mem.Allocator,
    /// Most recent first.
    roots: std.ArrayList(Root) = .empty,

    pub fn deinit(self: *Store) void {
        for (self.roots.items) |*r| r.deinit(self.gpa);
        self.roots.deinit(self.gpa);
    }

    pub fn lookup(self: *const Store, root: []const u16) ?*const Root {
        for (self.roots.items) |*r| if (util.eqlPath(r.path, root)) return r;
        return null;
    }

    /// Records the folders expanded under `root` (full paths; those not under it are
    /// skipped), putting `root` first.
    pub fn remember(self: *Store, root: []const u16, expanded: []const []const u16) void {
        for (self.roots.items, 0..) |*r, i| if (util.eqlPath(r.path, root)) {
            var old = self.roots.orderedRemove(i);
            old.deinit(self.gpa);
            break;
        };
        if (expanded.len == 0) return;
        var r: Root = .{ .path = self.gpa.dupe(u16, root) catch return };
        for (expanded) |full| {
            if (r.rels.items.len >= max_rels) break;
            if (full.len <= root.len + 1 or !util.isUnder(full, root)) continue;
            const start = if (root[root.len - 1] == '\\') root.len else root.len + 1;
            const rel = self.gpa.dupe(u16, full[start..]) catch continue;
            r.rels.append(self.gpa, rel) catch self.gpa.free(rel);
        }
        self.roots.insert(self.gpa, 0, r) catch return r.deinit(self.gpa);
        while (self.roots.items.len > max_roots) {
            var last = self.roots.pop().?;
            last.deinit(self.gpa);
        }
    }

    pub fn encode(self: *const Store, out: *std.ArrayList(u16)) !void {
        for (self.roots.items) |r| {
            try out.appendSlice(self.gpa, r.path);
            try out.append(self.gpa, '\n');
            for (r.rels.items) |rel| {
                try out.append(self.gpa, '\t');
                try out.appendSlice(self.gpa, rel);
                try out.append(self.gpa, '\n');
            }
        }
    }

    pub fn decode(self: *Store, text: []const u16) void {
        var it = std.mem.splitScalar(u16, text, '\n');
        var cur: ?*Root = null;
        while (it.next()) |line| {
            if (line.len == 0) continue;
            if (line[0] == '\t') {
                const r = cur orelse continue;
                if (line.len < 2 or r.rels.items.len >= max_rels) continue;
                const rel = self.gpa.dupe(u16, line[1..]) catch continue;
                r.rels.append(self.gpa, rel) catch self.gpa.free(rel);
            } else {
                cur = null;
                if (self.roots.items.len >= max_roots) continue;
                const p = self.gpa.dupe(u16, line) catch continue;
                self.roots.append(self.gpa, .{ .path = p }) catch {
                    self.gpa.free(p);
                    continue;
                };
                cur = &self.roots.items[self.roots.items.len - 1];
            }
        }
    }

    pub fn load(self: *Store) void {
        var size: u32 = 0;
        if (w.RegGetValueW(w.HKEY_CURRENT_USER, settings.key, value, w.RRF_RT_REG_SZ, null, null, &size) != 0 or size < 2) return;
        const buf = self.gpa.alloc(u16, size / 2) catch return;
        defer self.gpa.free(buf);
        var got: u32 = size;
        if (w.RegGetValueW(w.HKEY_CURRENT_USER, settings.key, value, w.RRF_RT_REG_SZ, null, buf.ptr, &got) != 0) return;
        const n = @min(buf.len, got / 2);
        self.decode(std.mem.sliceTo(buf[0..n], 0));
    }

    pub fn save(self: *const Store) void {
        var out: std.ArrayList(u16) = .empty;
        defer out.deinit(self.gpa);
        self.encode(&out) catch return;
        if (out.items.len == 0) {
            _ = w.RegDeleteKeyValueW(w.HKEY_CURRENT_USER, settings.key, value);
            return;
        }
        out.append(self.gpa, 0) catch return;
        _ = w.RegSetKeyValueW(w.HKEY_CURRENT_USER, settings.key, value, w.REG_SZ, out.items.ptr, @intCast(out.items.len * 2));
    }
};

test "expanded folders: relative paths, most recent root first, round trip" {
    const gpa = std.testing.allocator;
    var s: Store = .{ .gpa = gpa };
    defer s.deinit();
    s.remember(L("C:\\Notes"), &.{ L("C:\\Notes\\a"), L("C:\\Notes\\a\\b"), L("D:\\elsewhere") });
    s.remember(L("C:\\Other"), &.{L("C:\\Other\\x")});
    try std.testing.expectEqualSlices(u16, L("C:\\Other"), s.roots.items[0].path);
    const notes = s.lookup(L("c:\\notes")).?;
    try std.testing.expectEqual(@as(usize, 2), notes.rels.items.len);
    try std.testing.expectEqualSlices(u16, L("a\\b"), notes.rels.items[1]);

    var text: std.ArrayList(u16) = .empty;
    defer text.deinit(gpa);
    try s.encode(&text);
    var back: Store = .{ .gpa = gpa };
    defer back.deinit();
    back.decode(text.items);
    try std.testing.expectEqual(@as(usize, 2), back.roots.items.len);
    try std.testing.expectEqualSlices(u16, L("a"), back.lookup(L("C:\\Notes")).?.rels.items[0]);

    // Nothing expanded: the root is forgotten.
    s.remember(L("C:\\Notes"), &.{});
    try std.testing.expect(s.lookup(L("C:\\Notes")) == null);
    // A drive root.
    s.remember(L("D:\\"), &.{L("D:\\docs")});
    try std.testing.expectEqualSlices(u16, L("docs"), s.lookup(L("D:\\")).?.rels.items[0]);
}
