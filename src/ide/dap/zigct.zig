//! zigct: the comptime debugger. It is a Zig 0.17.0 compiler with a debugger built in
//! (`tools/zigct`), run as `zigct dap-comptime` and spoken to with the Debug Adapter Protocol,
//! so `client.zig` and `session.zig` talk to it like to any adapter. This file finds the
//! binary and has a scripted driver (used by the golden-transcript tests in `test/ct/`).
//!
//! `launch` arguments (all optional but `zigArgs`):
//!     zigArgs    ["root.zig", "--dep", "x", "-Mx=...", ...]   what `zig build-obj` gets
//!     sourceRoot stops only in files below this directory (the standard library is skipped)
//!     cacheDir   the compiler's own cache (never the real one: its ZIR carries extra markers)
//!     stopOnEntry  stop at the first statement in scope
//!     query      true: a run that never pauses (protocol level 2). `inject` adds probe functions to a
//!                file (`probeText`); each one ends with a `zigct/fact` event. See NOTES/comptime-analysis-spike.md.
//!     target     {file, startLine, endLine}: ignore everything until a statement in that range
//!                runs; when the block it is in finishes, the session ends

const std = @import("std");
const client_mod = @import("client.zig");
const process = @import("../../platform/process.zig");
const pty_common = @import("../../platform/pty_common.zig");

const testing = std.testing;

pub const version = "0.17.0";

/// The protocol level of the patch this IDE was built with (`zct_hook.level`). An older zigct
/// answers `initialize` with a lower level (or none): the IDE says to rebuild it.
pub const required_level: u32 = 1;

/// The zigct binary: `ZIGUI_ZIGCT`, else `~/.cache/zigui-ide/zigct/<version>/bin/zigct`. Null when not built.
pub fn find(gpa: std.mem.Allocator, io: std.Io, environ: ?*const std.process.Environ.Map) ?[]u8 {
    const env = environ orelse return null;
    if (env.get("ZIGUI_ZIGCT")) |p| return gpa.dupe(u8, p) catch null;
    const home = env.get("HOME") orelse return null;
    const path = std.fmt.allocPrint(gpa, "{s}/.cache/zigui-ide/zigct/{s}/bin/zigct", .{ home, version }) catch return null;
    std.Io.Dir.cwd().access(io, path, .{}) catch {
        gpa.free(path);
        return null;
    };
    return path;
}

const build_sh = @embedFile("zigct_build_sh");
const patch_0001 = @embedFile("zigct_patch_0001");

/// Write the build script and its patch under `~/.cache/zigui-ide/zigct/tool/` and return the
/// script's path (run it with `sh`): zigct is built from the official source on request.
pub fn installTool(gpa: std.mem.Allocator, io: std.Io, environ: ?*const std.process.Environ.Map) ![]u8 {
    const home = (environ orelse return error.NoHome).get("HOME") orelse return error.NoHome;
    const dir = try std.fmt.allocPrint(gpa, "{s}/.cache/zigui-ide/zigct/tool", .{home});
    defer gpa.free(dir);
    const patches = try std.fmt.allocPrint(gpa, "{s}/patches/{s}", .{ dir, version });
    defer gpa.free(patches);
    try std.Io.Dir.cwd().createDirPath(io, patches);
    const script = try std.fmt.allocPrint(gpa, "{s}/build.sh", .{dir});
    errdefer gpa.free(script);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = script, .data = build_sh });
    const patch_path = try std.fmt.allocPrint(gpa, "{s}/0001-zigct-comptime-debugger.patch", .{patches});
    defer gpa.free(patch_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = patch_path, .data = patch_0001 });
    return script;
}

// ---- the scripted driver ----

pub const Driver = struct {
    gpa: std.mem.Allocator,
    runner: *process.Runner,
    client: *client_mod.Client,
    batch: std.ArrayListUnmanaged(process.Event) = .empty,
    /// The last response body, as JSON text (null while waiting).
    answer: ?[]u8 = null,
    answer_ok: bool = true,
    stopped: bool = false,
    stop_reason: [64]u8 = undefined,
    stop_reason_len: usize = 0,
    stop_text: ?[]u8 = null,
    /// Query mode: base name of the file whose declarations the transcript lists as dependencies.
    query_root: []const u8 = "",
    terminated: bool = false,
    adapter_exited: bool = false,
    exit_rounds: u32 = 0,
    stderr: std.ArrayListUnmanaged(u8) = .empty,
    /// `output` events and type events seen since the transcript last printed them (owned lines).
    news: std.ArrayListUnmanaged([]u8) = .empty,
    /// Type name -> id, from the type events (for `typeinfo`).
    type_ids: std.StringHashMapUnmanaged(i64) = .empty,

    pub fn start(gpa: std.mem.Allocator, io: std.Io, zigct: []const u8, cwd: []const u8) !*Driver {
        const self = try gpa.create(Driver);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .runner = undefined, .client = undefined };
        self.client = try client_mod.Client.create(gpa, .{ .ctx = self, .call = write });
        errdefer self.client.destroy();
        self.client.on_event = client_mod.EventHook.bind(self, onEvent);
        self.runner = try process.Runner.start(gpa, io, .{ .argv = &.{ zigct, "dap-comptime" }, .cwd = cwd, .stdin = true });
        return self;
    }

    pub fn destroy(self: *Driver) void {
        self.runner.destroy();
        for (self.batch.items) |*e| e.deinit(self.gpa);
        self.batch.deinit(self.gpa);
        if (self.answer) |a| self.gpa.free(a);
        if (self.stop_text) |t| self.gpa.free(t);
        self.stderr.deinit(self.gpa);
        for (self.news.items) |n| self.gpa.free(n);
        self.news.deinit(self.gpa);
        var kit = self.type_ids.keyIterator();
        while (kit.next()) |k| self.gpa.free(k.*);
        self.type_ids.deinit(self.gpa);
        self.client.destroy();
        self.gpa.destroy(self);
    }

    fn write(ctx: ?*anyopaque, bytes: []const u8) void {
        const self: *Driver = @ptrCast(@alignCast(ctx.?));
        self.runner.writeStdin(bytes) catch {};
    }

    fn onEvent(self: *Driver, name: []const u8, body: std.json.Value) void {
        if (std.mem.eql(u8, name, "stopped")) {
            self.stopped = true;
            const r = client_mod.strOf(if (body == .object) body.object.get("reason") else null) orelse "";
            self.stop_reason_len = @min(r.len, self.stop_reason.len);
            @memcpy(self.stop_reason[0..self.stop_reason_len], r[0..self.stop_reason_len]);
            if (self.stop_text) |t| self.gpa.free(t);
            const t = client_mod.strOf(if (body == .object) body.object.get("text") else null) orelse "";
            self.stop_text = self.gpa.dupe(u8, t) catch null;
        } else if (std.mem.eql(u8, name, "terminated")) {
            self.terminated = true;
        } else if (std.mem.eql(u8, name, "output")) {
            const t = std.mem.trimEnd(u8, client_mod.strOf(if (body == .object) body.object.get("output") else null) orelse "", "\n");
            const line = std.fmt.allocPrint(self.gpa, "  output: {s}\n", .{t}) catch return;
            self.news.append(self.gpa, line) catch self.gpa.free(line);
        } else if (std.mem.eql(u8, name, "zigct/deps") and body == .object) {
            self.noteDeps(body.object);
        } else if (std.mem.eql(u8, name, "zigct/fact") and body == .object) {
            self.noteFact(body.object);
        } else if (std.mem.eql(u8, name, "zigct/typeEvent") and body == .object) {
            const o = body.object;
            if (client_mod.strOf(o.get("name"))) |tn| if (!self.type_ids.contains(tn)) {
                if (self.gpa.dupe(u8, tn)) |key| {
                    self.type_ids.put(self.gpa, key, client_mod.intOf(o.get("id")) orelse -1) catch self.gpa.free(key);
                } else |_| {}
            };
            const line = std.fmt.allocPrint(self.gpa, "  type {s} {s} {s}", .{
                client_mod.strOf(o.get("phase")) orelse "?",
                client_mod.strOf(o.get("kind")) orelse "?",
                client_mod.strOf(o.get("name")) orelse "?",
            }) catch return;
            const with_fields = if ((client_mod.intOf(o.get("fieldCount")) orelse -1) >= 0)
                std.fmt.allocPrint(self.gpa, "{s} ({d} fields)\n", .{ line, client_mod.intOf(o.get("fieldCount")).? }) catch {
                    self.gpa.free(line);
                    return;
                }
            else
                std.fmt.allocPrint(self.gpa, "{s}\n", .{line}) catch {
                    self.gpa.free(line);
                    return;
                };
            self.gpa.free(line);
            self.news.append(self.gpa, with_fields) catch self.gpa.free(with_fields);
        }
    }

    /// What a probe's evaluation depended on: the named declarations of the probed file, and how many entries elsewhere.
    fn noteDeps(self: *Driver, o: std.json.ObjectMap) void {
        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        defer names.deinit(self.gpa);
        var elsewhere: usize = 0;
        for (client_mod.arrayOf(o.get("deps"))) |dep| {
            if (dep != .object) continue;
            const file = client_mod.strOf(dep.object.get("file")) orelse "";
            const nm = client_mod.strOf(dep.object.get("name")) orelse "";
            const kind = client_mod.strOf(dep.object.get("kind")) orelse "";
            if (std.mem.eql(u8, std.fs.path.basename(file), self.query_root) and nm.len > 0 and std.mem.eql(u8, kind, "src_hash")) {
                names.append(self.gpa, nm) catch return;
            } else elsewhere += 1;
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(self.gpa);
        buf.print(self.gpa, "deps {d}:", .{client_mod.intOf(o.get("probe")) orelse -1}) catch return;
        for (names.items) |n| buf.print(self.gpa, " {s}", .{n}) catch return;
        buf.print(self.gpa, " (+{d} elsewhere)\n", .{elsewhere}) catch return;
        const line = self.gpa.dupe(u8, buf.items) catch return;
        self.news.append(self.gpa, line) catch self.gpa.free(line);
    }

    /// A query-mode fact, as a few readable lines (paths by base name: the golden must not depend on the machine).
    fn noteFact(self: *Driver, o: std.json.ObjectMap) void {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(self.gpa);
        const kind = client_mod.strOf(o.get("kind")) orelse "?";
        buf.print(self.gpa, "fact {d} {s}", .{ client_mod.intOf(o.get("probe")) orelse -1, kind }) catch return;
        if (std.mem.eql(u8, kind, "error")) {
            buf.print(self.gpa, " {s}\n", .{client_mod.strOf(o.get("message")) orelse "?"}) catch return;
        } else if (std.mem.eql(u8, kind, "value")) {
            buf.print(self.gpa, " {s} = {s}\n", .{ client_mod.strOf(o.get("type")) orelse "?", client_mod.strOf(o.get("text")) orelse "?" }) catch return;
        } else if (std.mem.eql(u8, kind, "type")) {
            buf.print(self.gpa, " {s} {s}", .{ client_mod.strOf(o.get("typeKind")) orelse "?", client_mod.strOf(o.get("name")) orelse "?" }) catch return;
            if (o.get("size")) |_| buf.print(self.gpa, " size={d} align={d} layout={s}", .{ client_mod.intOf(o.get("size")) orelse -1, client_mod.intOf(o.get("alignment")) orelse -1, client_mod.strOf(o.get("layout")) orelse "?" }) catch return;
            buf.appendSlice(self.gpa, "\n") catch return;
            for (client_mod.arrayOf(o.get("fields"))) |f| {
                if (f != .object) continue;
                buf.print(self.gpa, "  field {s}: {s}", .{ client_mod.strOf(f.object.get("name")) orelse "?", client_mod.strOf(f.object.get("type")) orelse "" }) catch return;
                const off = client_mod.intOf(f.object.get("offset")) orelse -1;
                if (off >= 0) buf.print(self.gpa, " @{d}", .{off}) catch return;
                if (f.object.get("hasDefault")) |hd| if (hd == .bool and hd.bool) buf.appendSlice(self.gpa, " = default") catch return;
                buf.appendSlice(self.gpa, "\n") catch return;
            }
            // A long declaration list (std containers) is cut in the transcript; the fact has them all.
            const decl_list = client_mod.arrayOf(o.get("pubDecls"));
            var sep: []const u8 = "  pub ";
            for (decl_list[0..@min(decl_list.len, 6)]) |dn| {
                buf.print(self.gpa, "{s}{s}", .{ sep, client_mod.strOf(dn) orelse "?" }) catch return;
                sep = ", ";
            }
            if (decl_list.len > 6) buf.print(self.gpa, " (+{d} more)", .{decl_list.len - 6}) catch return;
            if (decl_list.len > 0) buf.appendSlice(self.gpa, "\n") catch return;
            if (client_mod.strOf(o.get("file"))) |f| buf.print(self.gpa, "  declared {s}:{d}\n", .{ std.fs.path.basename(f), client_mod.intOf(o.get("line")) orelse 0 }) catch return;
        } else buf.appendSlice(self.gpa, "\n") catch return;
        const line = self.gpa.dupe(u8, buf.items) catch return;
        self.news.append(self.gpa, line) catch self.gpa.free(line);
    }

    fn onResponse(self: *Driver, res: *const client_mod.Response) void {
        self.answer_ok = res.ok;
        if (self.answer) |a| self.gpa.free(a);
        self.answer = std.json.Stringify.valueAlloc(self.gpa, res.body, .{}) catch null;
        if (self.answer == null) self.answer = self.gpa.dupe(u8, "null") catch null;
    }

    /// Read what the process wrote (and exits). One step of waiting.
    pub fn pump(self: *Driver) void {
        self.runner.drain(&self.batch);
        for (self.batch.items) |*e| {
            switch (e.*) {
                .chunk => |c| switch (c.stream) {
                    .stdout => self.client.receive(c.bytes),
                    .stderr => self.stderr.appendSlice(self.gpa, c.bytes) catch {},
                },
                .exited => self.adapter_exited = true,
            }
            e.deinit(self.gpa);
        }
        self.batch.clearRetainingCapacity();
        pty_common.sleepMs(2);
    }

    /// The process ended and its output has been read: the exit event can overtake the last
    /// stdout chunk (separate threads), so a few more rounds are given.
    fn exitedForGood(self: *Driver) bool {
        if (!self.adapter_exited) return false;
        self.exit_rounds += 1;
        return self.exit_rounds > 50;
    }

    /// Send a request and wait for its response (the JSON text of its body, owned by the driver until the next call).
    pub fn call(self: *Driver, command: []const u8, args: anytype) ![]const u8 {
        if (self.answer) |a| self.gpa.free(a);
        self.answer = null;
        _ = try self.client.request(command, args, client_mod.ResponseHook.bind(self, onResponse));
        var tries: usize = 0;
        while (self.answer == null) : (tries += 1) {
            if (tries > 30_000 or self.exitedForGood()) return error.NoAnswer;
            self.pump();
        }
        if (!self.answer_ok) return error.Refused;
        return self.answer.?;
    }

    /// Wait until the session stops or ends (the caller cleared `stopped` before resuming: the
    /// event can arrive while the resume request is still being answered).
    pub fn waitStop(self: *Driver) !void {
        var tries: usize = 0;
        while (!self.stopped and !self.terminated) : (tries += 1) {
            if (tries > 30_000 or self.exitedForGood()) return error.NoStop;
            self.pump();
        }
    }
};

/// Run a script against zigct and return the transcript. Script lines:
///     root FILE            the file given to the compiler (relative to `dir`)
///     entry                stop at the first statement
///     target FILE A B      only the block spanning lines A..B of FILE
///     break FILE LINE [if COND]   a breakpoint, optionally conditional (`i == 3`)
///     errors               stop when a compile error is raised
///     logs                 stop at every @compileLog
///     std                  stops also in the standard library
///     stdroot PATH         tell zigct a wrong place for it (it must find std files without)
///     test                 analyze like `zig test` (for blocks inside `test` declarations)
///     expand N             show the children of the top frame's locals, N levels deep
///     compiler             also show the "Compiler" scope (branch counts)
///     probe EXPR           (query mode) report the facts of EXPR, a declaration of `root`'s file; repeatable
///     types                print the type events as they arrive
///     typeinfo NAME        at a stop: ask for the fields of the type with that name
///     run                  start; stops are recorded
///     next | in | out | continue
/// Every stop adds its frames (in scope, innermost first) and the locals of the top frame.
pub fn runScript(gpa: std.mem.Allocator, io: std.Io, zigct: []const u8, zig_lib: []const u8, dir: []const u8, cache: []const u8, script: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    const d = try Driver.start(gpa, io, zigct, dir);
    defer d.destroy();

    var root: []const u8 = "";
    var entry = false;
    var target: ?struct { file: []const u8, a: u32, b: u32 } = null;
    var errors = false;
    var logs = false;
    var test_mode = false;
    var include_std = false;
    var std_root_override: ?[]const u8 = null;
    var opts: TranscriptOptions = .{};
    var breaks: std.ArrayListUnmanaged(struct { file: []const u8, line: u32, cond: []const u8 }) = .empty;
    defer breaks.deinit(gpa);
    var probes: std.ArrayListUnmanaged([]const u8) = .empty;
    defer probes.deinit(gpa);

    var lines = std.mem.splitScalar(u8, script, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (d.terminated) break; // the session is over; the rest of the script has nothing to act on
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        const verb = it.next().?;
        if (std.mem.eql(u8, verb, "root")) {
            root = it.next().?;
        } else if (std.mem.eql(u8, verb, "entry")) {
            entry = true;
        } else if (std.mem.eql(u8, verb, "errors")) {
            errors = true;
        } else if (std.mem.eql(u8, verb, "logs")) {
            logs = true;
        } else if (std.mem.eql(u8, verb, "test")) {
            test_mode = true;
        } else if (std.mem.eql(u8, verb, "std")) {
            include_std = true;
        } else if (std.mem.eql(u8, verb, "stdroot")) {
            // A path that is not where the standard library is spelled: the compiler must know
            // for itself which files are the standard library (an install reached through a symlink).
            std_root_override = it.next().?;
        } else if (std.mem.eql(u8, verb, "expand")) {
            opts.expand = try std.fmt.parseInt(u32, it.next().?, 10);
        } else if (std.mem.eql(u8, verb, "compiler")) {
            opts.compiler = true;
        } else if (std.mem.eql(u8, verb, "probe")) {
            try probes.append(gpa, it.rest());
        } else if (std.mem.eql(u8, verb, "types")) {
            opts.types = true;
        } else if (std.mem.eql(u8, verb, "typeinfo")) {
            opts.typeinfo = it.rest();
        } else if (std.mem.eql(u8, verb, "target")) {
            const f = it.next().?;
            target = .{ .file = f, .a = try std.fmt.parseInt(u32, it.next().?, 10), .b = try std.fmt.parseInt(u32, it.next().?, 10) };
        } else if (std.mem.eql(u8, verb, "break")) {
            const f = it.next().?;
            const bl = try std.fmt.parseInt(u32, it.next().?, 10);
            // `break FILE LINE if COND`
            var cond: []const u8 = "";
            if (it.next()) |kw| {
                if (std.mem.eql(u8, kw, "if")) cond = it.rest();
            }
            try breaks.append(gpa, .{ .file = f, .line = bl, .cond = cond });
        } else if (std.mem.eql(u8, verb, "run")) {
            _ = try d.call("initialize", .{ .adapterID = "zigui-test" });
            const std_lib_dir = try std.fmt.allocPrint(gpa, "{s}/std", .{zig_lib});
            defer gpa.free(std_lib_dir);
            const root_abs = try std.fs.path.join(gpa, &.{ dir, root });
            defer gpa.free(root_abs);
            if (probes.items.len > 0) {
                try runQuery(gpa, io, d, zig_lib, root_abs, cache, probes.items);
                try d.waitStop();
                try transcript(gpa, d, dir, opts, &out);
                continue;
            }
            var tfile: ?[]u8 = null;
            defer if (tfile) |t| gpa.free(t);
            if (target) |t| tfile = try std.fs.path.join(gpa, &.{ dir, t.file });
            _ = try d.call("launch", .{
                .zigArgs = [_][]const u8{ root_abs, "--zig-lib-dir", zig_lib },
                .sourceRoot = dir,
                .cacheDir = cache,
                .stopOnEntry = entry,
                .testMode = test_mode,
                .includeStd = include_std,
                .stdRoot = std_root_override orelse std_lib_dir,
                .target = if (target) |t| .{ .file = tfile.?, .startLine = t.a, .endLine = t.b } else null,
            });
            for (breaks.items) |b| {
                const bf = try std.fs.path.join(gpa, &.{ dir, b.file });
                defer gpa.free(bf);
                _ = try d.call("setBreakpoints", .{ .source = .{ .path = bf }, .breakpoints = [_]struct { line: u32, condition: []const u8 }{.{ .line = b.line, .condition = b.cond }} });
            }
            _ = try d.call("setExceptionBreakpoints", .{ .filters = if (errors and logs) &[_][]const u8{ "compile_error", "compile_log" } else if (errors) &[_][]const u8{"compile_error"} else if (logs) &[_][]const u8{"compile_log"} else &[_][]const u8{} });
            d.stopped = false;
            _ = try d.call("configurationDone", .{});
            try d.waitStop();
            try transcript(gpa, d, dir, opts, &out);
        } else if (std.mem.eql(u8, verb, "next") or std.mem.eql(u8, verb, "in") or std.mem.eql(u8, verb, "out") or std.mem.eql(u8, verb, "continue")) {
            const cmd: []const u8 = if (verb[0] == 'n') "next" else if (verb[0] == 'i') "stepIn" else if (verb[0] == 'o') "stepOut" else "continue";
            d.stopped = false;
            _ = try d.call(cmd, .{ .threadId = 1 });
            try d.waitStop();
            try transcript(gpa, d, dir, opts, &out);
        } else return error.BadScript;
    }
    _ = d.call("disconnect", .{}) catch {};
    return out.toOwnedSlice(gpa);
}

/// Query mode: a run that never pauses. Each expression becomes a probe function appended to the
/// file (see `zct_hook.emitFact`); the facts arrive as `zigct/fact` events, then `terminated`.
pub fn probeText(gpa: std.mem.Allocator, exprs: []const []const u8) ![]u8 {
    var text: std.ArrayListUnmanaged(u8) = .empty;
    errdefer text.deinit(gpa);
    // Helper for member completion (`comptime_complete.zig`): the type whose members a value lists.
    try text.appendSlice(gpa,
        "\nfn zct_unwrapT(comptime T: type) type {\n    return switch (@typeInfo(T)) {\n        .pointer => |p| zct_unwrapT(p.child),\n        .optional => |o| zct_unwrapT(o.child),\n        .error_union => |e| zct_unwrapT(e.payload),\n        else => T,\n    };\n}\n");
    for (exprs, 1..) |e, i| try text.print(gpa,
        "\nfn zct_probe_{d}() void {{ const zct_v{d} = {s}; if (@TypeOf(zct_v{d}) == type) {{ _ = @typeInfo(zct_v{d}); }} }}\ncomptime {{ zct_probe_{d}(); }}\n",
        .{ i, i, e, i, i, i });
    return text.toOwnedSlice(gpa);
}

fn runQuery(gpa: std.mem.Allocator, io: std.Io, d: *Driver, zig_lib: []const u8, root_abs: []const u8, cache: []const u8, exprs: []const []const u8) !void {
    const text = try probeText(gpa, exprs);
    defer gpa.free(text);
    d.query_root = std.fs.path.basename(root_abs);
    const root_src = try std.Io.Dir.cwd().readFileAlloc(io, root_abs, gpa, .limited(1 << 20));
    defer gpa.free(root_src);
    _ = try d.call("initialize", .{ .adapterID = "zigui-test" });
    _ = try d.call("launch", .{
        .zigArgs = [_][]const u8{ root_abs, "--zig-lib-dir", zig_lib },
        .cacheDir = cache,
        .query = true,
        .inject = .{ .file = root_abs, .text = text, .firstLine = std.mem.count(u8, root_src, "\n") },
    });
    d.stopped = false;
    _ = try d.call("configurationDone", .{});
}

const TranscriptOptions = struct { expand: u32 = 0, compiler: bool = false, types: bool = false, typeinfo: []const u8 = "" };

fn transcript(gpa: std.mem.Allocator, d: *Driver, dir: []const u8, opts: TranscriptOptions, out: *std.ArrayListUnmanaged(u8)) !void {
    for (d.news.items) |n| {
        if (std.mem.startsWith(u8, n, "  type ") and !opts.types) {
            gpa.free(n);
            continue;
        }
        try out.appendSlice(gpa, n);
        gpa.free(n);
    }
    d.news.clearRetainingCapacity();
    if (d.terminated) {
        try out.appendSlice(gpa, "terminated\n");
        return;
    }
    const reason = d.stop_reason[0..d.stop_reason_len];
    try out.print(gpa, "stopped {s}", .{reason});
    if (d.stop_text) |t| if (t.len > 0) try out.print(gpa, ": {s}", .{t});
    try out.append(gpa, '\n');
    const st = try d.call("stackTrace", .{ .threadId = 1 });
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, st, .{});
    defer parsed.deinit();
    var top_id: i64 = 0;
    var first = true;
    const frames = client_mod.arrayOf(parsed.value.object.get("stackFrames"));
    for (frames) |f| {
        const o = f.object;
        if (o.get("presentationHint") != null) continue;
        const path = client_mod.strOf(o.get("source").?.object.get("path")) orelse "";
        // A file outside the fixture folder (the standard library) is named by its base name: the
        // lib directory differs from machine to machine.
        const rel = if (std.mem.startsWith(u8, path, dir)) std.mem.trimStart(u8, path[dir.len..], "/") else std.fs.path.basename(path);
        try out.print(gpa, "  {s} {s}:{d}\n", .{ client_mod.strOf(o.get("name")) orelse "?", rel, client_mod.intOf(o.get("line")) orelse 0 });
        if (first) {
            top_id = client_mod.intOf(o.get("id")) orelse 0;
            first = false;
        }
    }
    if (first) return;
    const sc = try d.call("scopes", .{ .frameId = top_id });
    var sp = try std.json.parseFromSlice(std.json.Value, gpa, sc, .{});
    defer sp.deinit();
    const scopes = client_mod.arrayOf(sp.value.object.get("scopes"));
    for (scopes, 0..) |scope, si| {
        if (si > 0 and !opts.compiler) break;
        const ref = client_mod.intOf(scope.object.get("variablesReference")) orelse 0;
        if (si > 0) try out.print(gpa, "  [{s}]\n", .{client_mod.strOf(scope.object.get("name")) orelse "?"});
        try printVariables(gpa, d, ref, if (si == 0) opts.expand else 0, 0, out);
    }
    if (opts.typeinfo.len > 0) try printTypeInfo(gpa, d, opts.typeinfo, out);
}

fn printVariables(gpa: std.mem.Allocator, d: *Driver, ref: i64, depth: u32, level: u32, out: *std.ArrayListUnmanaged(u8)) !void {
    const vs = try d.call("variables", .{ .variablesReference = ref });
    var vp = try std.json.parseFromSlice(std.json.Value, gpa, vs, .{});
    defer vp.deinit();
    const list = client_mod.arrayOf(vp.value.object.get("variables"));
    if (depth == 0 and level == 0) {
        // One line: `| a = 1, b = 2`.
        var sep: []const u8 = "  | ";
        for (list) |v| {
            try out.print(gpa, "{s}{s} = {s}", .{ sep, client_mod.strOf(v.object.get("name")) orelse "?", client_mod.strOf(v.object.get("value")) orelse "?" });
            sep = ", ";
        }
        if (!std.mem.eql(u8, sep, "  | ")) try out.append(gpa, '\n');
        return;
    }
    for (list) |v| {
        try out.appendNTimes(gpa, ' ', 4 + level * 2);
        try out.print(gpa, "{s} = {s}\n", .{ client_mod.strOf(v.object.get("name")) orelse "?", client_mod.strOf(v.object.get("value")) orelse "?" });
        const child = client_mod.intOf(v.object.get("variablesReference")) orelse 0;
        if (child != 0 and level + 1 < depth) try printVariables(gpa, d, child, depth, level + 1, out);
    }
}

/// Ask `zigct/typeInfo` for the type called `name` (found from the type events seen so far).
fn printTypeInfo(gpa: std.mem.Allocator, d: *Driver, name: []const u8, out: *std.ArrayListUnmanaged(u8)) !void {
    const id = d.type_ids.get(name) orelse {
        try out.print(gpa, "  typeinfo {s}: unknown type\n", .{name});
        return;
    };
    const body = d.call("zigct/typeInfo", .{ .id = id }) catch |err| {
        try out.print(gpa, "  typeinfo {s}: {s}\n", .{ name, @errorName(err) });
        return;
    };
    var p = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer p.deinit();
    try out.print(gpa, "  typeinfo {s}: size {d}, align {d}\n", .{ name, client_mod.intOf(p.value.object.get("size")) orelse -1, client_mod.intOf(p.value.object.get("alignment")) orelse -1 });
    for (client_mod.arrayOf(p.value.object.get("fields"))) |f| {
        try out.print(gpa, "    {s}: {s}\n", .{ client_mod.strOf(f.object.get("name")) orelse "?", client_mod.strOf(f.object.get("type")) orelse "" });
    }
}

// ---- golden transcripts ----

fn zigLibDir(gpa: std.mem.Allocator, io: std.Io) ?[]u8 {
    const r = std.process.run(gpa, io, .{ .argv = &.{ "zig", "env" } }) catch return null;
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    const key = ".lib_dir = \"";
    const i = std.mem.indexOf(u8, r.stdout, key) orelse return null;
    const rest = r.stdout[i + key.len ..];
    const j = std.mem.indexOfScalar(u8, rest, '"') orelse return null;
    return gpa.dupe(u8, rest[0..j]) catch null;
}

/// Run `test/ct/NAME.script` and compare with `NAME.golden` (set ZIGUI_UPDATE_GOLDEN=1 to rewrite it).
fn golden(name: []const u8) !void {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try testing.environ.createMap(gpa);
    defer env.deinit();
    const zigct = find(gpa, io, &env) orelse {
        std.debug.print("zigct is not built: skipping the comptime debugger transcripts (tools/zigct/build.sh)\n", .{});
        return error.SkipZigTest;
    };
    defer gpa.free(zigct);
    const lib = zigLibDir(gpa, io) orelse return error.SkipZigTest;
    defer gpa.free(lib);

    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    const dir = try std.fs.path.join(gpa, &.{ cwd, "test", "ct" });
    defer gpa.free(dir);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache = try std.fmt.allocPrint(gpa, "{s}/.zig-cache/tmp/{s}", .{ cwd, tmp.sub_path });
    defer gpa.free(cache);

    const script_path = try std.fmt.allocPrint(gpa, "test/ct/{s}.script", .{name});
    defer gpa.free(script_path);
    const script = try std.Io.Dir.cwd().readFileAlloc(io, script_path, gpa, .limited(1 << 20));
    defer gpa.free(script);
    const got = try runScript(gpa, io, zigct, lib, dir, cache, script);
    defer gpa.free(got);

    const golden_path = try std.fmt.allocPrint(gpa, "test/ct/{s}.golden", .{name});
    defer gpa.free(golden_path);
    if (env.get("ZIGUI_UPDATE_GOLDEN") != null) {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = golden_path, .data = got });
        return;
    }
    const want = try std.Io.Dir.cwd().readFileAlloc(io, golden_path, gpa, .limited(1 << 20));
    defer gpa.free(want);
    if (!std.mem.eql(u8, want, got)) {
        std.debug.print("--- expected ({s})\n{s}--- got\n{s}---\n", .{ golden_path, want, got });
        return error.TestExpectedEqual;
    }
}

test "zigct: breakpoints, stepping in/over/out and comptime var in a loop" {
    try golden("loop");
}

test "zigct: structs, arrays, slices and enums as locals" {
    try golden("values");
}

test "zigct: structured values open into fields, elements, payloads, pointees and type fields" {
    try golden("expand");
}

test "zigct: @compileLog goes to the console and can stop; the Compiler scope shows the branch count" {
    try golden("log");
}

test "zigct: types are reported as they are built, and the fields of a resolved type can be asked for" {
    try golden("types");
}

test "zigct: a comptime block inside a test declaration, evaluated like zig test" {
    try golden("testblock");
}

test "zigct: a loop whose body is on one line stops once per statement and iteration, not once in all" {
    try golden("oneline");
}

test "zigct: conditional breakpoints (comparisons of locals and fields, and/or/not)" {
    try golden("condition");
    try golden("condition_fields");
    try golden("condition_error");
}

test "zigct: query mode answers declarations with facts and never pauses" {
    try golden("query");
}

test "zigct: a probe that fails reports its error and the other probes are still answered" {
    try golden("query_errors");
}

test "zigct: types made with the reify builtins are reported and open like any struct" {
    try golden("reify");
}

test "zigct: a call made twice with the same arguments is stepped both times (memoization is off)" {
    try golden("memo");
}

test "zigct: a generated struct type opens into its fields even before anything asked for its layout" {
    try golden("typeexpand");
}

test "zigct: stepping into the standard library: a comptime declaration calling std.ArrayList(u32)" {
    try golden("stdstep");
}

test "zigct: stepping into std from a comptime expression inside a function with a runtime parameter" {
    try golden("stdlocal");
}

test "zigct: std files are recognised by the compiler, not by a spelled path" {
    try golden("stdstep_nospelling");
}

test "zigct: stop at a compile error before the stack unwinds" {
    try golden("error");
}

test "zigct: a target block in another file, entry stop, the session ends with the block" {
    try golden("target");
}

test "the build script and the patch are embedded" {
    try testing.expect(std.mem.startsWith(u8, build_sh, "#!/bin/sh"));
    try testing.expect(std.mem.indexOf(u8, patch_0001, "zct_hook.zig") != null);
}

test "installTool writes the build script and the patch where the script expects them" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    const home = try std.fmt.allocPrint(gpa, "{s}/.zig-cache/tmp/{s}", .{ cwd, tmp.sub_path });
    defer gpa.free(home);
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("HOME", home);
    const script = try installTool(gpa, io, &env);
    defer gpa.free(script);
    try testing.expect(std.mem.endsWith(u8, script, "/zigct/tool/build.sh"));
    const sh = try std.Io.Dir.cwd().readFileAlloc(io, script, gpa, .limited(1 << 20));
    defer gpa.free(sh);
    try testing.expectEqualStrings(build_sh, sh);
    const dir = std.fs.path.dirname(script).?;
    const pp = try std.fmt.allocPrint(gpa, "{s}/patches/0.17.0/0001-zigct-comptime-debugger.patch", .{dir});
    defer gpa.free(pp);
    const patch = try std.Io.Dir.cwd().readFileAlloc(io, pp, gpa, .limited(1 << 22));
    defer gpa.free(patch);
    try testing.expectEqualStrings(patch_0001, patch);
}
