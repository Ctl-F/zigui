//! Where the query runner gets its module graph: the arguments `zig build-obj` needs to analyze a
//! file inside its project (dependencies, target, options). A project with a `build.zig` is asked
//! once (`ZCT_DRYRUN=1 zigct build --verbose` prints every compile command without running them;
//! `comptime_graph.parse` reads it) and the answer is kept on disk next to the debugger's, keyed by
//! the build files, so the debugger and the analysis share it. A project without one analyzes
//! each file on its own. UI thread only; `ensure` and `poll` are called from the loop.
//!
//!     var src = GraphSource.init(gpa, io, .{ .project_root = root, .zigct = ct, .zig_lib_dir = lib, .home = home });
//!     src.ensure(now_ms);                 // starts reading the build when needed
//!     if (src.poll(now_ms)) ...;          // true once when it became ready (or failed)
//!     svc_cfg.args = src.provider();      // `comptime_service.Config.args`
//!
//! The query runner asks the provider for a file; it answers null until the graph is ready, and for
//! files that no artifact's root module holds (see `comptime_graph.queryArgs`).

const std = @import("std");
const builtin = @import("builtin");
const comptime_graph = @import("comptime_graph.zig");
const service = @import("comptime_service.zig");
const process = @import("../platform/process.zig");

pub const State = enum { unloaded, loading, ready, failed };

pub const Options = struct {
    project_root: []const u8,
    zigct: []const u8,
    zig_lib_dir: []const u8,
    home: []const u8,
    wake: ?*const fn () void = null,
};

/// Where the graph of the current build files is kept: the debugger uses the same file.
pub fn graphCachePath(gpa: std.mem.Allocator, io: std.Io, project_root: []const u8, zigct: []const u8, home: []const u8) ?[]u8 {
    var h = std.hash.Wyhash.init(0);
    h.update(project_root);
    var dir = std.Io.Dir.cwd().openDir(io, project_root, .{}) catch return null;
    defer dir.close(io);
    for ([_][]const u8{ "build.zig", "build.zig.zon" }) |f| {
        const bytes = dir.readFileAlloc(io, f, gpa, .limited(4 * 1024 * 1024)) catch continue;
        defer gpa.free(bytes);
        h.update(f);
        h.update(bytes);
    }
    h.update(zigct);
    return std.fmt.allocPrint(gpa, "{s}/.cache/zigui-ide/zigct/graph/{x}.txt", .{ home, h.final() }) catch null;
}

pub const GraphSource = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    opts: Options,
    state: State = .unloaded,
    arena: std.heap.ArenaAllocator,
    /// Empty for a project without a build (files are analyzed on their own).
    compiles: []const comptime_graph.Compile = &.{},
    runner: ?*process.Runner = null,
    text: std.ArrayListUnmanaged(u8) = .empty,
    started_ms: u64 = 0,
    last_data_ms: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, opts: Options) GraphSource {
        return .{ .gpa = gpa, .io = io, .opts = opts, .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn deinit(self: *GraphSource) void {
        self.cancel();
        self.arena.deinit();
    }

    fn cancel(self: *GraphSource) void {
        if (self.runner) |r| r.destroy();
        self.runner = null;
        self.text.deinit(self.gpa);
        self.text = .empty;
    }

    fn hasBuild(self: *const GraphSource) bool {
        if (builtin.os.tag == .windows) return false;
        var dir = std.Io.Dir.cwd().openDir(self.io, self.opts.project_root, .{}) catch return false;
        defer dir.close(self.io);
        _ = dir.statFile(self.io, "build.zig", .{}) catch return false;
        return true;
    }

    /// The build files changed: read the graph again at the next `ensure`.
    pub fn invalidate(self: *GraphSource) void {
        self.cancel();
        self.state = .unloaded;
    }

    /// Make the graph available: from the cache at once, else by reading the build (asynchronous).
    pub fn ensure(self: *GraphSource, now_ms: u64) void {
        if (self.state != .unloaded) return;
        if (!self.hasBuild()) {
            self.state = .ready;
            return;
        }
        if (graphCachePath(self.gpa, self.io, self.opts.project_root, self.opts.zigct, self.opts.home)) |path| {
            defer self.gpa.free(path);
            if (std.Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(1 << 20))) |text| {
                defer self.gpa.free(text);
                if (self.adopt(text)) return;
            } else |_| {}
        }
        const lib_env = std.fmt.allocPrint(self.gpa, "ZIG_LIB_DIR={s}", .{self.opts.zig_lib_dir}) catch return self.fail();
        defer self.gpa.free(lib_env);
        const cache = std.fmt.allocPrint(self.gpa, "{s}/.cache/zigui-ide/zigct/graph-cache", .{self.opts.home}) catch return self.fail();
        defer self.gpa.free(cache);
        self.runner = process.Runner.start(self.gpa, self.io, .{
            .argv = &.{ "env", "ZCT_DRYRUN=1", lib_env, self.opts.zigct, "build", "--color", "off", "--verbose", "--cache-dir", cache },
            .cwd = self.opts.project_root,
            .stdin = true,
            .wake = self.opts.wake,
        }) catch return self.fail();
        self.started_ms = now_ms;
        self.last_data_ms = now_ms;
        self.state = .loading;
    }

    fn fail(self: *GraphSource) void {
        self.cancel();
        self.state = .failed;
    }

    /// Parse `text` (the build's output) into the arena. False when it reports no compile step.
    fn adopt(self: *GraphSource, text: []const u8) bool {
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();
        const clean = comptime_graph.stripAnsi(a, text) catch return false;
        const found = comptime_graph.parse(a, clean) catch return false;
        if (found.len == 0) return false;
        self.compiles = found;
        self.state = .ready;
        return true;
    }

    /// Read what the build printed. The dry run does not exit by itself while it prints: it counts
    /// as finished after 1.5 s of silence (as the debugger does) or when the process ends.
    /// True once, when the graph became ready or the attempt failed.
    pub fn poll(self: *GraphSource, now_ms: u64) bool {
        const r = self.runner orelse return false;
        var batch: std.ArrayListUnmanaged(process.Event) = .empty;
        defer batch.deinit(self.gpa);
        r.drain(&batch);
        var exited = false;
        for (batch.items) |*e| {
            switch (e.*) {
                .chunk => |c| {
                    self.text.appendSlice(self.gpa, c.bytes) catch {};
                    self.last_data_ms = now_ms;
                },
                .exited => exited = true,
            }
            e.deinit(self.gpa);
        }
        const quiet = now_ms -% self.last_data_ms > 1500;
        const long = now_ms -% self.started_ms > 300_000;
        if (!exited and !quiet and !long) return false;
        const text = self.gpa.dupe(u8, self.text.items) catch {
            self.fail();
            return true;
        };
        defer self.gpa.free(text);
        const ok = self.adopt(text);
        if (!ok and !exited and !long) return false; // still configuring
        self.cancel();
        if (!ok) {
            self.state = .failed;
            return true;
        }
        if (graphCachePath(self.gpa, self.io, self.opts.project_root, self.opts.zigct, self.opts.home)) |path| {
            defer self.gpa.free(path);
            if (std.fs.path.dirname(path)) |d| std.Io.Dir.cwd().createDirPath(self.io, d) catch {};
            std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = text }) catch {};
        }
        return true;
    }

    /// The arguments for analyzing `file`, allocated from `arena` (null: not ready, or not in the build).
    pub fn args(self: *GraphSource, arena: std.mem.Allocator, file: []const u8) ?[]const []const u8 {
        if (self.state != .ready) return null;
        if (self.compiles.len == 0) {
            const out = arena.alloc([]const u8, 3) catch return null;
            out[0] = arena.dupe(u8, file) catch return null;
            out[1] = "--zig-lib-dir";
            out[2] = arena.dupe(u8, self.opts.zig_lib_dir) catch return null;
            return out;
        }
        return (comptime_graph.queryArgs(arena, self.compiles, self.opts.project_root, file, self.opts.zig_lib_dir) catch return null);
    }

    pub fn provider(self: *GraphSource) service.ArgsProvider {
        return service.ArgsProvider.bind(self, args);
    }
};

const testing = std.testing;

test "a project without a build analyzes each file on its own" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(testing.io, testing.allocator);
    defer testing.allocator.free(cwd);
    const root = try std.fmt.allocPrint(testing.allocator, "{s}/.zig-cache/tmp/{s}", .{ cwd, tmp.sub_path });
    defer testing.allocator.free(root);
    var src = GraphSource.init(testing.allocator, testing.io, .{ .project_root = root, .zigct = "/nonexistent/zigct", .zig_lib_dir = "/lib", .home = "/nonexistent" });
    defer src.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expect(src.args(arena.allocator(), "/p/a.zig") == null); // not asked yet
    src.ensure(0);
    try testing.expectEqual(State.ready, src.state);
    const a = src.args(arena.allocator(), "/p/a.zig").?;
    try testing.expectEqual(@as(usize, 3), a.len);
    try testing.expectEqualStrings("/p/a.zig", a[0]);
    try testing.expectEqualStrings("/lib", a[2]);
}

test "the graph cache path depends on the build files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(testing.io, testing.allocator);
    defer testing.allocator.free(cwd);
    const root = try std.fmt.allocPrint(testing.allocator, "{s}/.zig-cache/tmp/{s}", .{ cwd, tmp.sub_path });
    defer testing.allocator.free(root);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.zig", .data = "// one" });
    const p1 = graphCachePath(testing.allocator, testing.io, root, "ct", "/h").?;
    defer testing.allocator.free(p1);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.zig", .data = "// two" });
    const p2 = graphCachePath(testing.allocator, testing.io, root, "ct", "/h").?;
    defer testing.allocator.free(p2);
    try testing.expect(!std.mem.eql(u8, p1, p2));
}

test "end to end: a project with a build.zig, its graph read by zigct, a declaration answered" {
    const gpa = testing.allocator;
    var env = try testing.environ.createMap(gpa);
    defer env.deinit();
    const zigct = @import("dap/zigct.zig");
    const ct = zigct.find(gpa, testing.io, &env) orelse return error.SkipZigTest;
    defer gpa.free(ct);
    const home = env.get("HOME") orelse return error.SkipZigTest;
    const lib = try std.fmt.allocPrint(gpa, "{s}/.zvm/{s}/lib", .{ home, zigct.version });
    defer gpa.free(lib);
    std.Io.Dir.cwd().access(testing.io, lib, .{}) catch return error.SkipZigTest;
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.zig", .data =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const exe = b.addExecutable(.{
        \\        .name = "t",
        \\        .root_module = b.createModule(.{
        \\            .root_source_file = b.path("src/main.zig"),
        \\            .target = b.standardTargetOptions(.{}),
        \\        }),
        \\    });
        \\    b.installArtifact(exe);
        \\}
    });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/main.zig", .data =
        \\const std = @import("std");
        \\const util = @import("util.zig");
        \\pub fn main() void { _ = util.Pair32; }
    });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/util.zig", .data =
        \\fn Pair(comptime T: type) type { return struct { a: T, b: u8 = 1 }; }
        \\pub const Pair32 = Pair(u32);
    });
    const cwd = try std.process.currentPathAlloc(testing.io, gpa);
    defer gpa.free(cwd);
    const root = try std.fmt.allocPrint(gpa, "{s}/.zig-cache/tmp/{s}", .{ cwd, tmp.sub_path });
    defer gpa.free(root);
    const fake_home = try std.fmt.allocPrint(gpa, "{s}/fake-home", .{root});
    defer gpa.free(fake_home);

    var graph = GraphSource.init(gpa, testing.io, .{ .project_root = root, .zigct = ct, .zig_lib_dir = lib, .home = fake_home });
    defer graph.deinit();
    graph.ensure(0);
    try testing.expectEqual(State.loading, graph.state);
    var now: u64 = 0;
    while (graph.state == .loading and now < 240_000) : (now += 20) {
        _ = graph.poll(now);
        std.Io.sleep(testing.io, .fromMilliseconds(20), .awake) catch {};
    }
    try testing.expectEqual(State.ready, graph.state);

    const cache = try std.fmt.allocPrint(gpa, "{s}/qcache", .{root});
    defer gpa.free(cache);
    var svc = service.Service.init(gpa, testing.io, .{ .zigct = ct, .cache_dir = cache, .project_root = root, .args = graph.provider(), .timeout_ms = 240_000 });
    defer svc.deinit();
    svc.setTrusted(true);
    const util_path = try std.fmt.allocPrint(gpa, "{s}/src/util.zig", .{root});
    defer gpa.free(util_path);
    const src = try std.Io.Dir.cwd().readFileAllocOptions(testing.io, util_path, gpa, .limited(1 << 20), .of(u8), 0);
    defer gpa.free(src);
    try testing.expectEqual(service.RequestResult.started, try svc.request(util_path, src));
    var n: u32 = 0;
    while (svc.busy() and n < 100_000) : (n += 1) {
        _ = svc.poll();
        std.Io.sleep(testing.io, .fromMilliseconds(10), .awake) catch {};
    }
    const hit = svc.lookup(util_path, "Pair32") orelse return error.TestUnexpectedResult;
    try testing.expect(hit.fresh);
    try testing.expectEqual(@as(u64, 8), hit.entry.fact.size);
    try testing.expectEqual(@as(usize, 2), hit.entry.fact.fields.len);
}
