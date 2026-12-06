//! Safe single-byte in-place task-list checkbox persistence and per-document undo/redo.

const std = @import("std");
const w = @import("win32.zig");
const util = @import("util.zig");

pub const VerifyResult = union(enum) {
    ok: struct { old_byte: u8, new_byte: u8 },
    mismatch,
    invalid_offset,
};

/// Verifies a 3-byte `[x]` / `[ ]` / `[X]` window against the loaded checkbox state and
/// computes the replacement byte (preserving a specific byte such as `'X'` if `force_byte` is set).
pub fn checkWindow(win: [3]u8, expect_checked: bool, force_byte: ?u8) VerifyResult {
    if (win[0] != '[' or win[2] != ']') return .mismatch;
    if (expect_checked) {
        if (win[1] != 'x' and win[1] != 'X') return .mismatch;
    } else {
        if (win[1] != ' ') return .mismatch;
    }
    const new_byte = force_byte orelse if (expect_checked) @as(u8, ' ') else @as(u8, 'x');
    if (new_byte != ' ' and new_byte != 'x' and new_byte != 'X') return .invalid_offset;
    return .{ .ok = .{ .old_byte = win[1], .new_byte = new_byte } };
}

/// Patches a single checkbox byte in an in-memory UTF-8 buffer after verifying `[mark_offset - 1 .. mark_offset + 2]`.
pub fn patchSlice(buf: []u8, mark_offset: u32, expect_checked: bool, force_byte: ?u8) VerifyResult {
    if (mark_offset == 0 or @as(usize, mark_offset) + 2 > buf.len) return .invalid_offset;
    const win = buf[mark_offset - 1 ..][0..3].*;
    const vr = checkWindow(win, expect_checked, force_byte);
    if (vr == .ok) buf[mark_offset] = vr.ok.new_byte;
    return vr;
}

pub const FileStats = struct {
    mtime: u64,
    size: u64,
    readonly: bool,
};

pub fn readFileStats(path: []const u8) ?FileStats {
    var wp = util.WidePath.init(std.heap.smp_allocator, path) catch return null;
    defer wp.deinit(std.heap.smp_allocator);
    var data: w.WIN32_FILE_ATTRIBUTE_DATA = undefined;
    if (w.GetFileAttributesExW(wp.slice(), 0, &data) == 0) return null;
    return .{
        .mtime = w.filetimeTicks(data.ftLastWriteTime),
        .size = (@as(u64, data.nFileSizeHigh) << 32) | data.nFileSizeLow,
        .readonly = (data.dwFileAttributes & w.FILE_ATTRIBUTE_READONLY) != 0,
    };
}

pub const PatchOutcome = union(enum) {
    ok: struct { old_byte: u8, new_byte: u8, new_mtime: u64 },
    changed_on_disk,
    read_only,
    permission_denied,
    locked,
    not_found,
    io_error,

    pub fn errorMessage(self: PatchOutcome) []const u8 {
        return switch (self) {
            .ok => "",
            .changed_on_disk => "File changed externally on disk; reloaded.",
            .read_only => "Cannot save checkbox: file is read-only.",
            .permission_denied => "Cannot save checkbox: permission denied.",
            .locked => "Cannot save checkbox: file is locked by another program.",
            .not_found => "Cannot save checkbox: file not found on disk.",
            .io_error => "Cannot save checkbox: could not write to file.",
        };
    }
};

fn mapLastError() PatchOutcome {
    return switch (w.GetLastError()) {
        w.ERROR_FILE_NOT_FOUND, w.ERROR_PATH_NOT_FOUND => .not_found,
        w.ERROR_ACCESS_DENIED => .permission_denied,
        w.ERROR_SHARING_VIOLATION, w.ERROR_LOCK_VIOLATION => .locked,
        else => .io_error,
    };
}

fn verifyReadOnlyWindow(path: [:0]const u16, expected_size: u64, expected_mtime: u64, mark_offset: u32, expect_checked: bool, force_byte: ?u8) PatchOutcome {
    const rh = w.CreateFileW(
        path,
        w.GENERIC_READ,
        w.FILE_SHARE_READ | w.FILE_SHARE_WRITE | w.FILE_SHARE_DELETE,
        null,
        w.OPEN_EXISTING,
        w.FILE_FLAG_SEQUENTIAL_SCAN,
        null,
    );
    if (rh == w.INVALID_HANDLE_VALUE) return mapLastError();
    defer _ = w.CloseHandle(rh);
    var fsize: i64 = 0;
    var ft: w.FILETIME = undefined;
    if (w.GetFileSizeEx(rh, &fsize) == 0 or w.GetFileTime(rh, null, null, &ft) == 0) return .io_error;
    if (fsize < 0 or @as(u64, @intCast(fsize)) != expected_size or w.filetimeTicks(ft) != expected_mtime) return .changed_on_disk;
    if (w.SetFilePointerEx(rh, @intCast(mark_offset - 1), null, w.FILE_BEGIN) == 0) return .io_error;
    var win: [3]u8 = undefined;
    var got: u32 = 0;
    if (w.ReadFile(rh, &win, 3, &got, null) == 0) return .io_error;
    if (got != 3 or checkWindow(win, expect_checked, force_byte) != .ok) return .changed_on_disk;
    return .read_only;
}

/// Safely patches the single byte at `mark_offset` in `path` (UTF-8) after checking size,
/// mtime, and the surrounding `[` ... `]` 3-byte window on disk.
pub fn patchCheckboxByte(
    path: []const u8,
    expected_size: u64,
    expected_mtime: u64,
    mark_offset: u32,
    expect_checked: bool,
    force_byte: ?u8,
) PatchOutcome {
    var wp = util.WidePath.init(std.heap.smp_allocator, path) catch return .io_error;
    defer wp.deinit(std.heap.smp_allocator);
    const wpath = wp.slice();
    var attrs: w.WIN32_FILE_ATTRIBUTE_DATA = undefined;
    if (w.GetFileAttributesExW(wpath, 0, &attrs) == 0) return mapLastError();

    const cur_size = (@as(u64, attrs.nFileSizeHigh) << 32) | attrs.nFileSizeLow;
    const cur_mtime = w.filetimeTicks(attrs.ftLastWriteTime);
    if (cur_size != expected_size or cur_mtime != expected_mtime) return .changed_on_disk;
    if (mark_offset == 0 or @as(u64, mark_offset) + 2 > cur_size) return .changed_on_disk;

    if ((attrs.dwFileAttributes & w.FILE_ATTRIBUTE_READONLY) != 0) {
        return verifyReadOnlyWindow(wpath, expected_size, expected_mtime, mark_offset, expect_checked, force_byte);
    }

    const h = w.CreateFileW(
        wpath,
        w.GENERIC_READ | w.GENERIC_WRITE,
        w.FILE_SHARE_READ,
        null,
        w.OPEN_EXISTING,
        0,
        null,
    );
    if (h == w.INVALID_HANDLE_VALUE) return mapLastError();

    var closed = false;
    defer if (!closed) {
        _ = w.CloseHandle(h);
    };

    var fsize: i64 = 0;
    var ft: w.FILETIME = undefined;
    if (w.GetFileSizeEx(h, &fsize) == 0 or w.GetFileTime(h, null, null, &ft) == 0) return .io_error;
    if (fsize < 0 or @as(u64, @intCast(fsize)) != expected_size or w.filetimeTicks(ft) != expected_mtime) {
        return .changed_on_disk;
    }

    if (w.SetFilePointerEx(h, @intCast(mark_offset - 1), null, w.FILE_BEGIN) == 0) return .io_error;
    var win: [3]u8 = undefined;
    var got: u32 = 0;
    if (w.ReadFile(h, &win, 3, &got, null) == 0) return mapLastError();
    if (got != 3) return .changed_on_disk;

    const vr = checkWindow(win, expect_checked, force_byte);
    const v = switch (vr) {
        .ok => |ok| ok,
        .mismatch, .invalid_offset => return .changed_on_disk,
    };

    if (w.SetFilePointerEx(h, @intCast(mark_offset), null, w.FILE_BEGIN) == 0) return .io_error;
    const out = [1]u8{v.new_byte};
    var written: u32 = 0;
    if (w.WriteFile(h, &out, 1, &written, null) == 0 or written != 1) return mapLastError();
    _ = w.FlushFileBuffers(h);

    var new_ft: w.FILETIME = undefined;
    const have_ft = w.GetFileTime(h, null, null, &new_ft) != 0;

    _ = w.CloseHandle(h);
    closed = true;

    const new_mtime = if (have_ft)
        w.filetimeTicks(new_ft)
    else if (readFileStats(path)) |st|
        st.mtime
    else
        expected_mtime;
    return .{ .ok = .{ .old_byte = v.old_byte, .new_byte = v.new_byte, .new_mtime = new_mtime } };
}

pub const ToggleAction = struct {
    block: usize,
    mark_offset: u32,
    old_byte: u8,
    new_byte: u8,
};

/// Bounded per-document undo/redo stack for checkbox toggles.
pub const ToggleHistory = struct {
    undo_buf: [256]ToggleAction = undefined,
    undo_len: usize = 0,
    redo_buf: [256]ToggleAction = undefined,
    redo_len: usize = 0,

    pub fn clear(self: *ToggleHistory) void {
        self.undo_len = 0;
        self.redo_len = 0;
    }

    pub fn canUndo(self: *const ToggleHistory) bool {
        return self.undo_len > 0;
    }

    pub fn canRedo(self: *const ToggleHistory) bool {
        return self.redo_len > 0;
    }

    /// Records a new user toggle and clears the redo stack.
    pub fn record(self: *ToggleHistory, act: ToggleAction) void {
        self.pushUndo(act);
        self.redo_len = 0;
    }

    pub fn pushUndo(self: *ToggleHistory, act: ToggleAction) void {
        pushTo(&self.undo_buf, &self.undo_len, act);
    }

    pub fn popUndo(self: *ToggleHistory) ?ToggleAction {
        if (self.undo_len == 0) return null;
        self.undo_len -= 1;
        return self.undo_buf[self.undo_len];
    }

    pub fn pushRedo(self: *ToggleHistory, act: ToggleAction) void {
        pushTo(&self.redo_buf, &self.redo_len, act);
    }

    pub fn popRedo(self: *ToggleHistory) ?ToggleAction {
        if (self.redo_len == 0) return null;
        self.redo_len -= 1;
        return self.redo_buf[self.redo_len];
    }

    fn pushTo(buf: *[256]ToggleAction, len: *usize, act: ToggleAction) void {
        if (len.* < buf.len) {
            buf[len.*] = act;
            len.* += 1;
        } else {
            std.mem.copyForwards(ToggleAction, buf[0 .. buf.len - 1], buf[1..]);
            buf[buf.len - 1] = act;
        }
    }
};

test "patchSlice preserves UTF-8 BOM and CRLF and guards against mismatches" {
    var buf = "\xEF\xBB\xBF# Título 🎉\r\n\r\n- [ ] task A\r\n- [X] task B\r\n".*;
    const off_a: u32 = @intCast(std.mem.indexOf(u8, &buf, "[ ]").? + 1);
    const off_b: u32 = @intCast(std.mem.indexOf(u8, &buf, "[X]").? + 1);

    // Toggle unchecked -> checked
    const r1 = patchSlice(&buf, off_a, false, null);
    try std.testing.expectEqual(@as(u8, ' '), r1.ok.old_byte);
    try std.testing.expectEqual(@as(u8, 'x'), r1.ok.new_byte);
    try std.testing.expectEqualStrings("\xEF\xBB\xBF# Título 🎉\r\n\r\n- [x] task A\r\n- [X] task B\r\n", &buf);

    // Toggle uppercase [X] -> [ ], then restore original 'X'
    const r2 = patchSlice(&buf, off_b, true, null);
    try std.testing.expectEqual(@as(u8, 'X'), r2.ok.old_byte);
    try std.testing.expectEqual(@as(u8, ' '), r2.ok.new_byte);
    const r3 = patchSlice(&buf, off_b, false, r2.ok.old_byte);
    try std.testing.expectEqual(@as(u8, 'X'), r3.ok.new_byte);
    try std.testing.expectEqualStrings("\xEF\xBB\xBF# Título 🎉\r\n\r\n- [x] task A\r\n- [X] task B\r\n", &buf);

    // Guards against mismatched state, shifted offset, or invalid offset
    try std.testing.expectEqual(VerifyResult.mismatch, patchSlice(&buf, off_a, false, null));
    try std.testing.expectEqual(VerifyResult.mismatch, patchSlice(&buf, off_a + 1, false, null));
    try std.testing.expectEqual(VerifyResult.invalid_offset, patchSlice(&buf, 0, false, null));
    try std.testing.expectEqual(VerifyResult.invalid_offset, patchSlice(&buf, @intCast(buf.len - 1), false, null));
}

test "ToggleHistory undo, redo, clear, and bounded capacity" {
    var h: ToggleHistory = .{};
    try std.testing.expect(!h.canUndo() and !h.canRedo());

    h.record(.{ .block = 1, .mark_offset = 10, .old_byte = ' ', .new_byte = 'x' });
    h.record(.{ .block = 2, .mark_offset = 24, .old_byte = 'X', .new_byte = ' ' });
    try std.testing.expect(h.canUndo());
    try std.testing.expect(!h.canRedo());

    const a2 = h.popUndo().?;
    try std.testing.expectEqual(@as(usize, 2), a2.block);
    h.pushRedo(a2);
    try std.testing.expect(h.canRedo());

    // Recording a new toggle clears redo history.
    h.record(.{ .block = 3, .mark_offset = 40, .old_byte = ' ', .new_byte = 'x' });
    try std.testing.expect(!h.canRedo());

    // Overflow keeps the most recent 256 actions.
    h.clear();
    for (0..270) |i| {
        h.record(.{ .block = i, .mark_offset = @intCast(i + 5), .old_byte = ' ', .new_byte = 'x' });
    }
    try std.testing.expectEqual(@as(usize, 256), h.undo_len);
    const top = h.popUndo().?;
    try std.testing.expectEqual(@as(usize, 269), top.block);
}

fn writeTestFile(path: [:0]const u16, bytes: []const u8) !void {
    const h = w.CreateFileW(path, w.GENERIC_WRITE, 0, null, w.CREATE_ALWAYS, w.FILE_ATTRIBUTE_NORMAL, null);
    if (h == w.INVALID_HANDLE_VALUE) return error.UnexpectedError;
    defer _ = w.CloseHandle(h);
    var written: u32 = 0;
    if (w.WriteFile(h, bytes.ptr, @intCast(bytes.len), &written, null) == 0 or written != bytes.len) {
        return error.UnexpectedError;
    }
}

fn readTestFile(path: [:0]const u16, buf: []u8) ![]const u8 {
    const h = w.CreateFileW(path, w.GENERIC_READ, w.FILE_SHARE_READ | w.FILE_SHARE_WRITE, null, w.OPEN_EXISTING, 0, null);
    if (h == w.INVALID_HANDLE_VALUE) return error.UnexpectedError;
    defer _ = w.CloseHandle(h);
    var got: u32 = 0;
    if (w.ReadFile(h, buf.ptr, @intCast(buf.len), &got, null) == 0) return error.UnexpectedError;
    return buf[0..got];
}

test "patchCheckboxByte patches disk file, detects external changes, and refuses read-only files" {
    var tmp_dir: [w.MAX_PATH_W]u16 = undefined;
    const tlen = w.GetTempPathW(tmp_dir.len, &tmp_dir);
    try std.testing.expect(tlen > 0 and tlen < tmp_dir.len - 64);

    var name_buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "rubrikator-task-test-{d}.md", .{w.GetTickCount64()});
    var path: [w.MAX_PATH_W]u16 = undefined;
    @memcpy(path[0..tlen], tmp_dir[0..tlen]);
    for (name, 0..) |c, i| path[tlen + i] = c;
    path[tlen + name.len] = 0;
    const pathz = path[0 .. tlen + name.len :0];
    defer {
        _ = w.SetFileAttributesW(pathz, w.FILE_ATTRIBUTE_NORMAL);
        _ = w.DeleteFileW(pathz);
    }

    const path_u8 = try util.wideToUtf8Alloc(std.testing.allocator, pathz);
    defer std.testing.allocator.free(path_u8);

    const initial = "\xEF\xBB\xBF- [ ] First\r\n- [X] Second\r\n";
    try writeTestFile(pathz, initial);
    const off1: u32 = @intCast(std.mem.indexOf(u8, initial, "[ ]").? + 1);
    const off2: u32 = @intCast(std.mem.indexOf(u8, initial, "[X]").? + 1);

    const st0 = readFileStats(path_u8).?;
    try std.testing.expectEqual(@as(u64, initial.len), st0.size);

    // 1. Single-byte patch on disk preserves BOM and CRLF.
    const o1 = patchCheckboxByte(path_u8, st0.size, st0.mtime, off1, false, null);
    try std.testing.expect(o1 == .ok);
    try std.testing.expectEqual(@as(u8, ' '), o1.ok.old_byte);
    try std.testing.expectEqual(@as(u8, 'x'), o1.ok.new_byte);
    var rbuf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("\xEF\xBB\xBF- [x] First\r\n- [X] Second\r\n", try readTestFile(pathz, &rbuf));
    try std.testing.expectEqual(o1.ok.new_mtime, readFileStats(path_u8).?.mtime);

    // 2. Patch using stale mtime or wrong expected state is rejected cleanly.
    const stale = patchCheckboxByte(path_u8, st0.size, st0.mtime ^ 1, off2, true, null);
    try std.testing.expect(stale == .changed_on_disk);
    try std.testing.expectEqualStrings("\xEF\xBB\xBF- [x] First\r\n- [X] Second\r\n", try readTestFile(pathz, &rbuf));

    // 3. Read-only file refuses write without modifying file.
    try std.testing.expect(w.SetFileAttributesW(pathz, w.FILE_ATTRIBUTE_READONLY) != 0);
    const ro = patchCheckboxByte(path_u8, st0.size, o1.ok.new_mtime, off2, true, null);
    try std.testing.expect(ro == .read_only);
    try std.testing.expectEqualStrings("\xEF\xBB\xBF- [x] First\r\n- [X] Second\r\n", try readTestFile(pathz, &rbuf));

    // 4. External content modification is caught even if size happens to match.
    try std.testing.expect(w.SetFileAttributesW(pathz, w.FILE_ATTRIBUTE_NORMAL) != 0);
    try writeTestFile(pathz, "\xEF\xBB\xBF- [ ] First\r\n- [ ] Second\r\n");
    const ext = patchCheckboxByte(path_u8, st0.size, o1.ok.new_mtime, off2, true, null);
    try std.testing.expect(ext == .changed_on_disk);
}
