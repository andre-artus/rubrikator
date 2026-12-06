//! Recent folders and files (12 of each, most recent first), kept in HKCU as newline-
//! separated paths. Storage only: the app shows them in the File menu,
//! the toolbar's Recent menu and the welcome screen.

const std = @import("std");
const w = @import("win32.zig");
const util = @import("util.zig");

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
    /// UTF-8 path (converted to UTF-16 only at registry / Win32 FFI boundaries).
    path: []u8,
    exists: bool = true,
};

/// Case-insensitive, slash-normalized UTF-8 path list capped at `max_entries` (most recent first).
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
    pub fn record(self: *List, alloc: std.mem.Allocator, raw_path: []const u8) bool {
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
                const same_case = std.mem.eql(u8, self.items.items[0].path, p);
                const was_exists = self.items.items[0].exists;
                self.items.items[0].exists = true;
                if (!same_case) {
                    const dup = alloc.dupe(u8, p) catch return !was_exists;
                    alloc.free(self.items.items[0].path);
                    self.items.items[0].path = dup;
                    return true;
                }
                return !was_exists;
            }
            const old = self.items.orderedRemove(idx);
            const dup = alloc.dupe(u8, p) catch old.path;
            if (dup.ptr != old.path.ptr) alloc.free(old.path);
            self.items.insert(alloc, 0, .{ .path = dup, .exists = true }) catch {
                alloc.free(dup);
                return false;
            };
            return true;
        }

        const dup = alloc.dupe(u8, p) catch return false;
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

    /// Encodes as newline-delimited UTF-8 string.
    pub fn encode(self: *const List, alloc: std.mem.Allocator) ![]u8 {
        var total: usize = 0;
        for (self.items.items, 0..) |e, i| {
            if (i > 0) total += 1;
            total += e.path.len;
        }
        const out = try alloc.alloc(u8, total);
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

    /// Decodes newline-delimited UTF-8 paths, deduplicating case-insensitively and capping at `max_entries`.
    pub fn decode(self: *List, alloc: std.mem.Allocator, raw: []const u8) !void {
        self.clear(alloc);
        var it = std.mem.splitAny(u8, raw, &.{ '\n', '\r', 0 });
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
            const copy = try alloc.dupe(u8, p);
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
    const utf8 = util.wideToUtf8Alloc(alloc, std.mem.sliceTo(buf[0..n], 0)) catch return;
    defer alloc.free(utf8);
    list.decode(alloc, utf8) catch {};
}

pub fn saveRegistry(alloc: std.mem.Allocator, key: w.WSTR, value: w.WSTR, list: *const List) void {
    if (list.items.items.len == 0) {
        _ = w.RegDeleteKeyValueW(w.HKEY_CURRENT_USER, key, value);
        return;
    }
    const encoded = list.encode(alloc) catch return;
    defer alloc.free(encoded);
    const wide = std.unicode.wtf8ToWtf16LeAllocZ(alloc, encoded) catch return;
    defer alloc.free(wide);
    _ = w.RegSetKeyValueW(w.HKEY_CURRENT_USER, key, value, w.REG_SZ, wide.ptr, @intCast((wide.len + 1) * 2));
}

pub fn refreshExists(list: *List, want_dir: bool) void {
    for (list.items.items) |*e| {
        var wp = util.WidePath.init(std.heap.smp_allocator, e.path) catch {
            e.exists = false;
            continue;
        };
        defer wp.deinit(std.heap.smp_allocator);
        const a = w.GetFileAttributesW(wp.slice());
        e.exists = a != w.INVALID_FILE_ATTRIBUTES and ((a & w.FILE_ATTRIBUTE_DIRECTORY != 0) == want_dir);
    }
}

pub const DisplayParts = struct {
    name: []const u8,
    parent: []const u8,
};

/// Splits a UTF-8 path into its final segment (`name`) and its parent folder (`parent`).
pub fn splitDisplay(path: []const u8) DisplayParts {
    const s = trimSlash(path);
    if (s.len <= 3) return .{ .name = s, .parent = "" };
    const slash = std.mem.lastIndexOfAny(u8, s, &.{ '\\', '/' }) orelse return .{ .name = s, .parent = "" };
    const parent = if (slash == 2 and s[1] == ':') s[0..3] else s[0..slash];
    return .{ .name = s[slash + 1 ..], .parent = parent };
}

/// Truncates a long UTF-8 parent folder path from the middle/left while keeping drive prefix
/// and nearest subfolders (`max_chars` counts Unicode code points).
pub fn truncateParent(parent: []const u8, max_chars: usize, buf: []u8) []const u8 {
    const ellipsis = "\u{2026}";
    if (countCodepoints(parent) <= max_chars) return parent;
    if (max_chars == 0 or buf.len == 0) return "";
    if (max_chars <= 3) {
        const tail = suffixByCodepoints(parent, max_chars);
        if (tail.len > buf.len) return "";
        @memcpy(buf[0..tail.len], tail);
        return buf[0..tail.len];
    }

    const has_drive = parent.len >= 3 and parent[1] == ':' and (parent[2] == '\\' or parent[2] == '/');
    if (has_drive and max_chars >= 6) {
        // Format: "C:\…\tail"
        const avail_tail = max_chars - 4; // X:\…
        if (tailSegments(parent[3..], avail_tail)) |tail| {
            const need = 3 + ellipsis.len + tail.len;
            if (need <= buf.len) {
                buf[0] = parent[0];
                buf[1] = ':';
                buf[2] = '\\';
                @memcpy(buf[3..][0..ellipsis.len], ellipsis);
                @memcpy(buf[3 + ellipsis.len ..][0..tail.len], tail);
                return buf[0..need];
            }
        }
    }

    if (tailSegments(parent, max_chars - 1)) |tail| {
        const need = ellipsis.len + tail.len;
        if (need <= buf.len) {
            @memcpy(buf[0..ellipsis.len], ellipsis);
            @memcpy(buf[ellipsis.len..][0..tail.len], tail);
            return buf[0..need];
        }
    }

    const tail = suffixByCodepoints(parent, max_chars - 1);
    const need = ellipsis.len + tail.len;
    if (need > buf.len) return "";
    @memcpy(buf[0..ellipsis.len], ellipsis);
    @memcpy(buf[ellipsis.len..][0..tail.len], tail);
    return buf[0..need];
}

fn countCodepoints(s: []const u8) usize {
    var n: usize = 0;
    for (s) |b| if ((b & 0xC0) != 0x80) {
        n += 1;
    };
    return n;
}

fn suffixByCodepoints(s: []const u8, max_cp: usize) []const u8 {
    var i: usize = s.len;
    var count: usize = 0;
    while (i > 0) {
        i -= 1;
        if ((s[i] & 0xC0) != 0x80) {
            count += 1;
            if (count == max_cp) return s[i..];
        }
    }
    return s;
}

fn tailSegments(path: []const u8, budget: usize) ?[]const u8 {
    if (budget < 2) return null;
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        if (path[i] == '\\' or path[i] == '/') {
            const tail = path[i..];
            if (tail.len > 1 and countCodepoints(tail) <= budget) return tail;
        }
    }
    return null;
}

fn trimSlash(p: []const u8) []const u8 {
    var s = p;
    while (s.len > 3 and (s[s.len - 1] == '\\' or s[s.len - 1] == '/')) s = s[0 .. s.len - 1];
    if (s.len == 2 and s[1] == ':') return p[0..@min(p.len, 3)];
    return s;
}

fn fold(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else if (c == '/') '\\' else c;
}

fn eqlFold(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (fold(x) != fold(y)) return false;
    return true;
}

test "MRU deduplication, case insensitivity, slash trimming, and capping" {
    const gpa = std.testing.allocator;
    var list: List = .{};
    defer list.deinit(gpa);

    try std.testing.expect(list.record(gpa, "C:\\Notes\\alpha.md"));
    try std.testing.expect(list.record(gpa, "C:\\Notes\\beta.md"));
    // Recording same path in different case moves it to front without duplicating.
    try std.testing.expect(list.record(gpa, "c:/notes/ALPHA.md"));
    try std.testing.expectEqual(@as(usize, 2), list.items.items.len);
    try std.testing.expectEqualStrings("c:/notes/ALPHA.md", list.items.items[0].path);

    // Recording same front item again returns false.
    try std.testing.expect(!list.record(gpa, "c:/notes/ALPHA.md"));

    // Trailing slash normalized for folders, while drive root kept.
    try std.testing.expect(list.record(gpa, "C:\\Folder\\"));
    try std.testing.expectEqualStrings("C:\\Folder", list.items.items[0].path);
    try std.testing.expect(list.record(gpa, "C:\\"));
    try std.testing.expectEqualStrings("C:\\", list.items.items[0].path);

    // Cap at max_entries (12).
    var buf: [64]u8 = undefined;
    var i: usize = 0;
    while (i < 20) : (i += 1) {
        const s = std.fmt.bufPrint(&buf, "C:\\dir\\item{c}", .{@as(u8, @intCast('A' + i))}) catch unreachable;
        _ = list.record(gpa, s);
    }
    try std.testing.expectEqual(max_entries, list.items.items.len);
    try std.testing.expectEqualStrings("C:\\dir\\itemT", list.items.items[0].path);
}

test "MRU encode and decode round-trip with dedup and cap" {
    const gpa = std.testing.allocator;
    var src: List = .{};
    defer src.deinit(gpa);
    _ = src.record(gpa, "C:\\a\\one.md");
    _ = src.record(gpa, "C:\\b\\two.md");
    const encoded = try src.encode(gpa);
    defer gpa.free(encoded);

    var dst: List = .{};
    defer dst.deinit(gpa);
    try dst.decode(gpa, encoded);
    try std.testing.expectEqual(@as(usize, 2), dst.items.items.len);
    try std.testing.expectEqualStrings("C:\\b\\two.md", dst.items.items[0].path);
    try std.testing.expectEqualStrings("C:\\a\\one.md", dst.items.items[1].path);

    // Decode handles duplicate case variants, CRLF, and empty lines.
    try dst.decode(gpa, "C:\\x\\a.md\r\n\r\nC:\\X\\A.MD\nC:\\y\\b.md\\");
    try std.testing.expectEqual(@as(usize, 2), dst.items.items.len);
    try std.testing.expectEqualStrings("C:\\x\\a.md", dst.items.items[0].path);
    try std.testing.expectEqualStrings("C:\\y\\b.md", dst.items.items[1].path);
}

test "MRU display split and parent truncation" {
    const p1 = splitDisplay("C:\\Users\\alice\\notes\\guide.md");
    try std.testing.expectEqualStrings("guide.md", p1.name);
    try std.testing.expectEqualStrings("C:\\Users\\alice\\notes", p1.parent);

    const p2 = splitDisplay("C:\\notes\\");
    try std.testing.expectEqualStrings("notes", p2.name);
    try std.testing.expectEqualStrings("C:\\", p2.parent);

    const p3 = splitDisplay("C:\\");
    try std.testing.expectEqualStrings("C:\\", p3.name);
    try std.testing.expectEqual(@as(usize, 0), p3.parent.len);

    var buf: [96]u8 = undefined;
    const t = truncateParent("C:\\Users\\alice\\Documents\\vault\\chapter1", 24, &buf);
    try std.testing.expect(countCodepoints(t) <= 24);
    try std.testing.expectEqualStrings("C:\\\u{2026}\\vault\\chapter1", t);
}
