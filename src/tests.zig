//! Tests that need no window: run with `zig build test` (the renderer files have test
//! binaries of their own, see build.zig).

test {
    _ = @import("main.zig");
    _ = @import("util.zig");
    _ = @import("contents.zig");
    _ = @import("files.zig");
    _ = @import("search.zig");
    _ = @import("mru.zig");
    _ = @import("recent.zig");
    _ = @import("shell.zig");
    _ = @import("settings.zig");
    _ = @import("expanded.zig");
    _ = @import("mdscan.zig");
}
