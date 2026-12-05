//! The folder side of the Files tab, without UI: listing a folder (subfolders, then Markdown
//! files, in Explorer's order), and an index of every Markdown file under the opened folder
//! for wiki links, Expand all and the Ctrl+P filter (`scoreMatch`). Ported from mdview.

const std = @import("std");
const w = @import("win32.zig");
const L = w.L;

/// The extensions listed (and opened from the Files tab).
pub const listed_exts = [_][]const u8{ ".md", ".markdown", ".mdown", ".mkd", ".mkdn", ".mdwn", ".mdx" };

pub const Entry = struct {
    /// Owned by the caller's allocator.
    name: [:0]u16,
    dir: bool,
};

/// Lists `dir`: subfolders first, then Markdown files, each in Explorer's order. Hidden,
/// system and dot entries are left out. The caller frees each name and the slice.
pub fn list(gpa: std.mem.Allocator, dir: []const u16) ![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    errdefer {
        for (out.items) |e| gpa.free(e.name);
        out.deinit(gpa);
    }
    var pat: [w.MAX_PATH_W]u16 = undefined;
    const sep: usize = if (dir.len > 0 and dir[dir.len - 1] == '\\') 0 else 1;
    if (dir.len + 3 > pat.len) return out.toOwnedSlice(gpa);
    @memcpy(pat[0..dir.len], dir);
    if (sep == 1) pat[dir.len] = '\\';
    pat[dir.len + sep] = '*';
    pat[dir.len + sep + 1] = 0;
    var fd: w.WIN32_FIND_DATAW = undefined;
    const h = w.FindFirstFileExW(pat[0 .. dir.len + sep + 1 :0], w.FindExInfoBasic, &fd, w.FindExSearchNameMatch, null, w.FIND_FIRST_EX_LARGE_FETCH);
    if (h != w.INVALID_HANDLE_VALUE) {
        defer _ = w.FindClose(h);
        while (true) {
            const name = std.mem.sliceTo(&fd.cFileName, 0);
            const skip = name.len == 0 or name[0] == '.' or fd.dwFileAttributes & (w.FILE_ATTRIBUTE_HIDDEN | w.FILE_ATTRIBUTE_SYSTEM) != 0;
            const is_dir = fd.dwFileAttributes & w.FILE_ATTRIBUTE_DIRECTORY != 0;
            if (!skip and (is_dir or hasListedExt(name))) {
                const copy = try gpa.dupeSentinel(u16, name, 0);
                out.append(gpa, .{ .name = copy, .dir = is_dir }) catch |e| {
                    gpa.free(copy);
                    return e;
                };
            }
            if (w.FindNextFileW(h, &fd) == 0) break;
        }
    }
    std.mem.sort(Entry, out.items, {}, before);
    return out.toOwnedSlice(gpa);
}

pub fn freeList(gpa: std.mem.Allocator, entries: []Entry) void {
    for (entries) |e| gpa.free(e.name);
    gpa.free(entries);
}

fn before(_: void, a: Entry, b: Entry) bool {
    if (a.dir != b.dir) return a.dir;
    return w.StrCmpLogicalW(a.name.ptr, b.name.ptr) < 0;
}

/// `dir\name` into `buf`.
pub fn join(dir: []const u16, name: []const u16, buf: *[w.MAX_PATH_W]u16) ?[:0]const u16 {
    const sep: usize = if (dir.len > 0 and dir[dir.len - 1] == '\\') 0 else 1;
    if (dir.len + sep + name.len + 1 > buf.len) return null;
    @memcpy(buf[0..dir.len], dir);
    if (sep == 1) buf[dir.len] = '\\';
    @memcpy(buf[dir.len + sep ..][0..name.len], name);
    buf[dir.len + sep + name.len] = 0;
    return buf[0 .. dir.len + sep + name.len :0];
}

pub const IndexEntry = struct {
    name: []const u16,
    /// Relative to the root.
    rel: []const u16,
    path: [:0]const u16,
};

/// Every Markdown file under a root (breadth first, skipping hidden and dot folders; at
/// most 20000 files and 10 levels, in case the root is something like C:\).
pub const Index = struct {
    entries: std.ArrayList(IndexEntry) = .empty,
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    root: [w.MAX_PATH_W]u16 = undefined,
    root_len: usize = 0,
    /// When it was built (GetTickCount64; 0: never, or stale).
    time: u64 = 0,

    pub const max_files = 20000;
    pub const max_depth = 10;

    pub fn deinit(self: *Index) void {
        self.arena.deinit();
    }

    pub fn setRoot(self: *Index, root: []const u16) void {
        const r = trimSlash(root);
        if (r.len >= self.root.len) return;
        @memcpy(self.root[0..r.len], r);
        self.root_len = r.len;
        self.invalidate();
    }

    pub fn rootPath(self: *const Index) []const u16 {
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
    pub fn findByName(self: *Index, name: []const u16) ?[:0]const u16 {
        if (self.root_len == 0) return null;
        self.ensure(null);
        if (self.lookup(name)) |p| return p;
        if (w.GetTickCount64() -% self.time > 5000) {
            self.build(w.GetTickCount64());
            return self.lookup(name);
        }
        return null;
    }

    fn lookup(self: *const Index, name: []const u16) ?[:0]const u16 {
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

        var queue: std.ArrayList(struct { path: []const u16, depth: u8 }) = .empty;
        queue.append(a, .{ .path = a.dupe(u16, root) catch return, .depth = 0 }) catch return;
        var qi: usize = 0;
        var files: usize = 0;
        while (qi < queue.items.len and files < max_files) : (qi += 1) {
            const item = queue.items[qi];
            const dir = item.path;
            const sep: usize = if (dir.len > 0 and dir[dir.len - 1] == '\\') 0 else 1;
            const pat = a.alloc(u16, dir.len + sep + 2) catch return;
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
                    if (is_dir or hasListedExt(name)) {
                        const full = a.allocSentinel(u16, dir.len + sep + name.len, 0) catch return;
                        @memcpy(full[0..dir.len], dir);
                        if (sep == 1) full[dir.len] = '\\';
                        @memcpy(full[dir.len + sep ..], name);
                        if (is_dir) {
                            if (item.depth < max_depth) queue.append(a, .{ .path = full, .depth = item.depth + 1 }) catch {};
                        } else {
                            const rel = if (root_prefix_len <= full.len) full[root_prefix_len..] else full[dir.len + sep ..];
                            self.entries.append(a, .{ .name = full[dir.len + sep ..], .rel = rel, .path = full }) catch {};
                            files += 1;
                        }
                    }
                }
                if (w.FindNextFileW(h, &fd) == 0) break;
            }
        }
    }
};


/// Extracts the relative subfolder part from `rel` (e.g. `"guides\\intro.md"` -> `"guides"`).
pub fn subfolderOfRel(rel: []const u16) []const u16 {
    const slash = std.mem.lastIndexOfAny(u16, rel, &.{ '\\', '/' }) orelse return &.{};
    return rel[0..slash];
}

/// Scores a query against `(name, rel)` using case-insensitive whitespace-tokenized
/// exact/prefix/word-boundary/substring/subsequence matching. Returns null if no match.
pub fn scoreMatch(name: []const u16, rel: []const u16, query: []const u16) ?i32 {
    const trimmed = std.mem.trim(u16, query, &.{ ' ', '\t', '\r', '\n' });
    if (trimmed.len == 0) return null;

    var total: i32 = 0;
    var ntokens: usize = 0;
    var it = std.mem.tokenizeAny(u16, trimmed, &.{ ' ', '\t' });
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

fn scoreToken(name: []const u16, rel: []const u16, tok: []const u16) ?i32 {
    if (tok.len == 0) return 0;

    // 1. Exact filename or filename stem match
    if (eqlFold(name, tok)) return 1200;
    if (std.mem.lastIndexOfScalar(u16, name, '.')) |dot| {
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

fn startsWithFold(hay: []const u16, needle: []const u16) bool {
    if (needle.len > hay.len) return false;
    return eqlFold(hay[0..needle.len], needle);
}

fn indexOfFold(hay: []const u16, needle: []const u16) ?usize {
    if (needle.len == 0 or needle.len > hay.len) return null;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (eqlFold(hay[i..][0..needle.len], needle)) return i;
    }
    return null;
}

fn isWordBoundary(s: []const u16, idx: usize) bool {
    if (idx == 0) return true;
    const prev = s[idx - 1];
    const cur = s[idx];
    if (prev == '-' or prev == '_' or prev == ' ' or prev == '.' or prev == '\\' or prev == '/') return true;
    return (prev >= 'a' and prev <= 'z') and (cur >= 'A' and cur <= 'Z');
}

fn subseqScore(hay: []const u16, needle: []const u16) ?i32 {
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

pub fn hasListedExt(name: []const u16) bool {
    const dot = std.mem.lastIndexOfScalar(u16, name, '.') orelse return false;
    const ext = name[dot..];
    inline for (listed_exts) |e| if (eqlFold(ext, L(e))) return true;
    return false;
}

/// Case-insensitive comparison (ASCII letters; enough for paths and extensions here).
pub fn eqlFold(a: []const u16, b: []const u16) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (fold(x) != fold(y)) return false;
    return true;
}

fn fold(c: u16) u16 {
    return if (c >= 'A' and c <= 'Z') c + 32 else if (c == '/') '\\' else c;
}

/// Is `path` the folder `root` or inside it?
pub fn isUnder(path: []const u16, root: []const u16) bool {
    const r = trimSlash(root);
    if (path.len < r.len or !eqlFold(path[0..r.len], r)) return false;
    return path.len == r.len or path[r.len] == '\\' or (r.len > 0 and r[r.len - 1] == '\\');
}

/// A folder path without its trailing backslash, except for a drive root ("C:\").
pub fn trimSlash(p: []const u16) []const u16 {
    var s = p;
    while (s.len > 3 and (s[s.len - 1] == '\\' or s[s.len - 1] == '/')) s = s[0 .. s.len - 1];
    if (s.len == 2 and s[1] == ':') return p[0..@min(p.len, 3)]; // "C:" -> "C:\" when available
    return s;
}

pub fn parentOf(p: []const u16) ?[]const u16 {
    const s = trimSlash(p);
    if (s.len <= 3) return null; // a drive root has no parent
    const slash = std.mem.lastIndexOfScalar(u16, s, '\\') orelse return null;
    return if (slash == 2 and s[1] == ':') s[0..3] else s[0..slash];
}

pub fn lastSegment(p: []const u16) []const u16 {
    const s = trimSlash(p);
    if (s.len <= 3) return s; // "C:\"
    const slash = std.mem.lastIndexOfScalar(u16, s, '\\') orelse return s;
    return s[slash + 1 ..];
}

test "paths" {
    try std.testing.expect(isUnder(L("C:\\notes\\a"), L("C:\\Notes")));
    try std.testing.expect(isUnder(L("C:\\notes"), L("C:\\notes\\")));
    try std.testing.expect(!isUnder(L("C:\\notes2"), L("C:\\notes")));
    try std.testing.expect(isUnder(L("C:\\x"), L("C:\\")));
    try std.testing.expectEqualSlices(u16, L("C:\\a"), parentOf(L("C:\\a\\b\\")).?);
    try std.testing.expectEqualSlices(u16, L("C:\\"), parentOf(L("C:\\a")).?);
    try std.testing.expect(parentOf(L("C:\\")) == null);
    try std.testing.expectEqualSlices(u16, L("b"), lastSegment(L("C:\\a\\b\\")));
    try std.testing.expect(hasListedExt(L("Note.MD")));
    try std.testing.expect(!hasListedExt(L("notes.txt")));
}

test "filter matching, ranking, tokens, and subfolder hint" {
    try std.testing.expectEqual(@as(usize, 0), subfolderOfRel(L("README.md")).len);
    try std.testing.expectEqualSlices(u16, L("guides\\deep"), subfolderOfRel(L("guides\\deep\\intro.md")));

    try std.testing.expect(scoreMatch(L("README.md"), L("README.md"), L("   ")) == null);

    // Exact stem beats prefix beats boundary substring beats path substring beats subsequence
    const s_exact = scoreMatch(L("math.md"), L("math.md"), L("math")).?;
    const s_prefix = scoreMatch(L("mathematics.md"), L("mathematics.md"), L("math")).?;
    const s_sub = scoreMatch(L("notes-math.md"), L("notes-math.md"), L("math")).?;
    const s_path = scoreMatch(L("intro.md"), L("math\\intro.md"), L("math")).?;
    const s_seq = scoreMatch(L("matrix_theory.md"), L("matrix_theory.md"), L("math")).?;
    try std.testing.expect(s_exact > s_prefix);
    try std.testing.expect(s_prefix > s_sub);
    try std.testing.expect(s_sub > s_path);
    try std.testing.expect(s_path > s_seq);

    // Multi-token and forward-slash matching against relative path
    try std.testing.expect(scoreMatch(L("intro.md"), L("guides\\intro.md"), L("gui int")) != null);
    try std.testing.expect(scoreMatch(L("intro.md"), L("guides\\intro.md"), L("guides/intro")) != null);
    try std.testing.expect(scoreMatch(L("intro.md"), L("guides\\intro.md"), L("guides missing")) == null);
}
