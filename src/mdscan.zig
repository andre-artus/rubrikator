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
    path: []u8,
    has_markdown: bool,
};

pub const Scanner = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    platform: *lt.Platform,
    // Background scan task on the shared std.Io pool (replaces raw std.Thread + Win32 CreateEventW/SRWLOCK).
    future: std.Io.Future(void) = undefined,
    lock: std.Io.Mutex = .init,
    wake: std.Io.Condition = .init,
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

    const Job = struct { gen: u32, tag: usize, path: []u8 };

    pub fn create(gpa: std.mem.Allocator, io: std.Io, platform: *lt.Platform, on_result: Callback) !*Scanner {
        const s = try gpa.create(Scanner);
        errdefer gpa.destroy(s);
        s.* = .{ .gpa = gpa, .io = io, .platform = platform, .on_result = on_result };
        s.future = try io.concurrent(run, .{s});
        return s;
    }

    /// Stops the worker task. Answers already posted to the UI thread are dropped.
    pub fn destroy(s: *Scanner) void {
        s.lock.lockUncancelable(s.io);
        s.quit = true;
        s.cancel.store(true, .release);
        s.wake.signal(s.io);
        s.lock.unlock(s.io);
        // Cancel and await the Io future (wakes idle `wake.wait` immediately).
        s.future.cancel(s.io);
        s.clearLocked();
        s.jobs.deinit(s.gpa);
        s.results.deinit(s.gpa);
        // A drain already posted still points here: it frees the scanner instead.
        if (s.drain_posted) return;
        s.gpa.destroy(s);
    }

    pub fn push(s: *Scanner, gen: u32, tag: usize, path: []const u8) void {
        const copy = s.gpa.dupe(u8, path) catch return;
        s.lock.lockUncancelable(s.io);
        s.jobs.append(s.gpa, .{ .gen = gen, .tag = tag, .path = copy }) catch s.gpa.free(copy);
        s.wake.signal(s.io);
        s.lock.unlock(s.io);
    }

    /// Drops queued questions and answers, and stops the one in progress.
    pub fn clear(s: *Scanner) void {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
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
            s.lock.lockUncancelable(s.io);
            if (s.quit) {
                s.lock.unlock(s.io);
                return;
            }
            // The folders added last are the ones just expanded: answer those first.
            const job = s.jobs.pop() orelse {
                s.wake.wait(s.io, &s.lock) catch {
                    s.lock.unlock(s.io);
                    return;
                };
                s.lock.unlock(s.io);
                continue;
            };
            s.cancel.store(false, .release);
            s.lock.unlock(s.io);

            var left: usize = budget;
            const answer = hasMarkdownBeneath(s.gpa, job.path, &left, &s.cancel) orelse {
                s.gpa.free(job.path);
                continue;
            };
            s.lock.lockUncancelable(s.io);
            if (s.quit) {
                s.lock.unlock(s.io);
                s.gpa.free(job.path);
                return;
            }
            s.results.append(s.gpa, .{ .gen = job.gen, .tag = job.tag, .path = job.path, .has_markdown = answer }) catch s.gpa.free(job.path);
            const post = !s.drain_posted;
            s.drain_posted = true;
            s.lock.unlock(s.io);
            if (post) s.platform.postToUi(.of(Scanner, s, drain)) catch {
                s.lock.lockUncancelable(s.io);
                s.drain_posted = false;
                s.lock.unlock(s.io);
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
        s.lock.lockUncancelable(s.io);
        s.drain_posted = false;
        const batch = s.results.toOwnedSlice(s.gpa) catch {
            s.lock.unlock(s.io);
            return;
        };
        s.lock.unlock(s.io);
        defer {
            for (batch) |r| s.gpa.free(r.path);
            s.gpa.free(batch);
        }
        for (batch) |r| s.on_result.func(s.on_result.ctx, r);
    }
};

/// Whether `root` (UTF-8) has a Markdown file (by extension) anywhere beneath it. Looks at
/// no more than `left.*` folders (then says yes); null when `cancel` was set.
pub fn hasMarkdownBeneath(gpa: std.mem.Allocator, root: []const u8, left: *usize, cancel: *const std.atomic.Value(bool)) ?bool {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // Keep internal BFS traversal in UTF-16 for FindFirstFileExW; public API stays UTF-8.
    const wroot = std.unicode.wtf8ToWtf16LeAlloc(a, root) catch return true;
    var queue: std.ArrayList([]const u16) = .empty;
    queue.append(a, wroot) catch return true;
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
                    if (files.hasListedExtWide(name)) return true;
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
    var cancel: std.atomic.Value(bool) = .init(false);
    var left: usize = 10;
    try std.testing.expectEqual(@as(?bool, false), hasMarkdownBeneath(std.testing.allocator, "Z:\\no\\such\\folder", &left, &cancel));
    left = 0;
    try std.testing.expectEqual(@as(?bool, true), hasMarkdownBeneath(std.testing.allocator, "C:\\", &left, &cancel));
    cancel.store(true, .release);
    left = 10;
    try std.testing.expectEqual(@as(?bool, null), hasMarkdownBeneath(std.testing.allocator, "C:\\", &left, &cancel));
}
