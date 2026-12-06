//! The worker behind View > Files > Only folders with Markdown: answers "is there a
//! Markdown file somewhere under this folder?" for the folders the Files tree shows, on a
//! thread of its own, and hands the answers to the UI thread. Each question may look at a
//! limited number of folders; past that the answer is "yes", to be safe.

const std = @import("std");
const lt = @import("lattice");
const w = @import("win32.zig");
const files = @import("files.zig");

/// Folders one answer may look at before it says "yes".
pub const budget = 4000;

pub const Result = struct {
    /// The tree's generation when it asked (answers for an older tree are dropped).
    gen: u32,
    /// What the tree said about the folder (1: shown, 0: hidden, asked again).
    tag: usize,
    path: [:0]u16,
    has_markdown: bool,
};

pub const Scanner = struct {
    gpa: std.mem.Allocator,
    platform: *lt.Platform,
    thread: ?std.Thread = null,
    lock: w.SRWLOCK = .{},
    wake: ?w.HANDLE = null,
    jobs: std.ArrayList(Job) = .empty,
    results: std.ArrayList(Result) = .empty,
    drain_posted: bool = false,
    quit: bool = false,
    /// Drops the job in progress (the tree was rebuilt).
    cancel: std.atomic.Value(bool) = .init(false),
    /// Gets the answers, on the UI thread.
    on_result: Callback,

    pub const Callback = struct {
        ctx: *anyopaque,
        func: *const fn (*anyopaque, Result) void,
    };

    const Job = struct { gen: u32, tag: usize, path: [:0]u16 };

    pub fn create(gpa: std.mem.Allocator, platform: *lt.Platform, on_result: Callback) !*Scanner {
        const s = try gpa.create(Scanner);
        errdefer gpa.destroy(s);
        s.* = .{ .gpa = gpa, .platform = platform, .on_result = on_result };
        s.wake = w.CreateEventW(null, w.FALSE, w.FALSE, null) orelse return error.CannotStart;
        s.thread = std.Thread.spawn(.{}, run, .{s}) catch |e| {
            _ = w.CloseHandle(s.wake.?);
            return e;
        };
        return s;
    }

    /// Stops the thread. Answers already posted to the UI thread are dropped.
    pub fn destroy(s: *Scanner) void {
        w.AcquireSRWLockExclusive(&s.lock);
        s.quit = true;
        s.cancel.store(true, .release);
        w.ReleaseSRWLockExclusive(&s.lock);
        _ = w.SetEvent(s.wake.?);
        if (s.thread) |t| t.join();
        _ = w.CloseHandle(s.wake.?);
        s.clearLocked();
        s.jobs.deinit(s.gpa);
        s.results.deinit(s.gpa);
        // A drain already posted still points here: it frees the scanner instead.
        if (s.drain_posted) return;
        s.gpa.destroy(s);
    }

    pub fn push(s: *Scanner, gen: u32, tag: usize, path: []const u16) void {
        const copy = s.gpa.dupeSentinel(u16, path, 0) catch return;
        w.AcquireSRWLockExclusive(&s.lock);
        s.jobs.append(s.gpa, .{ .gen = gen, .tag = tag, .path = copy }) catch s.gpa.free(copy);
        w.ReleaseSRWLockExclusive(&s.lock);
        _ = w.SetEvent(s.wake.?);
    }

    /// Drops queued questions and answers, and stops the one in progress.
    pub fn clear(s: *Scanner) void {
        w.AcquireSRWLockExclusive(&s.lock);
        defer w.ReleaseSRWLockExclusive(&s.lock);
        s.cancel.store(true, .release);
        s.clearLocked();
    }

    fn clearLocked(s: *Scanner) void {
        for (s.jobs.items) |j| s.gpa.free(j.path);
        s.jobs.clearRetainingCapacity();
        for (s.results.items) |r| s.gpa.free(r.path);
        s.results.clearRetainingCapacity();
    }

    fn run(s: *Scanner) void {
        while (true) {
            w.AcquireSRWLockExclusive(&s.lock);
            if (s.quit) {
                w.ReleaseSRWLockExclusive(&s.lock);
                return;
            }
            // The folders added last are the ones just expanded: answer those first.
            const job = s.jobs.pop() orelse {
                w.ReleaseSRWLockExclusive(&s.lock);
                _ = w.WaitForSingleObject(s.wake.?, w.INFINITE);
                continue;
            };
            s.cancel.store(false, .release);
            w.ReleaseSRWLockExclusive(&s.lock);

            var left: usize = budget;
            const answer = hasMarkdownBeneath(s.gpa, job.path, &left, &s.cancel) orelse {
                s.gpa.free(job.path);
                continue;
            };
            w.AcquireSRWLockExclusive(&s.lock);
            if (s.quit) {
                w.ReleaseSRWLockExclusive(&s.lock);
                s.gpa.free(job.path);
                return;
            }
            s.results.append(s.gpa, .{ .gen = job.gen, .tag = job.tag, .path = job.path, .has_markdown = answer }) catch s.gpa.free(job.path);
            const post = !s.drain_posted;
            s.drain_posted = true;
            w.ReleaseSRWLockExclusive(&s.lock);
            if (post) s.platform.postToUi(.of(Scanner, s, drain)) catch {
                w.AcquireSRWLockExclusive(&s.lock);
                s.drain_posted = false;
                w.ReleaseSRWLockExclusive(&s.lock);
            };
        }
    }

    /// On the UI thread: hands the answers over.
    fn drain(s: *Scanner) void {
        if (s.quit) {
            // Destroyed while this was queued.
            s.gpa.destroy(s);
            return;
        }
        w.AcquireSRWLockExclusive(&s.lock);
        s.drain_posted = false;
        const batch = s.results.toOwnedSlice(s.gpa) catch {
            w.ReleaseSRWLockExclusive(&s.lock);
            return;
        };
        w.ReleaseSRWLockExclusive(&s.lock);
        defer {
            for (batch) |r| s.gpa.free(r.path);
            s.gpa.free(batch);
        }
        for (batch) |r| s.on_result.func(s.on_result.ctx, r);
    }
};

/// Whether `root` has a Markdown file (by extension) anywhere beneath it. Looks at no more
/// than `left.*` folders (then says yes); null when `cancel` was set.
pub fn hasMarkdownBeneath(gpa: std.mem.Allocator, root: []const u16, left: *usize, cancel: *const std.atomic.Value(bool)) ?bool {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var queue: std.ArrayList([]const u16) = .empty;
    queue.append(a, root) catch return true;
    var qi: usize = 0;
    while (qi < queue.items.len) : (qi += 1) {
        if (cancel.load(.acquire)) return null;
        if (left.* == 0) return true;
        left.* -= 1;
        const dir = queue.items[qi];
        const sep: usize = if (dir.len > 0 and dir[dir.len - 1] == '\\') 0 else 1;
        const pat = a.alloc(u16, dir.len + sep + 2) catch return true;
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
                if (fd.dwFileAttributes & w.FILE_ATTRIBUTE_DIRECTORY == 0) {
                    if (files.hasListedExt(name)) return true;
                } else if (fd.dwFileAttributes & w.FILE_ATTRIBUTE_REPARSE_POINT == 0) {
                    const full = a.alloc(u16, dir.len + sep + name.len) catch return true;
                    @memcpy(full[0..dir.len], dir);
                    if (sep == 1) full[dir.len] = '\\';
                    @memcpy(full[dir.len + sep ..], name);
                    queue.append(a, full) catch return true;
                }
            }
            if (w.FindNextFileW(h, &fd) == 0) break;
        }
    }
    return false;
}

test "no folder, no Markdown; an exhausted budget says yes" {
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    var cancel: std.atomic.Value(bool) = .init(false);
    var left: usize = 10;
    try std.testing.expectEqual(@as(?bool, false), hasMarkdownBeneath(std.testing.allocator, L("Z:\\no\\such\\folder"), &left, &cancel));
    left = 0;
    try std.testing.expectEqual(@as(?bool, true), hasMarkdownBeneath(std.testing.allocator, L("C:\\"), &left, &cancel));
    cancel.store(true, .release);
    left = 10;
    try std.testing.expectEqual(@as(?bool, null), hasMarkdownBeneath(std.testing.allocator, L("C:\\"), &left, &cancel));
}
