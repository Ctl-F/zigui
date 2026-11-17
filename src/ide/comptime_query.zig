//! The query runner: one zigct process, one batch of probes, answers as cache entries.
//! No UI and no store in here; `run` blocks (a worker thread calls it) and hands back one result
//! per expression, in order. The caller decides the module graph (`args`), whether the project
//! is trusted (`comptime_trust`) and what to do with the entries (`comptime_facts.Store`).
//!
//!     const r = try run(gpa, io, .{ .zigct = ct, .cwd = root, .args = graph_args, .cache_dir = dir,
//!         .file = "/abs/a.zig", .exprs = &.{ "Pair(u32)", "table" }, .hasher = &hasher });
//!     defer r.deinit(gpa);
//!     for (r.answers) |a| if (a) |entry| try store.put(key, entry);   // take it out of `answers`
//!
//! **Failure.** An expression that did not compile in zigct's front end (an undeclared name) gets
//! no answer (`null`; the text is in `stderr`). A compile error inside the expression is an answer
//! of kind `.failed`. A run that goes over `timeout_ms`, is cancelled, or whose process dies
//! returns what it had (`outcome` says why); the answers that arrived are still good.
//!
//! **Not done here:** a memory limit for the process (the OS limits that matter for a compiler
//! are address space, which a compiler maps freely; measure RSS first, see
//! NOTES/comptime-analysis-spike.md) and the unsaved-buffer overlay.

const std = @import("std");
const client_mod = @import("dap/client.zig");
const process = @import("../platform/process.zig");
const pty_common = @import("../platform/pty_common.zig");
const facts = @import("comptime_facts.zig");

pub const Request = struct {
    /// Path of the zigct binary.
    zigct: []const u8,
    cwd: []const u8,
    /// `zigArgs` of the launch: root file, module graph (`--dep`, `-M`), `--zig-lib-dir`.
    args: []const []const u8,
    /// A cache directory of the query mode alone (never the debugger's: its ZIR has extra markers).
    cache_dir: []const u8,
    /// The file the expressions are written in (absolute); it must be part of `args`' module graph.
    file: []const u8,
    exprs: []const []const u8,
    /// 0 = no limit.
    timeout_ms: u64 = 0,
    /// Another thread may set it: the run stops at the next step.
    cancel: ?*const std.atomic.Value(bool) = null,
    hasher: *facts.FileHasher,
};

pub const Outcome = enum { done, timeout, cancelled, died };

pub const Result = struct {
    /// One per expression; null = no answer. Owned: take what you keep and set the slot to null.
    answers: []?*facts.Entry,
    outcome: Outcome,
    elapsed_ms: u64,
    /// What the compiler wrote to stderr (the reason of a missing answer).
    stderr: []u8,

    pub fn deinit(self: *Result, gpa: std.mem.Allocator) void {
        for (self.answers) |a| if (a) |e| e.deinit();
        gpa.free(self.answers);
        gpa.free(self.stderr);
    }
};

const Run = struct {
    gpa: std.mem.Allocator,
    client: *client_mod.Client,
    runner: *process.Runner,
    /// The JSON text of the fact and deps events, by probe number (1-based, slot 0 unused).
    facts_json: []?[]u8,
    deps_json: []?[]u8,
    terminated: bool = false,
    exited: bool = false,
    answer_seen: bool = false,
    answer_ok: bool = true,
    stderr: std.ArrayListUnmanaged(u8) = .empty,

    fn write(ctx: ?*anyopaque, bytes: []const u8) void {
        const self: *Run = @ptrCast(@alignCast(ctx.?));
        self.runner.writeStdin(bytes) catch {};
    }

    fn onEvent(self: *Run, name: []const u8, body: std.json.Value) void {
        if (std.mem.eql(u8, name, "terminated")) {
            self.terminated = true;
            return;
        }
        const is_fact = std.mem.eql(u8, name, "zigct/fact");
        if (!is_fact and !std.mem.eql(u8, name, "zigct/deps")) return;
        if (body != .object) return;
        const n = client_mod.intOf(body.object.get("probe")) orelse return;
        const slots = if (is_fact) self.facts_json else self.deps_json;
        if (n < 1 or n >= slots.len) return;
        const text = std.json.Stringify.valueAlloc(self.gpa, body, .{}) catch return;
        const i: usize = @intCast(n);
        if (slots[i]) |old| self.gpa.free(old);
        slots[i] = text;
    }

    fn onResponse(self: *Run, res: *const client_mod.Response) void {
        self.answer_seen = true;
        self.answer_ok = res.ok;
    }
};

fn nowMs(io: std.Io) u64 {
    const ns = std.Io.Clock.awake.now(io).nanoseconds;
    return @intCast(@divTrunc(@max(ns, 0), std.time.ns_per_ms));
}

/// Answer `req.exprs` in one zigct run (see the file comment).
pub fn run(gpa: std.mem.Allocator, io: std.Io, req: Request) !Result {
    const started = nowMs(io);
    const n = req.exprs.len;
    const answers = try gpa.alloc(?*facts.Entry, n);
    errdefer gpa.free(answers);
    @memset(answers, null);
    if (n == 0) return .{ .answers = answers, .outcome = .done, .elapsed_ms = 0, .stderr = try gpa.alloc(u8, 0) };

    const text = try probeInjection(gpa, req.exprs);
    defer gpa.free(text);
    const src = try std.Io.Dir.cwd().readFileAlloc(io, req.file, gpa, .limited(16 << 20));
    defer gpa.free(src);

    var self: Run = .{
        .gpa = gpa,
        .client = undefined,
        .runner = undefined,
        .facts_json = try gpa.alloc(?[]u8, n + 1),
        .deps_json = try gpa.alloc(?[]u8, n + 1),
    };
    @memset(self.facts_json, null);
    @memset(self.deps_json, null);
    defer {
        for (self.facts_json) |t| if (t) |s| gpa.free(s);
        for (self.deps_json) |t| if (t) |s| gpa.free(s);
        gpa.free(self.facts_json);
        gpa.free(self.deps_json);
        self.stderr.deinit(gpa);
    }

    self.client = try client_mod.Client.create(gpa, .{ .ctx = &self, .call = Run.write });
    defer self.client.destroy();
    self.client.on_event = client_mod.EventHook.bind(&self, Run.onEvent);
    self.runner = try process.Runner.start(gpa, io, .{ .argv = &.{ req.zigct, "dap-comptime" }, .cwd = req.cwd, .stdin = true });
    defer self.runner.destroy();

    var outcome: Outcome = .done;
    var batch: std.ArrayListUnmanaged(process.Event) = .empty;
    defer {
        for (batch.items) |*e| e.deinit(gpa);
        batch.deinit(gpa);
    }

    // The handshake, then wait for `terminated`. One loop does both so cancel and timeout apply to all of it.
    const Step = enum { initialize, launch, configure, wait };
    var step: Step = .initialize;
    var pending = false;
    var exit_rounds: u32 = 0;
    while (!self.terminated) {
        if (req.cancel) |c| if (c.load(.acquire)) {
            outcome = .cancelled;
            break;
        };
        if (req.timeout_ms > 0 and nowMs(io) -% started > req.timeout_ms) {
            outcome = .timeout;
            break;
        }
        if (!pending and step != .wait) {
            self.answer_seen = false;
            switch (step) {
                .initialize => _ = try self.client.request("initialize", .{ .adapterID = "zigui-query" }, client_mod.ResponseHook.bind(&self, Run.onResponse)),
                .launch => _ = try self.client.request("launch", .{
                    .zigArgs = req.args,
                    .cacheDir = req.cache_dir,
                    .query = true,
                    .inject = .{ .file = req.file, .text = text, .firstLine = std.mem.count(u8, src, "\n") },
                }, client_mod.ResponseHook.bind(&self, Run.onResponse)),
                .configure => _ = try self.client.request("configurationDone", .{}, client_mod.ResponseHook.bind(&self, Run.onResponse)),
                .wait => unreachable,
            }
            pending = true;
        }
        self.runner.drain(&batch);
        for (batch.items) |*e| {
            switch (e.*) {
                .chunk => |c| switch (c.stream) {
                    .stdout => self.client.receive(c.bytes),
                    .stderr => self.stderr.appendSlice(gpa, c.bytes) catch {},
                },
                .exited => self.exited = true,
            }
            e.deinit(gpa);
        }
        batch.clearRetainingCapacity();
        if (pending and self.answer_seen) {
            pending = false;
            if (!self.answer_ok) {
                outcome = .died;
                break;
            }
            step = switch (step) {
                .initialize => .launch,
                .launch => .configure,
                else => .wait,
            };
        }
        if (self.exited) {
            // The exit can overtake the last stdout chunk (separate threads): a few more rounds.
            exit_rounds += 1;
            if (exit_rounds > 50) {
                if (!self.terminated) outcome = .died;
                break;
            }
        }
        pty_common.sleepMs(2);
    }
    if (outcome == .done and !self.terminated) outcome = .died;

    const hasher = req.hasher;
    for (answers, 1..) |*slot, i| {
        const fact_text = self.facts_json[i] orelse continue;
        var fp = std.json.parseFromSlice(std.json.Value, gpa, fact_text, .{}) catch continue;
        defer fp.deinit();
        var dp: ?std.json.Parsed(std.json.Value) = null;
        defer if (dp) |*d| d.deinit();
        if (self.deps_json[i]) |dt| dp = std.json.parseFromSlice(std.json.Value, gpa, dt, .{}) catch null;
        const entry = facts.Entry.fromEvents(gpa, fp.value, if (dp) |d| d.value else null, hasher) catch continue;
        entry.elapsed_ms = @intCast(@min(nowMs(io) -% started, std.math.maxInt(u32)));
        slot.* = entry;
    }
    const err_text = try gpa.dupe(u8, self.stderr.items);
    return .{ .answers = answers, .outcome = outcome, .elapsed_ms = nowMs(io) -% started, .stderr = err_text };
}

/// The probe functions appended to the file (see `dap/zigct.zig` `probeText`, which this repeats
/// for the IDE's own call so the runner does not reach into a test driver).
pub fn probeInjection(gpa: std.mem.Allocator, exprs: []const []const u8) ![]u8 {
    return @import("dap/zigct.zig").probeText(gpa, exprs);
}

// ---- tests (they need the built zigct, like the transcripts) ----

const testing = std.testing;

fn testSetup(gpa: std.mem.Allocator, env: *std.process.Environ.Map) !struct { ct: []u8, lib: []u8 } {
    const zigct = @import("dap/zigct.zig");
    const ct = zigct.find(gpa, testing.io, env) orelse {
        std.debug.print("zigct is not built: skipping the query runner tests (tools/zigct/build.sh)\n", .{});
        return error.SkipZigTest;
    };
    errdefer gpa.free(ct);
    const home = env.get("HOME") orelse return error.SkipZigTest;
    const lib = try std.fmt.allocPrint(gpa, "{s}/.zvm/{s}/lib", .{ home, zigct.version });
    errdefer gpa.free(lib);
    std.Io.Dir.cwd().access(testing.io, lib, .{}) catch return error.SkipZigTest;
    return .{ .ct = ct, .lib = lib };
}

test "run answers a batch, and an unanswerable expression stays null" {
    const gpa = testing.allocator;
    var env = try testing.environ.createMap(gpa);
    defer env.deinit();
    const s = try testSetup(gpa, &env);
    defer gpa.free(s.ct);
    defer gpa.free(s.lib);
    const cwd = try std.process.currentPathAlloc(testing.io, gpa);
    defer gpa.free(cwd);
    const file = try std.fs.path.join(gpa, &.{ cwd, "test", "ct", "query.zig" });
    defer gpa.free(file);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache = try std.fmt.allocPrint(gpa, "{s}/.zig-cache/tmp/{s}", .{ cwd, tmp.sub_path });
    defer gpa.free(cache);
    var hasher = facts.FileHasher.init(gpa, testing.io);
    defer hasher.deinit();

    var r = try run(gpa, testing.io, .{
        .zigct = s.ct,
        .cwd = cwd,
        .args = &.{ file, "--zig-lib-dir", s.lib },
        .cache_dir = cache,
        .file = file,
        .exprs = &.{ "P", "N", "NoSuchName" },
        .hasher = &hasher,
        .timeout_ms = 120_000,
    });
    defer r.deinit(gpa);
    try testing.expectEqual(Outcome.done, r.outcome);
    try testing.expectEqual(@as(usize, 3), r.answers.len);
    const p = r.answers[0].?;
    try testing.expectEqual(facts.Kind.type, p.fact.kind);
    try testing.expectEqual(@as(u64, 8), p.fact.size);
    try testing.expect(p.files.len > 0);
    try testing.expect(r.answers[1] != null);
    try testing.expect(r.answers[2] == null);
}

test "run stops when cancelled, and with nothing to ask returns at once" {
    const gpa = testing.allocator;
    var env = try testing.environ.createMap(gpa);
    defer env.deinit();
    const s = try testSetup(gpa, &env);
    defer gpa.free(s.ct);
    defer gpa.free(s.lib);
    const cwd = try std.process.currentPathAlloc(testing.io, gpa);
    defer gpa.free(cwd);
    const file = try std.fs.path.join(gpa, &.{ cwd, "test", "ct", "query.zig" });
    defer gpa.free(file);
    var hasher = facts.FileHasher.init(gpa, testing.io);
    defer hasher.deinit();

    var none = try run(gpa, testing.io, .{ .zigct = s.ct, .cwd = cwd, .args = &.{file}, .cache_dir = "/nonexistent", .file = file, .exprs = &.{}, .hasher = &hasher });
    defer none.deinit(gpa);
    try testing.expectEqual(@as(usize, 0), none.answers.len);

    var flag = std.atomic.Value(bool).init(true);
    var r = try run(gpa, testing.io, .{ .zigct = s.ct, .cwd = cwd, .args = &.{ file, "--zig-lib-dir", s.lib }, .cache_dir = "/tmp/zigui-query-cancel-test", .file = file, .exprs = &.{"P"}, .cancel = &flag, .hasher = &hasher });
    defer r.deinit(gpa);
    try testing.expectEqual(Outcome.cancelled, r.outcome);
    try testing.expect(r.answers[0] == null);
}
