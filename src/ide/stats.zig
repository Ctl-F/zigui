//! Numbers for the Performance panel: heap use counted at the allocator, frame times, and the
//! process's resident memory. IDE-level code with no UI in it.
//!
//!     var counting = CountingAllocator.init(init.gpa);
//!     const gpa = counting.allocator();            // hand this to everything
//!     var frames: FrameStats = .{};
//!     // each loop iteration that drew a frame:
//!     frames.record(work_ns);                      // time spent updating + drawing, not waiting
//!     const rss = residentBytes(io);          // null where the OS has no cheap answer
//!
//! The counting allocator wraps another one and adds relaxed atomic counters (other threads
//! allocate too); it never changes what the wrapped allocator does.

const std = @import("std");
const builtin = @import("builtin");

pub const CountingAllocator = struct {
    child: std.mem.Allocator,
    /// Bytes currently allocated through this allocator.
    live: std.atomic.Value(usize) = .init(0),
    /// The most `live` has been.
    peak: std.atomic.Value(usize) = .init(0),
    /// Successful allocations so far (not frees).
    allocs: std.atomic.Value(u64) = .init(0),

    pub fn init(child: std.mem.Allocator) CountingAllocator {
        return .{ .child = child };
    }

    pub fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn grow(self: *CountingAllocator, n: usize) void {
        const now = self.live.fetchAdd(n, .monotonic) + n;
        _ = self.peak.fetchMax(now, .monotonic);
    }

    fn change(self: *CountingAllocator, old: usize, new: usize) void {
        if (new >= old) self.grow(new - old) else _ = self.live.fetchSub(old - new, .monotonic);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const p = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.grow(len);
        _ = self.allocs.fetchAdd(1, .monotonic);
        return p;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.change(memory.len, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const p = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.change(memory.len, new_len);
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
        _ = self.live.fetchSub(memory.len, .monotonic);
    }
};

/// How long the last frames took (update + layout + paint + present, not the wait for events).
pub const FrameStats = struct {
    pub const window = 120;

    ring: [window]u64 = @splat(0),
    /// Frames recorded so far (the ring holds the last `window`).
    frames: u64 = 0,
    /// Nanoseconds spent in all recorded frames.
    busy_ns: u64 = 0,
    worst_ns: u64 = 0,

    pub fn record(self: *FrameStats, work_ns: u64) void {
        self.ring[@intCast(self.frames % window)] = work_ns;
        self.frames += 1;
        self.busy_ns +%= work_ns;
        self.worst_ns = @max(self.worst_ns, work_ns);
    }

    pub const Summary = struct { count: usize = 0, last_ns: u64 = 0, avg_ns: u64 = 0, p95_ns: u64 = 0, max_ns: u64 = 0 };

    /// Over the last `window` frames.
    pub fn summary(self: *const FrameStats) Summary {
        const n: usize = @intCast(@min(self.frames, window));
        if (n == 0) return .{};
        var sorted: [window]u64 = undefined;
        @memcpy(sorted[0..n], self.ring[0..n]);
        std.mem.sort(u64, sorted[0..n], {}, std.sort.asc(u64));
        var sum: u64 = 0;
        for (sorted[0..n]) |v| sum += v;
        const last = self.ring[@intCast((self.frames - 1) % window)];
        return .{ .count = n, .last_ns = last, .avg_ns = sum / n, .p95_ns = sorted[@min(n - 1, n * 95 / 100)], .max_ns = sorted[n - 1] };
    }
};

/// The process's resident set size in bytes: Linux only (`/proc/self/statm`), else null.
pub fn residentBytes(io: std.Io) ?usize {
    if (builtin.os.tag != .linux) return null;
    // procfs files report size 0, so a whole-file read sees nothing: read at offset 0.
    var f = std.Io.Dir.cwd().openFile(io, "/proc/self/statm", .{}) catch return null;
    defer f.close(io);
    var buf: [128]u8 = undefined;
    const n = f.readPositional(io, &.{&buf}, 0) catch return null;
    const text = buf[0..n];
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    _ = it.next() orelse return null; // total program size
    const pages = std.fmt.parseInt(usize, std.mem.trim(u8, it.next() orelse return null, " \n"), 10) catch return null;
    return pages * std.heap.pageSize();
}

/// "1.5 MB", "812 B": for the panel.
pub fn fmtBytes(buf: []u8, n: usize) []const u8 {
    const f: f64 = @floatFromInt(n);
    return (if (n >= 1 << 30)
        std.fmt.bufPrint(buf, "{d:.2} GB", .{f / (1 << 30)})
    else if (n >= 1 << 20)
        std.fmt.bufPrint(buf, "{d:.1} MB", .{f / (1 << 20)})
    else if (n >= 1 << 10)
        std.fmt.bufPrint(buf, "{d:.1} KB", .{f / (1 << 10)})
    else
        std.fmt.bufPrint(buf, "{d} B", .{n})) catch "?";
}

const testing = std.testing;

test "the counting allocator tracks live bytes, peak and allocations, also through resize and free" {
    var c = CountingAllocator.init(testing.allocator);
    const a = c.allocator();
    const x = try a.alloc(u8, 100);
    const y = try a.alloc(u8, 50);
    try testing.expectEqual(@as(usize, 150), c.live.load(.monotonic));
    a.free(x);
    try testing.expectEqual(@as(usize, 50), c.live.load(.monotonic));
    try testing.expectEqual(@as(usize, 150), c.peak.load(.monotonic));
    try testing.expectEqual(@as(u64, 2), c.allocs.load(.monotonic));
    var list: std.ArrayListUnmanaged(u32) = .empty;
    try list.appendNTimes(a, 1, 1000);
    try testing.expect(c.live.load(.monotonic) >= 50 + 4000);
    list.deinit(a);
    a.free(y);
    try testing.expectEqual(@as(usize, 0), c.live.load(.monotonic));
}

test "frame statistics: average, 95th percentile and maximum of the last frames" {
    var f: FrameStats = .{};
    try testing.expectEqual(@as(usize, 0), f.summary().count);
    for (1..101) |i| f.record(i * 1000);
    const s = f.summary();
    try testing.expectEqual(@as(usize, 100), s.count);
    try testing.expectEqual(@as(u64, 100_000), s.last_ns);
    try testing.expectEqual(@as(u64, 100_000), s.max_ns);
    try testing.expectEqual(@as(u64, 50_500), s.avg_ns);
    try testing.expect(s.p95_ns >= 95_000 and s.p95_ns <= 96_000);
    // The ring forgets old frames.
    for (0..200) |_| f.record(5000);
    try testing.expectEqual(@as(u64, 5000), f.summary().max_ns);
    try testing.expectEqual(@as(u64, 100_000), f.worst_ns);
}

test "fmtBytes picks a unit" {
    var b: [32]u8 = undefined;
    try testing.expectEqualStrings("812 B", fmtBytes(&b, 812));
    try testing.expectEqualStrings("1.5 KB", fmtBytes(&b, 1536));
    try testing.expectEqualStrings("2.0 MB", fmtBytes(&b, 2 << 20));
}

test "resident memory is reported on Linux" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const n = residentBytes(testing.io) orelse return error.TestUnexpectedResult;
    try testing.expect(n > 100_000);
}
