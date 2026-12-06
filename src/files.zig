//! The folder side of the Files tab, without UI: listing a folder (subfolders, then Markdown
//! files, in Explorer's order), and an index of every Markdown file under the opened folder
//! for wiki links, Expand all and the Ctrl+P filter (`scoreMatch`).

const std = @import("std");
const w = @import("win32.zig");
const util = @import("util.zig");
const L = w.L;

/// The extensions listed (and opened from the Files tab).
pub const listed_exts = [_][]const u8{ ".md", ".markdown", ".mdown", ".mkd", ".mkdn", ".mdwn", ".mdx" };

pub const Entry = struct {
    /// Owned UTF-8 filename by the caller's allocator.
    name: []u8,
    dir: bool,
};

const WideEntry = struct {
    name: [:0]u16,
    dir: bool,
};

/// Lists `dir` (UTF-8): subfolders first, then Markdown files, each in Explorer's order.
/// Hidden, system and dot entries are left out. The caller frees each name and the slice.
pub fn list(gpa: std.mem.Allocator, dir: []const u8) ![]Entry {
    var wp = try util.WidePath.init(gpa, dir);
    defer wp.deinit(gpa);
    const wdir = wp.slice();
    const sep: usize = if (wdir.len > 0 and wdir[wdir.len - 1] == '\\') 0 else 1;
    const pat = try gpa.allocSentinel(u16, wdir.len + sep + 1, 0);
    defer gpa.free(pat);
    @memcpy(pat[0..wdir.len], wdir);
    if (sep == 1) pat[wdir.len] = '\\';
    pat[wdir.len + sep] = '*';

    var raw: std.ArrayList(WideEntry) = .empty;
    defer {
        for (raw.items) |e| gpa.free(e.name);
        raw.deinit(gpa);
    }
    var fd: w.WIN32_FIND_DATAW = undefined;
    const h = w.FindFirstFileExW(pat, w.FindExInfoBasic, &fd, w.FindExSearchNameMatch, null, w.FIND_FIRST_EX_LARGE_FETCH);
    if (h != w.INVALID_HANDLE_VALUE) {
        defer _ = w.FindClose(h);
        while (true) {
            const name = std.mem.sliceTo(&fd.cFileName, 0);
            const skip = name.len == 0 or name[0] == '.' or fd.dwFileAttributes & (w.FILE_ATTRIBUTE_HIDDEN | w.FILE_ATTRIBUTE_SYSTEM) != 0;
            const is_dir = fd.dwFileAttributes & w.FILE_ATTRIBUTE_DIRECTORY != 0;
            if (!skip and (is_dir or hasListedExtWide(name))) {
                const copy = try gpa.dupeSentinel(u16, name, 0);
                raw.append(gpa, .{ .name = copy, .dir = is_dir }) catch |e| {
                    gpa.free(copy);
                    return e;
                };
            }
            if (w.FindNextFileW(h, &fd) == 0) break;
        }
    }
    // Sort in Explorer natural order while names are still UTF-16, then convert once to UTF-8.
    std.mem.sort(WideEntry, raw.items, {}, beforeWide);

    var out: std.ArrayList(Entry) = .empty;
    errdefer {
        for (out.items) |e| gpa.free(e.name);
        out.deinit(gpa);
    }
    try out.ensureTotalCapacity(gpa, raw.items.len);
    for (raw.items) |e| {
        const u8_name = try util.wideToUtf8Alloc(gpa, e.name);
        out.appendAssumeCapacity(.{ .name = u8_name, .dir = e.dir });
    }
    return out.toOwnedSlice(gpa);
}

pub fn freeList(gpa: std.mem.Allocator, entries: []Entry) void {
    for (entries) |e| gpa.free(e.name);
    gpa.free(entries);
}

fn beforeWide(_: void, a: WideEntry, b: WideEntry) bool {
    if (a.dir != b.dir) return a.dir;
    return w.StrCmpLogicalW(a.name.ptr, b.name.ptr) < 0;
}

/// `dir\name` into `buf` (UTF-8).
pub fn join(dir: []const u8, name: []const u8, buf: []u8) ?[]const u8 {
    const sep: usize = if (dir.len > 0 and dir[dir.len - 1] == '\\') 0 else 1;
    if (dir.len + sep + name.len > buf.len) return null;
    @memcpy(buf[0..dir.len], dir);
    if (sep == 1) buf[dir.len] = '\\';
    @memcpy(buf[dir.len + sep ..][0..name.len], name);
    return buf[0 .. dir.len + sep + name.len];
}

pub const IndexEntry = struct {
    name: []const u8,
    /// Relative to the root (UTF-8).
    rel: []const u8,
    path: []const u8,
};

/// Every Markdown file under a root (breadth first, skipping hidden and dot folders; at
/// most 20000 files and 10 levels, in case the root is something like C:\).
pub const Index = struct {
    entries: std.ArrayList(IndexEntry) = .empty,
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    root: [4096]u8 = undefined,
    root_len: usize = 0,
    /// When it was built (GetTickCount64; 0: never, or stale).
    time: u64 = 0,

    pub const max_files = 20000;
    pub const max_depth = 10;

    pub fn deinit(self: *Index) void {
        self.arena.deinit();
    }

    pub fn setRoot(self: *Index, root: []const u8) void {
        const r = trimSlash(root);
        if (r.len > self.root.len) return;
        @memcpy(self.root[0..r.len], r);
        self.root_len = r.len;
        self.invalidate();
    }

    pub fn rootPath(self: *const Index) []const u8 {
        return self.root[0..self.root_len];
    }

    /// Something under the root changed: build again on next use.
    pub fn invalidate(self: *Index) void {
        self.time = 0;
    }

    /// Builds it if it was never built (or was invalidated), or if `max_age_ms` passed.
    pub fn ensure(self: *Index, max_age_ms: ?u64) void {
        if (self.root_len == 0) return;
        const now = w.GetTickCount64();
        if (self.time == 0 or (max_age_ms != null and now -% self.time > max_age_ms.?)) self.build(now);
    }

    /// Path of the Markdown file called `name` (e.g. "Note.md") somewhere under the root.
    /// Builds the index on first use, and again when a lookup misses and it is more than a
    /// few seconds old.
    pub fn findByName(self: *Index, name: []const u8) ?[]const u8 {
        if (self.root_len == 0) return null;
        self.ensure(null);
        if (self.lookup(name)) |p| return p;
        if (w.GetTickCount64() -% self.time > 5000) {
            self.build(w.GetTickCount64());
            return self.lookup(name);
        }
        return null;
    }

    fn lookup(self: *const Index, name: []const u8) ?[]const u8 {
        for (self.entries.items) |e| if (eqlFold(e.name, name)) return e.path;
        return null;
    }

    fn build(self: *Index, now: u64) void {
        self.time = now;
        self.entries = .empty;
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();
        const root = self.rootPath();
        const root_prefix_len = if (root.len > 0 and root[root.len - 1] == '\\') root.len else root.len + 1;

        var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer scratch.deinit();
        const sa = scratch.allocator();

        // Keep BFS traversal in UTF-16 inside `scratch` for FindFirstFileExW; emit UTF-8 into `self.arena`.
        const wroot = std.unicode.wtf8ToWtf16LeAlloc(sa, root) catch return;
        var queue: std.ArrayList(struct { path: []const u16, u8_path: []const u8, depth: u8 }) = .empty;
        queue.append(sa, .{ .path = wroot, .u8_path = a.dupe(u8, root) catch return, .depth = 0 }) catch return;
        var qi: usize = 0;
        var count: usize = 0;
        while (qi < queue.items.len and count < max_files) : (qi += 1) {
            const item = queue.items[qi];
            const dir = item.path;
            const u8_dir = item.u8_path;
            const sep: usize = if (dir.len > 0 and dir[dir.len - 1] == '\\') 0 else 1;
            const pat = sa.alloc(u16, dir.len + sep + 2) catch return;
            @memcpy(pat[0..dir.len], dir);
            if (sep == 1) pat[dir.len] = '\\';
            pat[dir.len + sep] = '*';
            pat[dir.len + sep + 1] = 0;
            var fd: w.WIN32_FIND_DATAW = undefined;
            const h = w.FindFirstFileExW(pat[0 .. pat.len - 1 :0], w.FindExInfoBasic, &fd, w.FindExSearchNameMatch, null, w.FIND_FIRST_EX_LARGE_FETCH);
            if (h == w.INVALID_HANDLE_VALUE) continue;
            defer _ = w.FindClose(h);
            while (true) {
                const name = std.mem.sliceTo(&fd.cFileName, 0);
                const skip = name.len == 0 or name[0] == '.' or fd.dwFileAttributes & (w.FILE_ATTRIBUTE_HIDDEN | w.FILE_ATTRIBUTE_SYSTEM) != 0;
                if (!skip) {
                    const is_dir = fd.dwFileAttributes & w.FILE_ATTRIBUTE_DIRECTORY != 0;
                    if (is_dir or hasListedExtWide(name)) {
                        const u8_name = util.wideToUtf8Alloc(sa, name) catch return;
                        const u8_sep: usize = if (u8_dir.len > 0 and u8_dir[u8_dir.len - 1] == '\\') 0 else 1;
                        const u8_full = a.alloc(u8, u8_dir.len + u8_sep + u8_name.len) catch return;
                        @memcpy(u8_full[0..u8_dir.len], u8_dir);
                        if (u8_sep == 1) u8_full[u8_dir.len] = '\\';
                        @memcpy(u8_full[u8_dir.len + u8_sep ..], u8_name);
                        if (is_dir) {
                            if (item.depth < max_depth) {
                                const wfull = sa.alloc(u16, dir.len + sep + name.len) catch return;
                                @memcpy(wfull[0..dir.len], dir);
                                if (sep == 1) wfull[dir.len] = '\\';
                                @memcpy(wfull[dir.len + sep ..], name);
                                queue.append(sa, .{ .path = wfull, .u8_path = u8_full, .depth = item.depth + 1 }) catch {};
                            }
                        } else {
                            const rel = if (root_prefix_len <= u8_full.len) u8_full[root_prefix_len..] else u8_full[u8_dir.len + u8_sep ..];
                            self.entries.append(a, .{ .name = u8_full[u8_dir.len + u8_sep ..], .rel = rel, .path = u8_full }) catch {};
                            count += 1;
                        }
                    }
                }
                if (w.FindNextFileW(h, &fd) == 0) break;
            }
        }
    }
};

/// Extracts the relative subfolder part from `rel` (e.g. `"guides\\intro.md"` -> `"guides"`).
pub fn subfolderOfRel(rel: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfAny(u8, rel, &.{ '\\', '/' }) orelse return "";
    return rel[0..slash];
}

/// Scores a query against `(name, rel)` using case-insensitive whitespace-tokenized
/// exact/prefix/word-boundary/substring/subsequence matching. Returns null if no match.
pub fn scoreMatch(name: []const u8, rel: []const u8, query: []const u8) ?i32 {
    const trimmed = std.mem.trim(u8, query, " \t\r\n");
    if (trimmed.len == 0) return null;

    var total: i32 = 0;
    var ntokens: usize = 0;
    var it = std.mem.tokenizeAny(u8, trimmed, " \t");
    while (it.next()) |tok| {
        const sc = scoreToken(name, rel, tok) orelse return null;
        total += sc;
        ntokens += 1;
        if (ntokens >= 16) break;
    }
    if (ntokens == 0) return null;

    var depth: i32 = 0;
    for (rel) |c| {
        if (c == '\\' or c == '/') depth += 1;
    }
    return total - depth * 6 - @as(i32, @intCast(@min(rel.len, 160) / 4));
}

fn scoreToken(name: []const u8, rel: []const u8, tok: []const u8) ?i32 {
    if (tok.len == 0) return 0;

    // 1. Exact filename or filename stem match
    if (eqlFold(name, tok)) return 1200;
    if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| {
        if (dot > 0 and eqlFold(name[0..dot], tok)) return 1050;
    }

    // 2. Filename prefix
    if (startsWithFold(name, tok)) {
        return 850 - @as(i32, @intCast(@min(name.len, 100)));
    }

    // 3. Filename substring (prefer word boundary)
    if (indexOfFold(name, tok)) |idx| {
        const bonus: i32 = if (isWordBoundary(name, idx)) 150 else 0;
        return 550 + bonus - @as(i32, @intCast(@min(idx * 2, 100))) - @as(i32, @intCast(@min(name.len, 80)));
    }

    // 4. Relative path substring (prefer segment start)
    if (indexOfFold(rel, tok)) |idx| {
        const seg_bonus: i32 = if (idx == 0 or rel[idx - 1] == '\\' or rel[idx - 1] == '/') 100 else 0;
        return 350 + seg_bonus - @as(i32, @intCast(@min(idx, 100)));
    }

    // 5. Ordered subsequence on filename
    if (subseqScore(name, tok)) |bonus| {
        return 180 + bonus;
    }

    // 6. Ordered subsequence on relative path
    if (subseqScore(rel, tok)) |bonus| {
        return 60 + bonus;
    }

    return null;
}

fn startsWithFold(hay: []const u8, needle: []const u8) bool {
    if (needle.len > hay.len) return false;
    return eqlFold(hay[0..needle.len], needle);
}

fn indexOfFold(hay: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or needle.len > hay.len) return null;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (eqlFold(hay[i..][0..needle.len], needle)) return i;
    }
    return null;
}

fn isWordBoundary(s: []const u8, idx: usize) bool {
    if (idx == 0) return true;
    const prev = s[idx - 1];
    const cur = s[idx];
    if (prev == '-' or prev == '_' or prev == ' ' or prev == '.' or prev == '\\' or prev == '/') return true;
    return (prev >= 'a' and prev <= 'z') and (cur >= 'A' and cur <= 'Z');
}

fn subseqScore(hay: []const u8, needle: []const u8) ?i32 {
    if (needle.len > hay.len) return null;
    var hi: usize = 0;
    var last_hit: ?usize = null;
    var bonus: i32 = 0;
    for (needle) |nc| {
        const fc = fold(nc);
        var found: ?usize = null;
        while (hi < hay.len) : (hi += 1) {
            if (fold(hay[hi]) == fc) {
                found = hi;
                hi += 1;
                break;
            }
        }
        const pos = found orelse return null;
        if (isWordBoundary(hay, pos)) bonus += 16;
        if (last_hit) |lh| {
            if (pos == lh + 1) bonus += 24 else bonus -= @as(i32, @intCast(@min(pos - lh, 20)));
        } else if (pos == 0) {
            bonus += 16;
        }
        last_hit = pos;
    }
    return bonus;
}

pub fn hasListedExt(name: []const u8) bool {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
    const ext = name[dot..];
    inline for (listed_exts) |e| if (eqlFold(ext, e)) return true;
    return false;
}

/// Fast extension filter for raw Win32 `WIN32_FIND_DATAW.cFileName` before UTF-8 conversion.
pub fn hasListedExtWide(name: []const u16) bool {
    const dot = std.mem.lastIndexOfScalar(u16, name, '.') orelse return false;
    const ext = name[dot..];
    inline for (listed_exts) |e| if (eqlFoldWide(ext, L(e))) return true;
    return false;
}

fn eqlFoldWide(a: []const u16, b: []const u16) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        const lx = if (x >= 'A' and x <= 'Z') x + 32 else x;
        const ly = if (y >= 'A' and y <= 'Z') y + 32 else y;
        if (lx != ly) return false;
    }
    return true;
}

/// Case-insensitive comparison (ASCII letters; enough for paths and extensions here).
pub fn eqlFold(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (fold(x) != fold(y)) return false;
    return true;
}

fn fold(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else if (c == '/') '\\' else c;
}

/// Is `path` the folder `root` or inside it?
pub fn isUnder(path: []const u8, root: []const u8) bool {
    const r = trimSlash(root);
    if (path.len < r.len or !eqlFold(path[0..r.len], r)) return false;
    return path.len == r.len or path[r.len] == '\\' or (r.len > 0 and r[r.len - 1] == '\\');
}

/// A folder path without its trailing backslash, except for a drive root ("C:\").
pub fn trimSlash(p: []const u8) []const u8 {
    var s = p;
    while (s.len > 3 and (s[s.len - 1] == '\\' or s[s.len - 1] == '/')) s = s[0 .. s.len - 1];
    if (s.len == 2 and s[1] == ':') return p[0..@min(p.len, 3)]; // "C:" -> "C:\" when available
    return s;
}

pub fn parentOf(p: []const u8) ?[]const u8 {
    const s = trimSlash(p);
    if (s.len <= 3) return null; // a drive root has no parent
    const slash = std.mem.lastIndexOfScalar(u8, s, '\\') orelse return null;
    return if (slash == 2 and s[1] == ':') s[0..3] else s[0..slash];
}

pub fn lastSegment(p: []const u8) []const u8 {
    const s = trimSlash(p);
    if (s.len <= 3) return s; // "C:\"
    const slash = std.mem.lastIndexOfScalar(u8, s, '\\') orelse return s;
    return s[slash + 1 ..];
}

test "paths" {
    try std.testing.expect(isUnder("C:\\notes\\a", "C:\\Notes"));
    try std.testing.expect(isUnder("C:\\notes", "C:\\notes\\"));
    try std.testing.expect(!isUnder("C:\\notes2", "C:\\notes"));
    try std.testing.expect(isUnder("C:\\x", "C:\\"));
    try std.testing.expectEqualStrings("C:\\a", parentOf("C:\\a\\b\\").?);
    try std.testing.expectEqualStrings("C:\\", parentOf("C:\\a").?);
    try std.testing.expect(parentOf("C:\\") == null);
    try std.testing.expectEqualStrings("b", lastSegment("C:\\a\\b\\"));
    try std.testing.expect(hasListedExt("Note.MD"));
    try std.testing.expect(!hasListedExt("notes.txt"));
}

test "filter matching, ranking, tokens, and subfolder hint" {
    try std.testing.expectEqual(@as(usize, 0), subfolderOfRel("README.md").len);
    try std.testing.expectEqualStrings("guides\\deep", subfolderOfRel("guides\\deep\\intro.md"));

    try std.testing.expect(scoreMatch("README.md", "README.md", "   ") == null);

    // Exact stem beats prefix beats boundary substring beats path substring beats subsequence
    const s_exact = scoreMatch("math.md", "math.md", "math").?;
    const s_prefix = scoreMatch("mathematics.md", "mathematics.md", "math").?;
    const s_sub = scoreMatch("notes-math.md", "notes-math.md", "math").?;
    const s_path = scoreMatch("intro.md", "math\\intro.md", "math").?;
    const s_seq = scoreMatch("matrix_theory.md", "matrix_theory.md", "math").?;
    try std.testing.expect(s_exact > s_prefix);
    try std.testing.expect(s_prefix > s_sub);
    try std.testing.expect(s_sub > s_path);
    try std.testing.expect(s_path > s_seq);

    // Multi-token and forward-slash matching against relative path
    try std.testing.expect(scoreMatch("intro.md", "guides\\intro.md", "gui int") != null);
    try std.testing.expect(scoreMatch("intro.md", "guides\\intro.md", "guides/intro") != null);
    try std.testing.expect(scoreMatch("intro.md", "guides\\intro.md", "guides missing") == null);
}
