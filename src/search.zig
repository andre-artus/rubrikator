//! Full-text search across the opened folder, without UI: the search and snippet engine
//! and a cancellable background worker (a generation counter; results are handed back
//! through `Notify`, which posts them to the UI thread). Ported from mdview; the Search tab
//! (`searchpanel.zig`) shows the results in a tree.

const std = @import("std");
const w = @import("win32.zig");
const L = w.L;

const gpa = std.heap.smp_allocator;
/// What result batches are allocated with: free them with `ResultBatch.free`.
pub const allocator = gpa;

pub const Options = struct {
    max_file_bytes: usize = 16 * 1024 * 1024,
    max_hits_per_file: usize = 50,
    max_total_hits: usize = 2000,
    max_files: usize = 500,
};

pub const Target = struct {
    path: [:0]const u16,
    rel: []const u16,
};

pub const HitItem = struct {
    line: u32,
    byte_offset: u32,
    snippet: []u16, // UTF-16LE trimmed 1-line snippet (owned by gpa)
    hl_start: u32, // UTF-16 code unit offset in `snippet`
    hl_len: u32, // UTF-16 code unit length

    fn deinit(self: *HitItem, alloc: std.mem.Allocator) void {
        alloc.free(self.snippet);
    }
};

pub const FileGroup = struct {
    path: [:0]u16,
    rel: []u16,
    total_matches: usize,
    hits: []HitItem,

    fn deinit(self: *FileGroup, alloc: std.mem.Allocator) void {
        for (self.hits) |*h| h.deinit(alloc);
        if (self.hits.len > 0) alloc.free(self.hits);
        alloc.free(self.path);
        alloc.free(self.rel);
    }
};

pub const ResultBatch = struct {
    gen: u64,
    groups: []FileGroup,
    total_matches: usize,
    truncated: bool,

    pub fn deinit(self: *ResultBatch, alloc: std.mem.Allocator) void {
        for (self.groups) |*g| g.deinit(alloc);
        if (self.groups.len > 0) alloc.free(self.groups);
        alloc.destroy(self);
    }
    /// Frees a batch the worker made (with `allocator`).
    pub fn free(self: *ResultBatch) void {
        self.deinit(allocator);
    }
};

/// On the worker thread: hands a finished batch to the UI thread. False if it couldn't (the
/// worker frees the batch then).
pub const Notify = struct {
    ctx: ?*anyopaque,
    func: *const fn (ctx: ?*anyopaque, batch: *ResultBatch) bool,
};

// ---------------------------------------------------------------- pure search & snippet engine

pub const DecodedBytes = struct {
    text: []const u8,
    owned: ?[]u8 = null,

    pub fn deinit(self: *DecodedBytes, alloc: std.mem.Allocator) void {
        if (self.owned) |o| alloc.free(o);
    }
};

/// Checks for binary content (NUL bytes) or converts UTF-16 LE/BE BOM buffers to UTF-8.
/// Returns null if `raw` appears to be binary.
pub fn decodeFileBytes(alloc: std.mem.Allocator, raw: []const u8) !?DecodedBytes {
    if (raw.len >= 2 and raw[0] == 0xFF and raw[1] == 0xFE) {
        return .{ .text = "", .owned = try utf16BomToUtf8(alloc, raw[2..], false) };
    }
    if (raw.len >= 2 and raw[0] == 0xFE and raw[1] == 0xFF) {
        return .{ .text = "", .owned = try utf16BomToUtf8(alloc, raw[2..], true) };
    }
    const probe = raw[0..@min(raw.len, 4096)];
    if (std.mem.indexOfScalar(u8, probe, 0) != null) return null;
    // Also strip UTF-8 BOM if present at byte 0? Keep offsets exact for doc.zig SourceSpan!
    return .{ .text = raw, .owned = null };
}

fn utf16BomToUtf8(alloc: std.mem.Allocator, bytes: []const u8, big_endian: bool) ![]u8 {
    const nunits = bytes.len / 2;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, nunits);
    var i: usize = 0;
    while (i < nunits) : (i += 1) {
        const u = readU16(bytes[i * 2 ..][0..2], big_endian);
        var cp: u21 = 0xFFFD;
        if (u >= 0xD800 and u <= 0xDBFF) {
            if (i + 1 < nunits) {
                const lo = readU16(bytes[(i + 1) * 2 ..][0..2], big_endian);
                if (lo >= 0xDC00 and lo <= 0xDFFF) {
                    cp = 0x10000 + ((@as(u21, u - 0xD800) << 10) | @as(u21, lo - 0xDC00));
                    i += 1;
                }
            }
        } else if (u < 0xDC00 or u > 0xDFFF) {
            cp = u;
        }
        var enc: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &enc) catch 0;
        try out.appendSlice(alloc, enc[0..len]);
    }
    return out.toOwnedSlice(alloc);
}

fn readU16(pair: *const [2]u8, big_endian: bool) u16 {
    return if (big_endian) std.mem.readInt(u16, pair, .big) else std.mem.readInt(u16, pair, .little);
}

inline fn foldByte(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

/// Case-insensitive (ASCII-folded) substring search inside `haystack[start..]`.
pub fn findFoldAscii(haystack: []const u8, start: usize, needle: []const u8) ?usize {
    if (needle.len == 0 or start + needle.len > haystack.len) return null;
    const f0 = foldByte(needle[0]);
    var i = start;
    const end = haystack.len - needle.len;
    while (i <= end) : (i += 1) {
        if (foldByte(haystack[i]) != f0) continue;
        var k: usize = 1;
        while (k < needle.len and foldByte(haystack[i + k]) == foldByte(needle[k])) : (k += 1) {}
        if (k == needle.len) return i;
    }
    return null;
}

pub const SnippetResult = struct {
    text: []u16,
    hl_start: u32,
    hl_len: u32,
};

fn utf8CharFloor(s: []const u8, idx: usize) usize {
    var i = @min(idx, s.len);
    if (i == s.len) return s.len;
    while (i > 0 and (s[i] & 0xC0) == 0x80) : (i -= 1) {}
    return i;
}

fn utf8CharCeil(s: []const u8, idx: usize) usize {
    var i = @min(idx, s.len);
    while (i < s.len and (s[i] & 0xC0) == 0x80) : (i += 1) {}
    return i;
}

/// Builds a compact 1-line UTF-16 snippet around `[match_start, match_start + match_len)` inside `raw_line`,
/// trimming indentation, normalizing tabs, adding `…` when windowed, and tracking exact UTF-16 highlight bounds.
pub fn makeSnippet(alloc: std.mem.Allocator, raw_line: []const u8, match_start: usize, match_len: usize) !SnippetResult {
    var lead: usize = 0;
    while (lead < match_start and (raw_line[lead] == ' ' or raw_line[lead] == '\t')) : (lead += 1) {}
    var trail: usize = raw_line.len;
    while (trail > match_start + match_len and (raw_line[trail - 1] == ' ' or raw_line[trail - 1] == '\t' or raw_line[trail - 1] == '\r')) : (trail -= 1) {}

    const line = raw_line[lead..trail];
    const m_start = match_start - lead;
    const m_end = m_start + match_len;

    const max_bytes: usize = 92;
    var win_start: usize = 0;
    var win_end: usize = line.len;
    if (line.len > max_bytes) {
        if (m_start > 28) {
            win_start = utf8CharFloor(line, m_start - 22);
            // Nudge to a word boundary if one is right nearby without crowding the match.
            var probe = win_start;
            const limit = @min(m_start, win_start + 8);
            while (probe < limit) : (probe += 1) {
                if (line[probe] == ' ' or line[probe] == '\t') {
                    if (probe + 1 <= m_start) win_start = probe + 1;
                    break;
                }
            }
        }
        const target_end = @max(m_end + 16, win_start + max_bytes - 4);
        win_end = utf8CharFloor(line, @min(line.len, target_end));
        if (win_end < @min(line.len, m_end)) {
            win_end = utf8CharCeil(line, @min(line.len, m_end));
        }
    }

    const hl_u8_start = @max(win_start, @min(m_start, win_end));
    const hl_u8_end = @max(hl_u8_start, @min(m_end, win_end));

    var u8_before: std.ArrayList(u8) = .empty;
    defer u8_before.deinit(alloc);
    var u8_match: std.ArrayList(u8) = .empty;
    defer u8_match.deinit(alloc);
    var u8_after: std.ArrayList(u8) = .empty;
    defer u8_after.deinit(alloc);

    if (win_start > 0) try u8_before.appendSlice(alloc, "\xE2\x80\xA6");
    try appendSanitized(&u8_before, alloc, line[win_start..hl_u8_start]);
    try appendSanitized(&u8_match, alloc, line[hl_u8_start..hl_u8_end]);
    try appendSanitized(&u8_after, alloc, line[hl_u8_end..win_end]);
    if (win_end < line.len) try u8_after.appendSlice(alloc, "\xE2\x80\xA6");

    var u16_out: std.ArrayList(u16) = .empty;
    errdefer u16_out.deinit(alloc);
    try appendUtf8ToUtf16(&u16_out, alloc, u8_before.items);
    const hl_start: u32 = @intCast(u16_out.items.len);
    try appendUtf8ToUtf16(&u16_out, alloc, u8_match.items);
    const hl_len: u32 = @intCast(u16_out.items.len - hl_start);
    try appendUtf8ToUtf16(&u16_out, alloc, u8_after.items);

    return .{
        .text = try u16_out.toOwnedSlice(alloc),
        .hl_start = hl_start,
        .hl_len = hl_len,
    };
}

fn appendSanitized(dst: *std.ArrayList(u8), alloc: std.mem.Allocator, src: []const u8) !void {
    try dst.ensureUnusedCapacity(alloc, src.len);
    for (src) |c| {
        const out_c: u8 = if (c == '\t' or c == '\r' or c == '\n') ' ' else c;
        dst.appendAssumeCapacity(out_c);
    }
}

fn appendUtf8ToUtf16(dst: *std.ArrayList(u16), alloc: std.mem.Allocator, src: []const u8) !void {
    var i: usize = 0;
    while (i < src.len) {
        const b0 = src[i];
        if (b0 < 0x80) {
            try dst.append(alloc, b0);
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b0) catch {
            try dst.append(alloc, 0xFFFD);
            i += 1;
            continue;
        };
        if (i + seq_len > src.len) {
            try dst.append(alloc, 0xFFFD);
            break;
        }
        const cp = std.unicode.utf8Decode(src[i..][0..seq_len]) catch {
            try dst.append(alloc, 0xFFFD);
            i += 1;
            continue;
        };
        if (cp <= 0xFFFF) {
            try dst.append(alloc, @intCast(cp));
        } else {
            const v = cp - 0x10000;
            try dst.append(alloc, @intCast(0xD800 + (v >> 10)));
            try dst.append(alloc, @intCast(0xDC00 + (v & 0x3FF)));
        }
        i += seq_len;
    }
}

/// Searches `text` line by line for case-insensitive occurrences of `query`, collecting up to `max_store`
/// snippets while counting `total_in_file`. Checks `cancel_gen` periodically to abort promptly on new queries.
pub fn searchText(
    alloc: std.mem.Allocator,
    text: []const u8,
    query: []const u8,
    max_store: usize,
    cancel_gen: ?*const std.atomic.Value(u64),
    expected_gen: u64,
    total_in_file: *usize,
    out: *std.ArrayList(HitItem),
) !bool {
    total_in_file.* = 0;
    if (query.len == 0 or text.len == 0) return true;

    var line_num: u32 = 1;
    var line_start: usize = 0;
    while (line_start < text.len) {
        if (cancel_gen) |cg| if ((line_num & 255) == 0 and cg.load(.acquire) != expected_gen) return false;
        const nl = std.mem.indexOfScalarPos(u8, text, line_start, '\n');
        const line_end = nl orelse text.len;
        const raw_line = text[line_start..line_end];
        const clean_line = if (raw_line.len > 0 and raw_line[raw_line.len - 1] == '\r') raw_line[0 .. raw_line.len - 1] else raw_line;

        var pos: usize = 0;
        while (findFoldAscii(clean_line, pos, query)) |found| {
            total_in_file.* += 1;
            if (out.items.len < max_store) {
                const sn = try makeSnippet(alloc, clean_line, found, query.len);
                errdefer alloc.free(sn.text);
                try out.append(alloc, .{
                    .line = line_num,
                    .byte_offset = @intCast(line_start + found),
                    .snippet = sn.text,
                    .hl_start = sn.hl_start,
                    .hl_len = sn.hl_len,
                });
            }
            pos = found + query.len;
        }

        if (nl == null) break;
        line_start = line_end + 1;
        line_num += 1;
    }
    return true;
}

// ---------------------------------------------------------------- background search worker

pub const Worker = struct {
    const SnapshotFile = struct { path: [:0]u16, rel: []u16 };
    const Job = struct {
        gen: u64,
        query_u8: []u8,
        files: []SnapshotFile,

        fn deinit(self: *Job) void {
            for (self.files) |f| {
                gpa.free(f.path);
                gpa.free(f.rel);
            }
            if (self.files.len > 0) gpa.free(self.files);
            gpa.free(self.query_u8);
            gpa.destroy(self);
        }
    };

    generation: std.atomic.Value(u64) = .init(0),
    quit: std.atomic.Value(bool) = .init(false),
    // Persistent std.Io worker task + futex Mutex/Condition (replaces raw Win32 CreateThread/CreateEventW/SRWLOCK).
    io: ?std.Io = null,
    lock: std.Io.Mutex = .init,
    wake: std.Io.Condition = .init,
    pending: ?*Job = null,
    future: ?std.Io.Future(void) = null,
    notify: ?Notify = null,

    pub fn ensureStarted(self: *Worker, io: std.Io, notify: Notify) void {
        self.io = io;
        if (self.future != null) return;
        self.quit.store(false, .release);
        self.notify = notify;
        self.future = io.concurrent(workerMain, .{self}) catch null;
    }

    /// Stops and awaits the worker task and frees any pending job.
    pub fn stop(self: *Worker) void {
        self.quit.store(true, .seq_cst);
        _ = self.cancel();
        if (self.io) |io| {
            self.lock.lockUncancelable(io);
            self.wake.signal(io);
            self.lock.unlock(io);
            if (self.future) |*f| {
                f.cancel(io);
                self.future = null;
            }
        }
        _ = self.cancel();
        self.notify = null;
        self.io = null;
        self.quit.store(false, .release);
    }

    pub fn cancel(self: *Worker) u64 {
        const gen = self.generation.fetchAdd(1, .seq_cst) + 1;
        if (self.io) |io| {
            self.lock.lockUncancelable(io);
            if (self.pending) |old| {
                self.pending = null;
                self.lock.unlock(io);
                old.deinit();
            } else {
                self.lock.unlock(io);
            }
        } else if (self.pending) |old| {
            self.pending = null;
            old.deinit();
        }
        return gen;
    }

    pub fn start(self: *Worker, io: std.Io, notify: Notify, targets: []const Target, query_u16: []const u16) u64 {
        self.ensureStarted(io, notify);
        const trimmed = std.mem.trim(u16, query_u16, &.{ ' ', '\t', '\r', '\n' });
        if (trimmed.len == 0 or targets.len == 0) return self.cancel();

        const gen = self.generation.fetchAdd(1, .seq_cst) + 1;
        const q8 = utf16ToUtf8Alloc(gpa, trimmed) catch return gen;
        const files = gpa.alloc(SnapshotFile, targets.len) catch {
            gpa.free(q8);
            return gen;
        };
        var n: usize = 0;
        for (targets) |t| {
            const p = gpa.dupeSentinel(u16, t.path, 0) catch {
                for (files[0..n]) |f| {
                    gpa.free(f.path);
                    gpa.free(f.rel);
                }
                gpa.free(files);
                gpa.free(q8);
                return gen;
            };
            const r = gpa.dupe(u16, t.rel) catch {
                gpa.free(p);
                for (files[0..n]) |f| {
                    gpa.free(f.path);
                    gpa.free(f.rel);
                }
                gpa.free(files);
                gpa.free(q8);
                return gen;
            };
            files[n] = .{ .path = p, .rel = r };
            n += 1;
        }
        const job = gpa.create(Job) catch {
            for (files) |f| {
                gpa.free(f.path);
                gpa.free(f.rel);
            }
            gpa.free(files);
            gpa.free(q8);
            return gen;
        };
        job.* = .{ .gen = gen, .query_u8 = q8, .files = files };

        self.lock.lockUncancelable(io);
        const prev = self.pending;
        self.pending = job;
        self.wake.signal(io);
        self.lock.unlock(io);
        if (prev) |p| p.deinit();
        return gen;
    }

    fn workerMain(self: *Worker) void {
        const io = self.io orelse return;
        while (!self.quit.load(.acquire)) {
            self.lock.lockUncancelable(io);
            while (self.pending == null and !self.quit.load(.acquire)) {
                self.wake.wait(io, &self.lock) catch {
                    self.lock.unlock(io);
                    return;
                };
            }
            const job = self.pending;
            self.pending = null;
            self.lock.unlock(io);
            if (job) |j| {
                defer j.deinit();
                if (self.quit.load(.acquire)) break;
                self.runJob(j);
            }
        }
    }

    fn runJob(self: *Worker, job: *const Job) void {
        const opts: Options = .{};
        if (self.generation.load(.acquire) != job.gen) return;

        var groups: std.ArrayList(FileGroup) = .empty;
        var total_hits: usize = 0;
        var stored_hits: usize = 0;
        var truncated = false;

        defer {
            for (groups.items) |*g| g.deinit(gpa);
            groups.deinit(gpa);
        }

        for (job.files) |f| {
            if (self.generation.load(.acquire) != job.gen) return;
            if (stored_hits >= opts.max_total_hits or groups.items.len >= opts.max_files) {
                truncated = true;
                break;
            }
            const raw = readBoundedFile(f.path, opts.max_file_bytes) orelse continue;
            defer gpa.free(raw);

            var dec = (decodeFileBytes(gpa, raw) catch continue) orelse continue;
            defer dec.deinit(gpa);
            const text = if (dec.owned) |o| o else dec.text;

            var file_hits: std.ArrayList(HitItem) = .empty;
            var file_total: usize = 0;
            const budget = @min(opts.max_hits_per_file, opts.max_total_hits - stored_hits);
            const ok = searchText(gpa, text, job.query_u8, budget, &self.generation, job.gen, &file_total, &file_hits) catch {
                for (file_hits.items) |*h| h.deinit(gpa);
                file_hits.deinit(gpa);
                continue;
            };
            if (!ok) {
                for (file_hits.items) |*h| h.deinit(gpa);
                file_hits.deinit(gpa);
                return;
            }
            if (file_hits.items.len == 0) {
                file_hits.deinit(gpa);
                continue;
            }
            total_hits += file_total;
            stored_hits += file_hits.items.len;

            const path_dup = gpa.dupeSentinel(u16, f.path, 0) catch {
                for (file_hits.items) |*h| h.deinit(gpa);
                file_hits.deinit(gpa);
                continue;
            };
            const rel_dup = gpa.dupe(u16, f.rel) catch {
                gpa.free(path_dup);
                for (file_hits.items) |*h| h.deinit(gpa);
                file_hits.deinit(gpa);
                continue;
            };
            const owned_hits = file_hits.toOwnedSlice(gpa) catch {
                gpa.free(path_dup);
                gpa.free(rel_dup);
                for (file_hits.items) |*h| h.deinit(gpa);
                file_hits.deinit(gpa);
                continue;
            };
            groups.append(gpa, .{
                .path = path_dup,
                .rel = rel_dup,
                .total_matches = file_total,
                .hits = owned_hits,
            }) catch {
                gpa.free(path_dup);
                gpa.free(rel_dup);
                for (owned_hits) |*h| h.deinit(gpa);
                gpa.free(owned_hits);
            };
        }

        if (self.generation.load(.acquire) != job.gen) return;
        const batch = gpa.create(ResultBatch) catch return;
        batch.* = .{
            .gen = job.gen,
            .groups = groups.toOwnedSlice(gpa) catch {
                gpa.destroy(batch);
                return;
            },
            .total_matches = total_hits,
            .truncated = truncated,
        };
        if (self.notify) |n| {
            if (!n.func(n.ctx, batch)) batch.deinit(gpa);
        } else {
            batch.deinit(gpa);
        }
    }
};

fn readBoundedFile(path: [:0]const u16, max_bytes: usize) ?[]u8 {
    const h = w.CreateFileW(path, w.GENERIC_READ, w.FILE_SHARE_READ | w.FILE_SHARE_WRITE | w.FILE_SHARE_DELETE, null, w.OPEN_EXISTING, w.FILE_FLAG_SEQUENTIAL_SCAN, null);
    if (h == w.INVALID_HANDLE_VALUE) return null;
    defer _ = w.CloseHandle(h);
    var size: i64 = 0;
    if (w.GetFileSizeEx(h, &size) == 0 or size <= 0 or @as(u64, @intCast(size)) > max_bytes) return null;
    const buf = gpa.alloc(u8, @intCast(size)) catch return null;
    var got: u32 = 0;
    if (w.ReadFile(h, buf.ptr, @intCast(buf.len), &got, null) == 0) {
        gpa.free(buf);
        return null;
    }
    if (got == buf.len) return buf;
    if (got == 0) {
        gpa.free(buf);
        return null;
    }
    const exact = gpa.dupe(u8, buf[0..got]) catch {
        gpa.free(buf);
        return null;
    };
    gpa.free(buf);
    return exact;
}

fn utf16ToUtf8Alloc(alloc: std.mem.Allocator, src: []const u16) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var it = std.unicode.Utf16LeIterator.init(src);
    while (it.nextCodepoint() catch null) |cp| {
        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &enc) catch continue;
        try out.appendSlice(alloc, enc[0..n]);
    }
    return out.toOwnedSlice(alloc);
}

test "searchText case-insensitive matches, line numbers, and limits" {
    const alloc = std.testing.allocator;
    const text =
        "First line\n" ++
        "  Hello World and HELLO again\r\n" ++
        "Third line\n" ++
        "hello bottom";
    var hits: std.ArrayList(HitItem) = .empty;
    defer {
        for (hits.items) |*h| h.deinit(alloc);
        hits.deinit(alloc);
    }
    var total: usize = 0;
    const ok = try searchText(alloc, text, "hello", 2, null, 0, &total, &hits);
    try std.testing.expect(ok);
    try std.testing.expectEqual(@as(usize, 3), total);
    try std.testing.expectEqual(@as(usize, 2), hits.items.len);

    // Line 2, first match: leading spaces trimmed.
    try std.testing.expectEqual(@as(u32, 2), hits.items[0].line);
    try std.testing.expectEqual(@as(u32, 13), hits.items[0].byte_offset);
    try std.testing.expectEqualSlices(u16, L("Hello World and HELLO again"), hits.items[0].snippet);
    try std.testing.expectEqual(@as(u32, 0), hits.items[0].hl_start);
    try std.testing.expectEqual(@as(u32, 5), hits.items[0].hl_len);

    // Line 2, second match.
    try std.testing.expectEqual(@as(u32, 2), hits.items[1].line);
    try std.testing.expectEqual(@as(u32, 16), hits.items[1].hl_start);
    try std.testing.expectEqual(@as(u32, 5), hits.items[1].hl_len);
}

test "makeSnippet windows long lines and keeps UTF-16 highlight indices exact" {
    const alloc = std.testing.allocator;
    const filler1 = "word word word word word word word word word word word word word word word ";
    const filler2 = "more more more more more more more more more more more more ";
    const line = "    \tPrefix café résumé " ++ filler1 ++ "targetMatch trailing context " ++ filler2;
    const idx = std.mem.indexOf(u8, line, "targetMatch").?;
    const sn = try makeSnippet(alloc, line, idx, "targetMatch".len);
    defer alloc.free(sn.text);

    try std.testing.expect(sn.text[0] == 0x2026);
    try std.testing.expect(sn.text[sn.text.len - 1] == 0x2026);
    try std.testing.expectEqualSlices(u16, L("targetMatch"), sn.text[sn.hl_start..][0..sn.hl_len]);

    // Multi-byte UTF-8 before match aligns UTF-16 highlight accurately.
    const mb_line = "café ☕ match here";
    const mb_idx = std.mem.indexOf(u8, mb_line, "match").?;
    const mb_sn = try makeSnippet(alloc, mb_line, mb_idx, "match".len);
    defer alloc.free(mb_sn.text);
    try std.testing.expectEqualSlices(u16, L("match"), mb_sn.text[mb_sn.hl_start..][0..mb_sn.hl_len]);
}

test "decodeFileBytes skips binary files and converts UTF-16 BOM" {
    const alloc = std.testing.allocator;
    const bin = "PNG\x89\x00\x01\x02";
    try std.testing.expect((try decodeFileBytes(alloc, bin)) == null);

    // UTF-16LE BOM + "hi"
    const u16le = [_]u8{ 0xFF, 0xFE, 'h', 0, 'i', 0 };
    var dec = (try decodeFileBytes(alloc, &u16le)).?;
    defer dec.deinit(alloc);
    try std.testing.expectEqualStrings("hi", dec.owned.?);

    // UTF-16BE BOM + "ok"
    const u16be = [_]u8{ 0xFE, 0xFF, 0, 'o', 0, 'k' };
    var dec_be = (try decodeFileBytes(alloc, &u16be)).?;
    defer dec_be.deinit(alloc);
    try std.testing.expectEqualStrings("ok", dec_be.owned.?);
}

test "searchText aborts promptly when generation changes" {
    const alloc = std.testing.allocator;
    var gen: std.atomic.Value(u64) = .init(2);
    const big = try alloc.alloc(u8, 300 * 9);
    defer alloc.free(big);
    for (0..300) |i| @memcpy(big[i * 9 ..][0..9], "line one\n");
    var total: usize = 0;
    var hits: std.ArrayList(HitItem) = .empty;
    defer {
        for (hits.items) |*h| h.deinit(alloc);
        hits.deinit(alloc);
    }
    const ok = try searchText(alloc, big, "line", 500, &gen, 1, &total, &hits);
    try std.testing.expect(!ok);
}

test "Worker starts and stops cleanly on std.Io" {
    const Sink = struct {
        done_gen: std.atomic.Value(u64) = .init(0),
        fn onBatch(ctx: ?*anyopaque, batch: *ResultBatch) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            defer batch.free();
            self.done_gen.store(batch.gen, .release);
            return true;
        }
    };
    var sink: Sink = .{};
    var worker: Worker = .{};
    defer worker.stop();
    const notify: Notify = .{ .ctx = &sink, .func = Sink.onBatch };
    const targets = [_]Target{.{ .path = L("Z:\\no\\such\\file.md"), .rel = L("file.md") }};
    const gen = worker.start(std.testing.io, notify, &targets, L("needle"));
    // Wait briefly for the worker task to process the nonexistent file and deliver its empty batch.
    var spins: usize = 0;
    while (sink.done_gen.load(.acquire) != gen and spins < 500) : (spins += 1) {
        std.testing.io.sleep(.fromMilliseconds(2), .awake) catch {};
    }
    try std.testing.expectEqual(gen, sink.done_gen.load(.acquire));
}
