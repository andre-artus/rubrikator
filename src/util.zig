//! Small helpers shared by the document control and the app: reading files (UTF-8, or
//! UTF-16 with a BOM), file times, UTF-8/UTF-16 conversion of paths, and timing. Paths are
//! UTF-16 inside the Win32-backed renderer and UTF-8 in lattice; these convert between.

const std = @import("std");
const w = @import("win32.zig");

pub const max_path = w.MAX_PATH_W;

/// Stack-first NUL-terminated UTF-16/WTF-16 path for Win32 W APIs (unifies app paths on UTF-8
/// without 64 KB stack frames or silent truncation on long paths).
pub const WidePath = struct {
    stack: [512]u16 = undefined,
    len: usize = 0,
    heap: ?[:0]u16 = null,

    pub fn init(gpa: std.mem.Allocator, utf8: []const u8) !WidePath {
        var self: WidePath = .{};
        // Every valid UTF-8/WTF-8 byte sequence expands to at most `utf8.len` UTF-16 code units.
        if (utf8.len < self.stack.len) {
            const n = try std.unicode.wtf8ToWtf16Le(&self.stack, utf8);
            self.stack[n] = 0;
            self.len = n;
        } else {
            const z = try std.unicode.wtf8ToWtf16LeAllocZ(gpa, utf8);
            self.heap = z;
            self.len = z.len;
        }
        return self;
    }

    pub fn deinit(self: *WidePath, gpa: std.mem.Allocator) void {
        if (self.heap) |h| gpa.free(h);
        self.heap = null;
        self.len = 0;
    }

    pub fn slice(self: *const WidePath) [:0]const u16 {
        if (self.heap) |h| return h;
        return self.stack[0..self.len :0];
    }
};

/// Lossless WTF-16LE to UTF-8/WTF-8 allocation (preserves Windows filenames cleanly).
pub fn wideToUtf8Alloc(gpa: std.mem.Allocator, wide: []const u16) ![]u8 {
    return std.unicode.wtf16LeToWtf8Alloc(gpa, wide);
}

/// UTF-8 path helpers backed by WidePath at the Win32 edge.
pub fn existsUtf8(path: []const u8) bool {
    var wp = WidePath.init(std.heap.smp_allocator, path) catch return false;
    defer wp.deinit(std.heap.smp_allocator);
    return w.GetFileAttributesW(wp.slice()) != w.INVALID_FILE_ATTRIBUTES;
}

pub fn isFolderUtf8(path: []const u8) bool {
    var wp = WidePath.init(std.heap.smp_allocator, path) catch return false;
    defer wp.deinit(std.heap.smp_allocator);
    const a = w.GetFileAttributesW(wp.slice());
    return a != w.INVALID_FILE_ATTRIBUTES and a & w.FILE_ATTRIBUTE_DIRECTORY != 0;
}

pub fn lastWriteTimeUtf8(path: []const u8) u64 {
    var wp = WidePath.init(std.heap.smp_allocator, path) catch return 0;
    defer wp.deinit(std.heap.smp_allocator);
    return lastWriteTime(wp.slice());
}

pub fn readFileUtf8Path(gpa: std.mem.Allocator, path: []const u8, is_utf16_out: ?*bool) ?[]u8 {
    var wp = WidePath.init(gpa, path) catch return null;
    defer wp.deinit(gpa);
    return readFileUtf8(gpa, wp.slice(), is_utf16_out);
}

/// Resolves `path` to an absolute Windows path in UTF-8 (no trailing backslash except drive root).
pub fn fullPathUtf8Alloc(gpa: std.mem.Allocator, path: []const u8) ?[]u8 {
    var wp = WidePath.init(gpa, path) catch return null;
    defer wp.deinit(gpa);
    var stack: [512]u16 = undefined;
    const n = w.GetFullPathNameW(wp.slice(), stack.len, &stack, null);
    if (n == 0) return null;
    if (n < stack.len) {
        var len: usize = n;
        while (len > 3 and stack[len - 1] == '\\') len -= 1;
        return wideToUtf8Alloc(gpa, stack[0..len]) catch null;
    }
    const heap = gpa.alloc(u16, n) catch return null;
    defer gpa.free(heap);
    const n2 = w.GetFullPathNameW(wp.slice(), @intCast(heap.len), heap.ptr, null);
    if (n2 == 0 or n2 >= heap.len) return null;
    var len: usize = n2;
    while (len > 3 and heap[len - 1] == '\\') len -= 1;
    return wideToUtf8Alloc(gpa, heap[0..len]) catch null;
}

/// ASCII case-insensitive comparison of UTF-8 paths.
pub fn eqlPathUtf8(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (lowerAscii(x) != lowerAscii(y)) return false;
    return true;
}

/// `path` is `dir` or inside it (UTF-8).
pub fn isUnderUtf8(path: []const u8, dir: []const u8) bool {
    if (path.len < dir.len or !eqlPathUtf8(path[0..dir.len], dir)) return false;
    return path.len == dir.len or path[dir.len] == '\\' or (dir.len > 0 and dir[dir.len - 1] == '\\');
}

fn lowerAscii(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

/// Reads a file and returns UTF-8 (UTF-16 files with a BOM are converted). `is_utf16_out`
/// says which it was (task checkboxes write back in the file's own encoding).
pub fn readFileUtf8(gpa: std.mem.Allocator, path: [:0]const u16, is_utf16_out: ?*bool) ?[]u8 {
    const h = w.CreateFileW(path, w.GENERIC_READ, w.FILE_SHARE_READ | w.FILE_SHARE_WRITE | w.FILE_SHARE_DELETE, null, w.OPEN_EXISTING, w.FILE_FLAG_SEQUENTIAL_SCAN, null);
    if (h == w.INVALID_HANDLE_VALUE) return null;
    defer _ = w.CloseHandle(h);
    var size: i64 = 0;
    if (w.GetFileSizeEx(h, &size) == 0 or size > 512 * 1024 * 1024) return null;
    const buf = gpa.alloc(u8, @intCast(size)) catch return null;
    var got: u32 = 0;
    if (w.ReadFile(h, buf.ptr, @intCast(buf.len), &got, null) == 0) {
        gpa.free(buf);
        return null;
    }
    const bytes = buf[0..got];
    const le = bytes.len >= 2 and bytes[0] == 0xFF and bytes[1] == 0xFE;
    const be = bytes.len >= 2 and bytes[0] == 0xFE and bytes[1] == 0xFF;
    if (!le and !be) {
        if (is_utf16_out) |out_flag| out_flag.* = false;
        if (got < buf.len) {
            // The file shrank between the size query and the read.
            const exact = gpa.dupe(u8, bytes) catch {
                gpa.free(buf);
                return null;
            };
            gpa.free(buf);
            return exact;
        }
        return bytes;
    }
    if (is_utf16_out) |out_flag| out_flag.* = true;

    defer gpa.free(buf);
    const units: []u16 = @alignCast(std.mem.bytesAsSlice(u16, bytes[2 .. 2 + (bytes.len - 2) / 2 * 2]));
    if (be) for (units) |*u| {
        u.* = @byteSwap(u.*);
    };
    if (units.len == 0) return gpa.alloc(u8, 0) catch null;
    const n = w.WideCharToMultiByte(w.CP_UTF8, 0, units.ptr, @intCast(units.len), null, 0, null, null);
    const out = gpa.alloc(u8, @intCast(n)) catch return null;
    _ = w.WideCharToMultiByte(w.CP_UTF8, 0, units.ptr, @intCast(units.len), out.ptr, n, null, null);
    return out;
}

/// The file's last write time (FILETIME ticks), or 0 if it can't be read.
pub fn lastWriteTime(path: [:0]const u16) u64 {
    var data: w.WIN32_FILE_ATTRIBUTE_DATA = undefined;
    if (w.GetFileAttributesExW(path, 0, &data) == 0) return 0;
    return w.filetimeTicks(data.ftLastWriteTime);
}

pub fn exists(path: [:0]const u16) bool {
    return w.GetFileAttributesW(path) != w.INVALID_FILE_ATTRIBUTES;
}

pub fn isFolder(path: [:0]const u16) bool {
    const a = w.GetFileAttributesW(path);
    return a != w.INVALID_FILE_ATTRIBUTES and a & w.FILE_ATTRIBUTE_DIRECTORY != 0;
}

/// UTF-8 to NUL-terminated UTF-16 in `buf` (null if it doesn't fit or isn't valid).
pub fn utf8ToUtf16z(s: []const u8, buf: []u16) ?[:0]const u16 {
    if (s.len == 0) {
        buf[0] = 0;
        return buf[0..0 :0];
    }
    const n = w.MultiByteToWideChar(w.CP_UTF8, 0, s.ptr, @intCast(s.len), buf.ptr, @intCast(buf.len - 1));
    if (n <= 0) return null;
    buf[@intCast(n)] = 0;
    return buf[0..@intCast(n) :0];
}

/// UTF-16 to UTF-8 in `buf`, truncated to what fits (at a character boundary).
pub fn utf16ToUtf8Buf(src: []const u16, buf: []u8) []const u8 {
    var n: usize = 0;
    var it = std.unicode.Utf16LeIterator.init(src);
    while (it.nextCodepoint() catch null) |cp| {
        var tmp: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &tmp) catch continue;
        if (n + len > buf.len) break;
        @memcpy(buf[n..][0..len], tmp[0..len]);
        n += len;
    }
    return buf[0..n];
}

/// A full path in Windows form for `path` (relative to the current folder), NUL-terminated
/// in `buf`.
pub fn fullPath(path: []const u8, buf: *[max_path]u16) ?[:0]const u16 {
    var tmp: [max_path]u16 = undefined;
    const rel = utf8ToUtf16z(path, &tmp) orelse return null;
    const n = w.GetFullPathNameW(rel, buf.len, buf, null);
    if (n == 0 or n >= buf.len) return null;
    // No trailing backslash (except on a drive root, "C:\").
    var len: usize = n;
    while (len > 3 and buf[len - 1] == '\\') len -= 1;
    buf[len] = 0;
    return buf[0..len :0];
}

pub fn percentDecode(s: []const u8, buf: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len and n < buf.len) : (n += 1) {
        if (s[i] == '%' and i + 2 < s.len) {
            if (std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16)) |v| {
                buf[n] = v;
                i += 3;
                continue;
            } else |_| {}
        }
        buf[n] = s[i];
        i += 1;
    }
    return buf[0..n];
}

/// ASCII case-insensitive comparison of UTF-16 paths.
pub fn eqlPath(a: []const u16, b: []const u16) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (lower(x) != lower(y)) return false;
    return true;
}

/// `path` is `dir` or inside it.
pub fn isUnder(path: []const u16, dir: []const u16) bool {
    if (path.len < dir.len or !eqlPath(path[0..dir.len], dir)) return false;
    return path.len == dir.len or path[dir.len] == '\\' or (dir.len > 0 and dir[dir.len - 1] == '\\');
}

fn lower(c: u16) u16 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

pub fn qpc() i64 {
    var v: i64 = 0;
    _ = w.QueryPerformanceCounter(&v);
    return v;
}

pub fn msSince(t0: i64) f64 {
    var f: i64 = 1;
    _ = w.QueryPerformanceFrequency(&f);
    return @as(f64, @floatFromInt(qpc() - t0)) * 1000.0 / @as(f64, @floatFromInt(f));
}

pub fn msSinceProcessStart() f64 {
    var created: w.FILETIME = undefined;
    var dummy: [3]w.FILETIME = undefined;
    if (w.GetProcessTimes(w.GetCurrentProcess(), &created, &dummy[0], &dummy[1], &dummy[2]) == 0) return 0;
    var now: w.FILETIME = undefined;
    w.GetSystemTimePreciseAsFileTime(&now);
    return @as(f64, @floatFromInt(w.filetimeTicks(now) -% w.filetimeTicks(created))) / 10_000.0;
}

test "paths: under, equal, percent decoding" {
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    try std.testing.expect(isUnder(L("C:\\Notes\\a.md"), L("c:\\notes")));
    try std.testing.expect(isUnder(L("C:\\Notes"), L("C:\\Notes")));
    try std.testing.expect(!isUnder(L("C:\\Notes2\\a.md"), L("C:\\Notes")));
    try std.testing.expect(isUnder(L("C:\\a.md"), L("C:\\")));
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("a b.md", percentDecode("a%20b.md", &buf));
    var out: [16]u8 = undefined;
    try std.testing.expectEqualStrings("héllo", utf16ToUtf8Buf(L("héllo"), &out));

    // UTF-8 path helpers & WidePath (stack fast-path + >512 heap fallback).
    try std.testing.expect(isUnderUtf8("C:\\Notes\\a.md", "c:\\notes"));
    try std.testing.expect(isUnderUtf8("C:\\Notes", "C:\\Notes"));
    try std.testing.expect(!isUnderUtf8("C:\\Notes2\\a.md", "C:\\Notes"));
    try std.testing.expect(isUnderUtf8("C:\\a.md", "C:\\"));

    const gpa = std.testing.allocator;
    var wp_short = try WidePath.init(gpa, "C:\\café\\日本語.md");
    defer wp_short.deinit(gpa);
    try std.testing.expect(wp_short.heap == null);
    const rt_short = try wideToUtf8Alloc(gpa, wp_short.slice());
    defer gpa.free(rt_short);
    try std.testing.expectEqualStrings("C:\\café\\日本語.md", rt_short);

    var long_buf: [600]u8 = undefined;
    @memcpy(long_buf[0..3], "C:\\");
    @memset(long_buf[3..], 'a');
    var wp_long = try WidePath.init(gpa, &long_buf);
    defer wp_long.deinit(gpa);
    try std.testing.expect(wp_long.heap != null);
    const rt_long = try wideToUtf8Alloc(gpa, wp_long.slice());
    defer gpa.free(rt_long);
    try std.testing.expectEqualStrings(&long_buf, rt_long);
}
