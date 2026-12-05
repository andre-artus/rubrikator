//! Recent folders and files (12 of each, most recent first), kept in HKCU as newline-
//! separated paths. Ported from mdview without its UI: the app shows them in the File menu,
//! the toolbar's Recent menu and the welcome screen.

const std = @import("std");
const w = @import("win32.zig");
const L = w.L;

pub const max_entries: usize = 12;

pub const ItemKind = enum { folder, file };
pub const ItemRef = struct {
    kind: ItemKind,
    index: usize,

    pub fn eql(a: ?ItemRef, b: ?ItemRef) bool {
        if (a == null or b == null) return a == null and b == null;
        return a.?.kind == b.?.kind and a.?.index == b.?.index;
    }
};

pub const Entry = struct {
    path: [:0]u16,
    exists: bool = true,
};

/// Case-insensitive, slash-normalized path list capped at `max_entries` (most recent first).
pub const List = struct {
    items: std.ArrayList(Entry) = .empty,

    pub fn deinit(self: *List, alloc: std.mem.Allocator) void {
        self.clear(alloc);
        self.items.deinit(alloc);
    }

    pub fn clear(self: *List, alloc: std.mem.Allocator) void {
        for (self.items.items) |e| alloc.free(e.path);
        self.items.clearRetainingCapacity();
    }

    pub fn removeAt(self: *List, alloc: std.mem.Allocator, idx: usize) void {
        if (idx >= self.items.items.len) return;
        const removed = self.items.orderedRemove(idx);
        alloc.free(removed.path);
    }

    /// Inserts or moves `raw_path` to the front. Returns true if the stored list changed.
    pub fn record(self: *List, alloc: std.mem.Allocator, raw_path: []const u16) bool {
        const p = trimSlash(raw_path);
        if (p.len == 0) return false;

        var existing_idx: ?usize = null;
        for (self.items.items, 0..) |e, i| {
            if (eqlFold(e.path, p)) {
                existing_idx = i;
                break;
            }
        }

        if (existing_idx) |idx| {
            if (idx == 0) {
                const same_case = std.mem.eql(u16, self.items.items[0].path, p);
                const was_exists = self.items.items[0].exists;
                self.items.items[0].exists = true;
                if (!same_case) {
                    const dup = alloc.dupeSentinel(u16, p, 0) catch return !was_exists;
                    alloc.free(self.items.items[0].path);
                    self.items.items[0].path = dup;
                    return true;
                }
                return !was_exists;
            }
            const old = self.items.orderedRemove(idx);
            const dup = alloc.dupeSentinel(u16, p, 0) catch old.path;
            if (dup.ptr != old.path.ptr) alloc.free(old.path);
            self.items.insert(alloc, 0, .{ .path = dup, .exists = true }) catch {
                alloc.free(dup);
                return false;
            };
            return true;
        }

        const dup = alloc.dupeSentinel(u16, p, 0) catch return false;
        self.items.insert(alloc, 0, .{ .path = dup, .exists = true }) catch {
            alloc.free(dup);
            return false;
        };
        while (self.items.items.len > max_entries) {
            const tail = self.items.pop().?;
            alloc.free(tail.path);
        }
        return true;
    }

    /// Encodes as newline-delimited UTF-16LE string for REG_SZ persistence.
    pub fn encode(self: *const List, alloc: std.mem.Allocator) ![:0]u16 {
        var total: usize = 0;
        for (self.items.items, 0..) |e, i| {
            if (i > 0) total += 1;
            total += e.path.len;
        }
        const out = try alloc.allocSentinel(u16, total, 0);
        var pos: usize = 0;
        for (self.items.items, 0..) |e, i| {
            if (i > 0) {
                out[pos] = '\n';
                pos += 1;
            }
            @memcpy(out[pos..][0..e.path.len], e.path);
            pos += e.path.len;
        }
        return out;
    }

    /// Decodes newline-delimited UTF-16LE paths, deduplicating case-insensitively and capping at `max_entries`.
    pub fn decode(self: *List, alloc: std.mem.Allocator, raw: []const u16) !void {
        self.clear(alloc);
        var it = std.mem.splitAny(u16, raw, &.{ '\n', '\r', 0 });
        while (it.next()) |line| {
            const p = trimSlash(line);
            if (p.len == 0) continue;
            var dup_found = false;
            for (self.items.items) |e| {
                if (eqlFold(e.path, p)) {
                    dup_found = true;
                    break;
                }
            }
            if (dup_found) continue;
            const copy = try alloc.dupeSentinel(u16, p, 0);
            errdefer alloc.free(copy);
            try self.items.append(alloc, .{ .path = copy, .exists = true });
            if (self.items.items.len >= max_entries) break;
        }
    }
};

pub fn loadRegistry(alloc: std.mem.Allocator, key: w.WSTR, value: w.WSTR, list: *List) void {
    var size: u32 = 0;
    const rc0 = w.RegGetValueW(w.HKEY_CURRENT_USER, key, value, w.RRF_RT_REG_SZ, null, null, &size);
    if (rc0 != 0 or size < 2) {
        list.clear(alloc);
        return;
    }
    const units = size / 2;
    const buf = alloc.alloc(u16, units) catch return;
    defer alloc.free(buf);
    var actual: u32 = size;
    if (w.RegGetValueW(w.HKEY_CURRENT_USER, key, value, w.RRF_RT_REG_SZ, null, buf.ptr, &actual) != 0) return;
    const n = @min(units, actual / 2);
    list.decode(alloc, buf[0..n]) catch {};
}

pub fn saveRegistry(alloc: std.mem.Allocator, key: w.WSTR, value: w.WSTR, list: *const List) void {
    if (list.items.items.len == 0) {
        _ = w.RegDeleteKeyValueW(w.HKEY_CURRENT_USER, key, value);
        return;
    }
    const encoded = list.encode(alloc) catch return;
    defer alloc.free(encoded);
    _ = w.RegSetKeyValueW(w.HKEY_CURRENT_USER, key, value, w.REG_SZ, encoded.ptr, @intCast((encoded.len + 1) * 2));
}

pub fn refreshExists(list: *List, want_dir: bool) void {
    for (list.items.items) |*e| {
        const a = w.GetFileAttributesW(e.path);
        e.exists = a != w.INVALID_FILE_ATTRIBUTES and ((a & w.FILE_ATTRIBUTE_DIRECTORY != 0) == want_dir);
    }
}

pub const DisplayParts = struct {
    name: []const u16,
    parent: []const u16,
};

/// Splits a path into its final segment (`name`) and its parent folder (`parent`).
pub fn splitDisplay(path: []const u16) DisplayParts {
    const s = trimSlash(path);
    if (s.len <= 3) return .{ .name = s, .parent = &.{} };
    const slash = std.mem.lastIndexOfAny(u16, s, &.{ '\\', '/' }) orelse return .{ .name = s, .parent = &.{} };
    const parent = if (slash == 2 and s[1] == ':') s[0..3] else s[0..slash];
    return .{ .name = s[slash + 1 ..], .parent = parent };
}

/// Truncates a long parent folder path from the middle/left while keeping drive prefix and nearest subfolders.
pub fn truncateParent(parent: []const u16, max_chars: usize, buf: []u16) []const u16 {
    if (parent.len <= max_chars) return parent;
    if (max_chars == 0 or buf.len == 0) return &.{};
    const cap = @min(max_chars, buf.len);
    if (cap <= 3) {
        const take = @min(parent.len, cap);
        @memcpy(buf[0..take], parent[parent.len - take ..]);
        return buf[0..take];
    }

    const has_drive = parent.len >= 3 and parent[1] == ':' and (parent[2] == '\\' or parent[2] == '/');
    if (has_drive and cap >= 6) {
        // Format: "C:\…\tail"
        const avail_tail = cap - 4; // X:\…
        if (tailSegments(parent[3..], avail_tail)) |tail| {
            buf[0] = parent[0];
            buf[1] = ':';
            buf[2] = '\\';
            buf[3] = 0x2026;
            @memcpy(buf[4..][0..tail.len], tail);
            return buf[0 .. 4 + tail.len];
        }
    }

    if (tailSegments(parent, cap - 1)) |tail| {
        buf[0] = 0x2026;
        @memcpy(buf[1..][0..tail.len], tail);
        return buf[0 .. 1 + tail.len];
    }

    const take = cap - 1;
    buf[0] = 0x2026;
    @memcpy(buf[1..][0..take], parent[parent.len - take ..]);
    return buf[0 .. 1 + take];
}

fn tailSegments(path: []const u16, budget: usize) ?[]const u16 {
    if (budget < 2) return null;
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        if (path[i] == '\\' or path[i] == '/') {
            const tail = path[i..];
            if (tail.len <= budget and tail.len > 1) return tail;
        }
    }
    return null;
}

fn trimSlash(p: []const u16) []const u16 {
    var s = p;
    while (s.len > 3 and (s[s.len - 1] == '\\' or s[s.len - 1] == '/')) s = s[0 .. s.len - 1];
    if (s.len == 2 and s[1] == ':') return p[0..@min(p.len, 3)];
    return s;
}

fn fold(c: u16) u16 {
    return if (c >= 'A' and c <= 'Z') c + 32 else if (c == '/') '\\' else c;
}

fn eqlFold(a: []const u16, b: []const u16) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (fold(x) != fold(y)) return false;
    return true;
}

test "MRU deduplication, case insensitivity, slash trimming, and capping" {
    const gpa = std.testing.allocator;
    var list: List = .{};
    defer list.deinit(gpa);

    try std.testing.expect(list.record(gpa, L("C:\\Notes\\alpha.md")));
    try std.testing.expect(list.record(gpa, L("C:\\Notes\\beta.md")));
    // Recording same path in different case moves it to front without duplicating.
    try std.testing.expect(list.record(gpa, L("c:/notes/ALPHA.md")));
    try std.testing.expectEqual(@as(usize, 2), list.items.items.len);
    try std.testing.expectEqualSlices(u16, L("c:/notes/ALPHA.md"), list.items.items[0].path);

    // Recording same front item again returns false.
    try std.testing.expect(!list.record(gpa, L("c:/notes/ALPHA.md")));

    // Trailing slash normalized for folders, while drive root kept.
    try std.testing.expect(list.record(gpa, L("C:\\Folder\\")));
    try std.testing.expectEqualSlices(u16, L("C:\\Folder"), list.items.items[0].path);
    try std.testing.expect(list.record(gpa, L("C:\\")));
    try std.testing.expectEqualSlices(u16, L("C:\\"), list.items.items[0].path);

    // Cap at max_entries (12).
    var buf: [64]u16 = undefined;
    var i: usize = 0;
    while (i < 20) : (i += 1) {
        const prefix = L("C:\\dir\\item");
        @memcpy(buf[0..prefix.len], prefix);
        buf[prefix.len] = @intCast('A' + i);
        _ = list.record(gpa, buf[0 .. prefix.len + 1]);
    }
    try std.testing.expectEqual(max_entries, list.items.items.len);
    try std.testing.expectEqualSlices(u16, L("C:\\dir\\itemT"), list.items.items[0].path);
}

test "MRU encode and decode round-trip with dedup and cap" {
    const gpa = std.testing.allocator;
    var src: List = .{};
    defer src.deinit(gpa);
    _ = src.record(gpa, L("C:\\a\\one.md"));
    _ = src.record(gpa, L("C:\\b\\two.md"));
    const encoded = try src.encode(gpa);
    defer gpa.free(encoded);

    var dst: List = .{};
    defer dst.deinit(gpa);
    try dst.decode(gpa, encoded);
    try std.testing.expectEqual(@as(usize, 2), dst.items.items.len);
    try std.testing.expectEqualSlices(u16, L("C:\\b\\two.md"), dst.items.items[0].path);
    try std.testing.expectEqualSlices(u16, L("C:\\a\\one.md"), dst.items.items[1].path);

    // Decode handles duplicate case variants, CRLF, and empty lines.
    try dst.decode(gpa, L("C:\\x\\a.md\r\n\r\nC:\\X\\A.MD\nC:\\y\\b.md\\"));
    try std.testing.expectEqual(@as(usize, 2), dst.items.items.len);
    try std.testing.expectEqualSlices(u16, L("C:\\x\\a.md"), dst.items.items[0].path);
    try std.testing.expectEqualSlices(u16, L("C:\\y\\b.md"), dst.items.items[1].path);
}

test "MRU display split and parent truncation" {
    const p1 = splitDisplay(L("C:\\Users\\alice\\notes\\guide.md"));
    try std.testing.expectEqualSlices(u16, L("guide.md"), p1.name);
    try std.testing.expectEqualSlices(u16, L("C:\\Users\\alice\\notes"), p1.parent);

    const p2 = splitDisplay(L("C:\\notes\\"));
    try std.testing.expectEqualSlices(u16, L("notes"), p2.name);
    try std.testing.expectEqualSlices(u16, L("C:\\"), p2.parent);

    const p3 = splitDisplay(L("C:\\"));
    try std.testing.expectEqualSlices(u16, L("C:\\"), p3.name);
    try std.testing.expectEqual(@as(usize, 0), p3.parent.len);

    var buf: [64]u16 = undefined;
    const t = truncateParent(L("C:\\Users\\alice\\Documents\\vault\\chapter1"), 24, &buf);
    try std.testing.expect(t.len <= 24);
    try std.testing.expectEqualSlices(u16, L("C:\\\u{2026}\\vault\\chapter1"), t);
}
