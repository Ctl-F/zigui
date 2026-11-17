//! The comptime analysis service: the one object the editor talks to. It owns the fact store,
//! applies the mode and the trust gate, finds the probes of a file, asks zigct for the ones it has
//! no fresh answer for (one background job at a time, via `comptime_query`) and files the answers.
//! UI thread only: every method here is called from the UI loop; the job thread touches nothing
//! but its own copies.
//!
//!     var svc = Service.init(gpa, io, .{ .zigct = ct, .cache_dir = dir, .project_root = root, .args = provider, .wake = sdl.wake });
//!     svc.setMode(settings.comptime_analysis);  svc.setTrusted(trusted);
//!     switch (try svc.request(path, source)) { .started, .queued, .cached => {}, }   // on demand
//!     if (svc.poll()) redraw();                                                        // each loop
//!     if (svc.lookup(path, "Pair32")) |hit| show(hit.entry.fact, hit.fresh);
//!
//! **Gate.** `request` refuses with `error.Off` when the mode is `off` and `error.NotTrusted` when
//! the project is not trusted (the module graph runs `build.zig`: see `comptime_trust`). Nothing is
//! started behind the user's back; `live` mode is the caller's timer calling `request`.
//!
//! **One job.** A request while a job runs cancels it and is remembered (only the latest); it
//! starts when the cancelled job has ended. A job that ends with answers keeps them even when it
//! timed out or was cancelled.

const std = @import("std");
const facts = @import("comptime_facts.zig");
const query = @import("comptime_query.zig");
const probes_mod = @import("comptime_probes.zig");
const settings = @import("settings.zig");

pub const max_probes_per_batch = 64;

/// How the service learns the module graph of a file: the arguments `zig build-obj` gets (root
/// file first, `--dep`/`-M` groups, `--zig-lib-dir`). Null = unavailable (no zigct build yet, the
/// file is not in the build). The result is allocated from `arena`.
pub const ArgsProvider = struct {
    ctx: ?*anyopaque = null,
    args: *const fn (ctx: ?*anyopaque, arena: std.mem.Allocator, file: []const u8) ?[]const []const u8,

    pub fn bind(ctx: anytype, comptime f: anytype) ArgsProvider {
        const Ptr = @TypeOf(ctx);
        return .{ .ctx = @ptrCast(ctx), .args = &struct {
            fn thunk(c: ?*anyopaque, arena: std.mem.Allocator, file: []const u8) ?[]const []const u8 {
                return f(@as(Ptr, @ptrCast(@alignCast(c.?))), arena, file);
            }
        }.thunk };
    }
};

pub const Config = struct {
    zigct: []const u8,
    /// Query runs' own compiler cache.
    cache_dir: []const u8,
    project_root: []const u8,
    args: ArgsProvider,
    wake: ?*const fn () void = null,
    cap_bytes: usize = 2 * 1024 * 1024,
    timeout_ms: u64 = 120_000,
};

pub const RequestResult = enum {
    /// A job was started for the missing answers.
    started,
    /// A job is running: this request replaces any earlier waiting one and starts after it.
    queued,
    /// Every probe of the file already has a fresh answer.
    cached,
    /// The file has nothing to ask about.
    nothing,
};

pub const Status = struct {
    running: bool = false,
    /// Wall time of the last finished job, and why it ended.
    last_ms: u64 = 0,
    last_outcome: ?query.Outcome = null,
    /// Probes of the last job that got no answer.
    last_unanswered: u32 = 0,
    jobs_done: u32 = 0,
};

const Job = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    thread: ?std.Thread = null,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    wake: ?*const fn () void,
    io: std.Io,
    zigct: []const u8,
    cwd: []const u8,
    args: []const []const u8,
    cache_dir: []const u8,
    file: []const u8,
    exprs: []const []const u8,
    timeout_ms: u64,
    env_hash: u64,
    overrides: []const Override,
    result: ?query.Result = null,
    failed: bool = false,

    fn run(self: *Job) void {
        defer {
            self.done.store(true, .release);
            if (self.wake) |w| w();
        }
        var hasher = facts.FileHasher.init(self.gpa, self.io);
        defer hasher.deinit();
        for (self.overrides) |o| hasher.setOverride(o.path, o.hash) catch {};
        self.result = query.run(self.gpa, self.io, .{
            .zigct = self.zigct,
            .cwd = self.cwd,
            .args = self.args,
            .cache_dir = self.cache_dir,
            .file = self.file,
            .exprs = self.exprs,
            .timeout_ms = self.timeout_ms,
            .cancel = &self.cancel,
            .hasher = &hasher,
        }) catch {
            self.failed = true;
            return;
        };
    }
};

/// An unsaved buffer: its content hash replaces the file's on disk when answers are fingerprinted.
pub const Override = struct { path: []const u8, hash: u64 };

const Pending = struct {
    file: []u8,
    exprs: [][]u8,
};

pub const Service = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    cfg: Config,
    mode: settings.ComptimeMode = .on_demand,
    trusted: bool = false,
    store: facts.Store,
    hasher: facts.FileHasher,
    job: ?*Job = null,
    pending: ?Pending = null,
    status: Status = .{},
    /// Bumped when the store changed (answers arrived): a UI can redraw once per change.
    generation: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, cfg: Config) Service {
        return .{ .gpa = gpa, .io = io, .cfg = cfg, .store = facts.Store.init(gpa, cfg.cap_bytes), .hasher = facts.FileHasher.init(gpa, io) };
    }

    pub fn deinit(self: *Service) void {
        if (self.job) |j| {
            j.cancel.store(true, .release);
            _ = self.finish(j, false);
        }
        self.clearPending();
        self.store.deinit();
        self.hasher.deinit();
    }

    pub fn setMode(self: *Service, mode: settings.ComptimeMode) void {
        self.mode = mode;
        if (mode == .off) self.stop();
    }

    pub fn setTrusted(self: *Service, trusted: bool) void {
        self.trusted = trusted;
        if (!trusted) self.stop();
    }

    /// Cancel the running job and forget a waiting request.
    pub fn stop(self: *Service) void {
        self.clearPending();
        if (self.job) |j| j.cancel.store(true, .release);
    }

    fn freePending(gpa: std.mem.Allocator, p: Pending) void {
        gpa.free(p.file);
        for (p.exprs) |e| gpa.free(e);
        gpa.free(p.exprs);
    }

    fn clearPending(self: *Service) void {
        if (self.pending) |p| freePending(self.gpa, p);
        self.pending = null;
    }

    pub fn busy(self: *const Service) bool {
        return self.job != null;
    }

    fn envHash(self: *const Service, args: []const []const u8) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(self.cfg.zigct);
        for (args) |a| {
            h.update(a);
            h.update("\x00");
        }
        return h.final();
    }

    /// The answer for declaration `name` of `file` (absolute), whether fresh or stale. The key
    /// needs the environment of the file, which the provider knows; null when it has no graph.
    pub fn lookup(self: *Service, file: []const u8, name: []const u8) ?facts.Hit {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const args = self.cfg.args.args(self.cfg.args.ctx, arena.allocator(), file) orelse return null;
        const key = facts.makeKey(self.gpa, file, name, self.envHash(args)) catch return null;
        defer self.gpa.free(key);
        return self.store.lookup(key, &self.hasher);
    }

    /// Ask about the probes of `source` (the text of `file`, saved or not) that have no fresh answer.
    pub fn request(self: *Service, file: []const u8, source: [:0]const u8) !RequestResult {
        if (self.mode == .off) return error.Off;
        if (!self.trusted) return error.NotTrusted;
        const list = try probes_mod.find(self.gpa, source);
        defer probes_mod.free(self.gpa, list);
        var missing: std.ArrayListUnmanaged([]const u8) = .empty;
        defer missing.deinit(self.gpa);
        for (list) |p| {
            if (self.lookup(file, p.name)) |hit| if (hit.fresh) continue;
            if (missing.items.len == max_probes_per_batch) break;
            try missing.append(self.gpa, p.name);
        }
        if (list.len == 0) return .nothing;
        if (missing.items.len == 0) return .cached;
        return self.submit(file, missing.items);
    }

    /// Ask about arbitrary expressions written for the scope of `file` (completion asks for the
    /// type of a variable this way), skipping those with a fresh answer.
    pub fn requestExprs(self: *Service, file: []const u8, exprs: []const []const u8) !RequestResult {
        if (self.mode == .off) return error.Off;
        if (!self.trusted) return error.NotTrusted;
        var missing: std.ArrayListUnmanaged([]const u8) = .empty;
        defer missing.deinit(self.gpa);
        for (exprs) |e| {
            if (self.lookup(file, e)) |hit| if (hit.fresh) continue;
            if (missing.items.len == max_probes_per_batch) break;
            try missing.append(self.gpa, e);
        }
        if (exprs.len == 0) return .nothing;
        if (missing.items.len == 0) return .cached;
        return self.submit(file, missing.items);
    }

    /// Start a job for `exprs`, or (a job is running) cancel it and keep these for after it.
    fn submit(self: *Service, file: []const u8, exprs: []const []const u8) !RequestResult {
        if (self.job) |j| {
            j.cancel.store(true, .release);
            self.clearPending();
            const f = try self.gpa.dupe(u8, file);
            errdefer self.gpa.free(f);
            const list = try self.gpa.alloc([]u8, exprs.len);
            var made: usize = 0;
            errdefer {
                for (list[0..made]) |e| self.gpa.free(e);
                self.gpa.free(list);
            }
            for (exprs, list) |e, *slot| {
                slot.* = try self.gpa.dupe(u8, e);
                made += 1;
            }
            self.pending = .{ .file = f, .exprs = list };
            return .queued;
        }
        try self.startJob(file, exprs);
        return .started;
    }

    fn startJob(self: *Service, file: []const u8, exprs: []const []const u8) !void {
        const job = try self.gpa.create(Job);
        errdefer self.gpa.destroy(job);
        job.* = .{
            .gpa = self.gpa,
            .arena = std.heap.ArenaAllocator.init(self.gpa),
            .wake = self.cfg.wake,
            .io = self.io,
            .zigct = undefined,
            .cwd = undefined,
            .args = undefined,
            .cache_dir = undefined,
            .file = undefined,
            .exprs = undefined,
            .timeout_ms = self.cfg.timeout_ms,
            .env_hash = 0,
            .overrides = &.{},
        };
        errdefer job.arena.deinit();
        const a = job.arena.allocator();
        const args = self.cfg.args.args(self.cfg.args.ctx, a, file) orelse return error.NoModuleGraph;
        job.zigct = try a.dupe(u8, self.cfg.zigct);
        job.cwd = try a.dupe(u8, self.cfg.project_root);
        job.cache_dir = try a.dupe(u8, self.cfg.cache_dir);
        job.file = try a.dupe(u8, file);
        job.args = args;
        job.env_hash = self.envHash(args);
        const owned = try a.alloc([]const u8, exprs.len);
        for (exprs, owned) |e, *o| o.* = try a.dupe(u8, e);
        job.exprs = owned;
        job.thread = try std.Thread.spawn(.{}, Job.run, .{job});
        self.job = job;
        self.status.running = true;
    }

    /// Collect a finished job and start a waiting request. True when the store changed.
    pub fn poll(self: *Service) bool {
        const j = self.job orelse return false;
        if (!j.done.load(.acquire)) return false;
        const changed = self.finish(j, true);
        if (self.pending) |p| {
            self.pending = null;
            defer freePending(self.gpa, p);
            _ = self.requestExprs(p.file, p.exprs) catch {};
        }
        return changed;
    }

    fn finish(self: *Service, j: *Job, keep: bool) bool {
        if (j.thread) |t| t.join();
        self.job = null;
        self.status.running = false;
        var changed = false;
        if (j.result) |*r| {
            if (keep) {
                var unanswered: u32 = 0;
                for (r.answers, j.exprs) |*slot, expr| {
                    const entry = slot.* orelse {
                        unanswered += 1;
                        continue;
                    };
                    const key = facts.makeKey(self.gpa, j.file, expr, j.env_hash) catch continue;
                    defer self.gpa.free(key);
                    slot.* = null;
                    self.store.put(key, entry) catch continue;
                    changed = true;
                }
                self.status.last_unanswered = unanswered;
            }
            self.status.last_ms = r.elapsed_ms;
            self.status.last_outcome = r.outcome;
            r.deinit(self.gpa);
        } else {
            self.status.last_outcome = .died;
        }
        self.status.jobs_done += 1;
        j.arena.deinit();
        self.gpa.destroy(j);
        if (changed) self.generation += 1;
        return changed;
    }
};

// ---- tests ----

const testing = std.testing;

const Fixed = struct {
    lib: []const u8,
    fn args(self: *Fixed, arena: std.mem.Allocator, file: []const u8) ?[]const []const u8 {
        const out = arena.alloc([]const u8, 3) catch return null;
        out[0] = arena.dupe(u8, file) catch return null;
        out[1] = "--zig-lib-dir";
        out[2] = arena.dupe(u8, self.lib) catch return null;
        return out;
    }
};

fn waitDone(svc: *Service) void {
    var n: u32 = 0;
    while (svc.busy() and n < 120_000) : (n += 1) {
        if (svc.poll()) {}
        std.Io.sleep(testing.io, .fromMilliseconds(5), .awake) catch {};
    }
}

test "the gate refuses when off or untrusted; a trusted request fills the store and a repeat is cached" {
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

    const cwd = try std.process.currentPathAlloc(testing.io, gpa);
    defer gpa.free(cwd);
    const file = try std.fs.path.join(gpa, &.{ cwd, "test", "ct", "query.zig" });
    defer gpa.free(file);
    const src = try std.Io.Dir.cwd().readFileAllocOptions(testing.io, file, gpa, .limited(1 << 20), .of(u8), 0);
    defer gpa.free(src);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache = try std.fmt.allocPrint(gpa, "{s}/.zig-cache/tmp/{s}", .{ cwd, tmp.sub_path });
    defer gpa.free(cache);

    var fixed: Fixed = .{ .lib = lib };
    var svc = Service.init(gpa, testing.io, .{
        .zigct = ct,
        .cache_dir = cache,
        .project_root = cwd,
        .args = ArgsProvider.bind(&fixed, Fixed.args),
        .timeout_ms = 120_000,
    });
    defer svc.deinit();

    try testing.expectError(error.NotTrusted, svc.request(file, src));
    svc.setTrusted(true);
    svc.setMode(.off);
    try testing.expectError(error.Off, svc.request(file, src));
    svc.setMode(.on_demand);

    try testing.expectEqual(RequestResult.started, try svc.request(file, src));
    try testing.expectEqual(RequestResult.queued, try svc.request(file, src));
    waitDone(&svc);
    // The cancelled first job's answers are dropped; the queued request ran and filled the store.
    try testing.expect(!svc.busy());
    try testing.expect(svc.store.count() > 0);
    const hit = svc.lookup(file, "P") orelse return error.TestUnexpectedResult;
    try testing.expect(hit.fresh);
    try testing.expectEqual(@as(u64, 8), hit.entry.fact.size);
    try testing.expectEqual(RequestResult.cached, try svc.request(file, src));
}
