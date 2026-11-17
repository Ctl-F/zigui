//! Member completion from the compiler's answers, for the cases the offline index cannot follow
//! (`zig_complete.zig` resolves names by reading source; it cannot evaluate a call such as
//! `@typeInfo(T).@"enum"` or a type built by comptime code). After `value.` this turns the
//! variable's declaration into an expression zigct can evaluate at file scope, asks for the type
//! it has, and lists that type's fields and public declarations.
//!
//!     const expr = (try exprFor(gpa, source, "b", caret)) orelse return;   // "zct_unwrapT(a)" ...
//!
//! **The expression.** The root name of the path (`b` in `b.`) is looked up in the function around
//! the caret: a parameter or a local with a declared type gives `zct_unwrapT(<type>)`; a local
//! without one gives `<its initializer>` wrapped so that a type value stands for itself and any
//! other value for its type (`zct_members`). Everything written in that expression must be
//! evaluable at file scope: top-level names, `std`, primitives and builtins are kept; a local
//! constant is replaced by its own initializer (`const a = std.ArrayList(u32);` then `var b: a`);
//! a parameter or anything else makes the expression unknowable and the answer is "no answer".
//! `zct_unwrapT` (pointer, optional and error-union layers removed) is part of every injection
//! (`dap/zigct.zig` `probeText`).
//!
//! **When it asks.** Only for a path of one name. In `live` mode typing the dot asks; in
//! `on_demand` mode an explicit request (Ctrl+Space) does, and answers already in the cache are
//! always used. The answer arrives later: `Completer.waiting` is true while one is expected, and
//! the app re-opens the list when the service reports a change.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;

const max_inline_depth = 6;

fn nodeSpanStart(ast: *const Ast, n: Node.Index) usize {
    return ast.tokenStart(ast.firstToken(n));
}

fn nodeSpanEnd(ast: *const Ast, n: Node.Index) usize {
    const lt = ast.lastToken(n);
    return ast.tokenStart(lt) + ast.tokenSlice(lt).len;
}

fn innermostFn(ast: *const Ast, at: usize) ?Node.Index {
    var best: ?Node.Index = null;
    var best_len: usize = std.math.maxInt(usize);
    var i: u32 = 1;
    while (i < ast.nodes.len) : (i += 1) {
        const n: Node.Index = @enumFromInt(i);
        if (ast.nodeTag(n) != .fn_decl) continue;
        const a = nodeSpanStart(ast, n);
        const b = nodeSpanEnd(ast, n);
        if (at >= a and at <= b and b - a < best_len) {
            best = n;
            best_len = b - a;
        }
    }
    return best;
}

const Ctx = struct {
    gpa: std.mem.Allocator,
    ast: *const Ast,
    source: []const u8,
    /// The function around the caret and the caret (locals declared after it do not count).
    fn_start: usize,
    fn_end: usize,
    at: usize,
};

/// The last `const NAME = init;` declared in the function before the caret (null: none).
fn localConst(c: *const Ctx, name: []const u8) ?Node.Index {
    var found: ?Node.Index = null;
    var found_at: usize = 0;
    var i: u32 = 1;
    while (i < c.ast.nodes.len) : (i += 1) {
        const n: Node.Index = @enumFromInt(i);
        const vd = c.ast.fullVarDecl(n) orelse continue;
        if (!std.mem.eql(u8, c.ast.tokenSlice(vd.ast.mut_token), "const")) continue;
        if (!std.mem.eql(u8, c.ast.tokenSlice(vd.ast.mut_token + 1), name)) continue;
        const st = c.ast.tokenStart(vd.ast.mut_token);
        if (st < c.fn_start or st >= c.fn_end or st >= c.at or st < found_at) continue;
        const init = vd.ast.init_node.unwrap() orelse continue;
        found_at = st;
        found = init;
    }
    return found;
}

fn isTopLevel(ast: *const Ast, name: []const u8) bool {
    for (ast.rootDecls()) |d| {
        if (ast.fullVarDecl(d)) |vd| {
            if (std.mem.eql(u8, ast.tokenSlice(vd.ast.mut_token + 1), name)) return true;
            continue;
        }
        var fb: [1]Node.Index = undefined;
        const proto = if (ast.nodeTag(d) == .fn_decl) ast.nodeData(d).node_and_node[0] else d;
        if (ast.fullFnProto(&fb, proto)) |fp| {
            if (fp.name_token) |t| if (std.mem.eql(u8, ast.tokenSlice(t), name)) return true;
        }
    }
    return false;
}

/// The text of expression `node` with its local constants replaced by their initializers; null
/// when it mentions something that does not exist at file scope.
fn expand(c: *const Ctx, node: Node.Index, depth: u32, out: *std.ArrayListUnmanaged(u8)) error{OutOfMemory}!bool {
    if (depth > max_inline_depth) return false;
    const ast = c.ast;
    const first = ast.firstToken(node);
    const last = ast.lastToken(node);
    var prev_end: usize = ast.tokenStart(first);
    var t = first;
    while (t <= last) : (t += 1) {
        const start = ast.tokenStart(t);
        try out.appendSlice(c.gpa, c.source[prev_end..start]);
        const text = ast.tokenSlice(t);
        prev_end = start + text.len;
        if (ast.tokenTag(t) != .identifier or (t > 0 and ast.tokenTag(t - 1) == .period)) {
            try out.appendSlice(c.gpa, text);
            continue;
        }
        if (std.zig.primitives.isPrimitive(text) or std.mem.eql(u8, text, "std") or isTopLevel(ast, text)) {
            try out.appendSlice(c.gpa, text);
            continue;
        }
        const init = localConst(c, text) orelse return false;
        try out.append(c.gpa, '(');
        if (!try expand(c, init, depth + 1, out)) return false;
        try out.append(c.gpa, ')');
    }
    return true;
}

/// The expression that evaluates to the type whose members `root.` lists, written for file
/// scope; null when it cannot be known. `at` is the offset of the path (the caret's word start).
/// `source` must parse (see `zig_complete.patchForDot`). Owned by the caller.
pub fn exprFor(gpa: std.mem.Allocator, source: [:0]const u8, root: []const u8, at: usize) !?[]u8 {
    var ast = try Ast.parse(gpa, source, .{});
    defer ast.deinit(gpa);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var handed_over = false;
    defer if (!handed_over) out.deinit(gpa);

    const fn_node = innermostFn(&ast, at);
    const c: Ctx = .{
        .gpa = gpa,
        .ast = &ast,
        .source = source,
        .fn_start = if (fn_node) |f| nodeSpanStart(&ast, f) else 0,
        .fn_end = if (fn_node) |f| nodeSpanEnd(&ast, f) else 0,
        .at = at,
    };

    // The declaration of `root`: a parameter, else the last local before the caret, else a top-level name.
    var type_expr: ?Node.Index = null;
    var init_expr: ?Node.Index = null;
    var top_level = false;
    if (fn_node) |f| {
        var fb: [1]Node.Index = undefined;
        const proto = ast.nodeData(f).node_and_node[0];
        if (ast.fullFnProto(&fb, proto)) |fp| {
            var it = fp.iterate(&ast);
            while (it.next()) |p| {
                const nt = p.name_token orelse continue;
                if (std.mem.eql(u8, ast.tokenSlice(nt), root)) type_expr = p.type_expr;
            }
        }
        if (type_expr == null) {
            var found_at: usize = 0;
            var i: u32 = 1;
            while (i < ast.nodes.len) : (i += 1) {
                const n: Node.Index = @enumFromInt(i);
                const vd = ast.fullVarDecl(n) orelse continue;
                if (!std.mem.eql(u8, ast.tokenSlice(vd.ast.mut_token + 1), root)) continue;
                const st = ast.tokenStart(vd.ast.mut_token);
                if (st < c.fn_start or st >= c.fn_end or st >= at or st < found_at) continue;
                found_at = st;
                type_expr = vd.ast.type_node.unwrap();
                init_expr = vd.ast.init_node.unwrap();
            }
        }
    }
    if (type_expr == null and init_expr == null) {
        if (!isTopLevel(&ast, root)) return null;
        top_level = true;
    }

    if (type_expr) |te| {
        try out.appendSlice(gpa, "zct_unwrapT(");
        if (!try expand(&c, te, 0, &out)) return null;
        try out.append(gpa, ')');
    } else {
        try out.appendSlice(gpa, "zct_b: { const zct_T = @TypeOf(");
        if (top_level) {
            try out.appendSlice(gpa, root);
        } else if (!try expand(&c, init_expr.?, 0, &out)) return null;
        try out.appendSlice(gpa, "); break :zct_b if (zct_T == type) ");
        if (top_level) {
            try out.appendSlice(gpa, root);
        } else if (!try expand(&c, init_expr.?, 0, &out)) return null;
        try out.appendSlice(gpa, " else zct_unwrapT(zct_T); }");
    }
    const owned = try out.toOwnedSlice(gpa);
    handed_over = true;
    return owned;
}

const testing = std.testing;

test "a variable of a local alias of a generic type becomes an expression of file-scope names" {
    const src =
        \\const std = @import("std");
        \\fn f(comptime n: u32) void {
        \\    const a = std.ArrayList(u32);
        \\    var b: a = .empty;
        \\    const c = a.empty;
        \\    b._zigui_;
        \\    _ = n;
        \\}
    ;
    const at_b = std.mem.indexOf(u8, src, "b._zigui_").?;
    const e1 = (try exprFor(testing.allocator, src, "b", at_b)).?;
    defer testing.allocator.free(e1);
    try testing.expectEqualStrings("zct_unwrapT((std.ArrayList(u32)))", e1);

    // No declared type: its initializer, wrapped so a type value stands for itself.
    const e2 = (try exprFor(testing.allocator, src, "c", at_b)).?;
    defer testing.allocator.free(e2);
    try testing.expectEqualStrings("zct_b: { const zct_T = @TypeOf((std.ArrayList(u32)).empty); break :zct_b if (zct_T == type) (std.ArrayList(u32)).empty else zct_unwrapT(zct_T); }", e2);
}

test "a parameter, an unknown name or a dependence on a parameter gives no expression" {
    const src =
        \\const std = @import("std");
        \\fn f(comptime n: type) void {
        \\    const info = @typeInfo(n);
        \\    info._zigui_;
        \\    const x: n = undefined;
        \\    x._zigui_;
        \\}
    ;
    const at = std.mem.indexOf(u8, src, "info._zigui_").?;
    try testing.expect((try exprFor(testing.allocator, src, "info", at)) == null);
    const at_x = std.mem.indexOf(u8, src, "x._zigui_").?;
    try testing.expect((try exprFor(testing.allocator, src, "x", at_x)) == null);
    try testing.expect((try exprFor(testing.allocator, src, "nothing", at)) == null);
}

test "a parameter with a declared type, and a top-level constant" {
    const src =
        \\const Cfg = struct { a: u8 };
        \\const table = [_]Cfg{.{ .a = 1 }};
        \\fn f(p: *Cfg) void {
        \\    p._zigui_;
        \\    table._zigui_;
        \\}
    ;
    const at = std.mem.indexOf(u8, src, "p._zigui_").?;
    const e = (try exprFor(testing.allocator, src, "p", at)).?;
    defer testing.allocator.free(e);
    try testing.expectEqualStrings("zct_unwrapT(*Cfg)", e);
    const e2 = (try exprFor(testing.allocator, src, "table", at)).?;
    defer testing.allocator.free(e2);
    try testing.expect(std.mem.startsWith(u8, e2, "zct_b: { const zct_T = @TypeOf(table);"));
}

// ---- the completion provider ----

const completion = @import("../widgets/completion.zig");
const documents = @import("documents.zig");
const project_mod = @import("project.zig");
const service_mod = @import("comptime_service.zig");
const args_mod = @import("comptime_args.zig");
const settings = @import("settings.zig");
const zig_complete = @import("zig_complete.zig");
const facts = @import("comptime_facts.zig");

/// Creates the service and graph reader when first needed (the app owns them); false when it cannot.
pub const EnsureHook = struct {
    ctx: ?*anyopaque,
    call: *const fn (ctx: ?*anyopaque) bool,

    pub fn bind(ctx: anytype, comptime f: anytype) EnsureHook {
        const Ptr = @TypeOf(ctx);
        return .{ .ctx = @ptrCast(ctx), .call = &struct {
            fn thunk(c: ?*anyopaque) bool {
                return f(@as(Ptr, @ptrCast(@alignCast(c.?))));
            }
        }.thunk };
    }
};

pub const Completer = struct {
    gpa: std.mem.Allocator,
    docs: *documents.Documents,
    project: *const project_mod.Project,
    service: *?*service_mod.Service,
    graph: *?*args_mod.GraphSource,
    mode: *const settings.ComptimeMode,
    ensure: EnsureHook,
    /// True while an answer is expected: the app re-opens the list when the service reports a change.
    waiting: bool = false,
    /// What is waiting for the module graph (file and expression, owned).
    pending_file: ?[]u8 = null,
    pending_expr: ?[]u8 = null,
    /// Keys (file, expression) already asked this session: an unanswered one is not asked again.
    asked: std.StringHashMapUnmanaged(void) = .empty,
    /// A line for the user (why nothing is listed); the app shows it and clears it.
    note: [200]u8 = undefined,
    note_len: usize = 0,

    pub fn deinit(self: *Completer) void {
        self.dropPending();
        var it = self.asked.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        self.asked.deinit(self.gpa);
    }

    fn dropPending(self: *Completer) void {
        if (self.pending_file) |f| self.gpa.free(f);
        if (self.pending_expr) |e| self.gpa.free(e);
        self.pending_file = null;
        self.pending_expr = null;
    }

    /// Forget what was asked (a new analysis was requested by hand): everything may be asked again.
    pub fn forget(self: *Completer) void {
        var it = self.asked.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        self.asked.clearRetainingCapacity();
    }

    pub fn provider(self: *Completer) completion.Provider {
        return completion.Provider.bind(self, complete);
    }

    fn say(self: *Completer, comptime fmt: []const u8, args: anytype) void {
        const t = std.fmt.bufPrint(&self.note, fmt, args) catch self.note[0..0];
        self.note_len = t.len;
    }

    pub fn takeNote(self: *Completer) []const u8 {
        const t = self.note[0..self.note_len];
        self.note_len = 0;
        return t;
    }

    fn complete(self: *Completer, req: *const completion.Request, sink: *completion.Sink) void {
        if (!req.afterDot()) return;
        if (sink.claimed) |c| if (c.*) return; // the offline index knew the type
        if (self.mode.* == .off) return;
        const doc = for (self.docs.docs.items) |d| {
            if (d.editor == req.editor) break d;
        } else return;
        if (!std.mem.endsWith(u8, doc.path, ".zig")) return;
        var segs: [8][]const u8 = undefined;
        const path = zig_complete.dottedPath(req.line_before, &segs) orelse return;
        if (path.len != 1) return;

        const core = req.editor.core();
        const original = core.doc.textAlloc(self.gpa, 0, core.doc.len()) catch return;
        defer self.gpa.free(original);
        const patched = zig_complete.patchForDot(self.gpa, original, req.word_start + req.prefix.len) catch return;
        defer self.gpa.free(patched);
        const src = self.gpa.dupeSentinel(u8, patched, 0) catch return;
        defer self.gpa.free(src);
        const expr = (exprFor(self.gpa, src, path[0], req.word_start) catch return) orelse return;
        defer self.gpa.free(expr);
        const abs = self.project.absPath(self.gpa, doc.path) catch return;
        defer self.gpa.free(abs);

        if (self.service.*) |svc| {
            if (svc.lookup(abs, expr)) |hit| {
                addMembers(hit.entry.fact, sink);
                sink.claim();
                return;
            }
        }
        const key = std.fmt.allocPrint(self.gpa, "{s}\x00{s}", .{ abs, expr }) catch return;
        if (self.asked.contains(key)) {
            self.gpa.free(key);
            self.say("comptime: the compiler has no type for {s} here", .{path[0]});
            return;
        }
        if (self.mode.* != .live and !req.explicit) {
            self.gpa.free(key);
            self.say("comptime: press Ctrl+Space to ask the compiler for the members of {s}", .{path[0]});
            return;
        }
        if (!self.ensure.call(self.ensure.ctx)) {
            self.gpa.free(key);
            return;
        }
        const svc = self.service.*.?;
        if (!svc.trusted) {
            self.gpa.free(key);
            self.say("comptime: trust this project first (Zig > Comptime: Analyze File)", .{});
            return;
        }
        self.asked.put(self.gpa, key, {}) catch {
            self.gpa.free(key);
            return;
        };
        self.dropPending();
        self.pending_file = self.gpa.dupe(u8, abs) catch return;
        self.pending_expr = self.gpa.dupe(u8, expr) catch return;
        self.waiting = true;
        self.say("comptime: asking the compiler about {s}...", .{path[0]});
        self.tick(req.editor.ui.now_ms);
    }

    /// Start the waiting request once the module graph is known. Called by the app every loop.
    pub fn tick(self: *Completer, now_ms: u64) void {
        const file = self.pending_file orelse return;
        const expr = self.pending_expr orelse return;
        const graph = self.graph.* orelse return;
        const svc = self.service.* orelse return;
        graph.ensure(now_ms);
        switch (graph.state) {
            .ready => {},
            .failed => {
                self.dropPending();
                self.waiting = false;
                self.say("comptime: could not read the build's module graph", .{});
                return;
            },
            else => return,
        }
        _ = self.docs.saveAll(); // the compiler reads the files from disk
        const exprs = [_][]const u8{expr};
        _ = svc.requestExprs(file, &exprs) catch |err| {
            self.waiting = false;
            self.say("comptime: {s}", .{if (err == error.NoModuleGraph) "this file is not in the build's root module" else @errorName(err)});
        };
        self.dropPending();
    }
};

/// Fields (enum values and union fields too), then the public declarations, as completion items.
fn addMembers(fact: facts.Fact, sink: *completion.Sink) void {
    const is_enum = std.mem.eql(u8, fact.type_kind, "enum");
    for (fact.fields) |f| sink.add(.{ .label = f.name, .detail = f.type_name, .tag = if (is_enum) "enum" else "field" });
    for (fact.pub_decls) |d| sink.add(.{ .label = d });
}

const FixedArgs = struct {
    lib: []const u8,
    fn args(self: *FixedArgs, arena: std.mem.Allocator, file: []const u8) ?[]const []const u8 {
        const out = arena.alloc([]const u8, 3) catch return null;
        out[0] = arena.dupe(u8, file) catch return null;
        out[1] = "--zig-lib-dir";
        out[2] = arena.dupe(u8, self.lib) catch return null;
        return out;
    }
};

test "end to end: the members of a variable whose type the offline index cannot follow come from the compiler" {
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

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const text =
        \\const std = @import("std");
        \\const Mode = enum { fast, slow };
        \\fn f() void {
        \\    const a = std.ArrayList(u32);
        \\    var b: a = .empty;
        \\    const info = @typeInfo(Mode);
        \\    const e = info.@"enum";
        \\    b._zigui_;
        \\    e._zigui_;
        \\}
    ;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "x.zig", .data = text });
    const cwd = try std.process.currentPathAlloc(testing.io, gpa);
    defer gpa.free(cwd);
    const root = try std.fmt.allocPrint(gpa, "{s}/.zig-cache/tmp/{s}", .{ cwd, tmp.sub_path });
    defer gpa.free(root);
    const file = try std.fmt.allocPrint(gpa, "{s}/x.zig", .{root});
    defer gpa.free(file);

    const at_b = std.mem.indexOf(u8, text, "b._zigui_").?;
    const at_e = std.mem.indexOf(u8, text, "e._zigui_").?;
    const eb = (try exprFor(gpa, text, "b", at_b)).?;
    defer gpa.free(eb);
    const ee = (try exprFor(gpa, text, "e", at_e)).?;
    defer gpa.free(ee);

    var fixed: FixedArgs = .{ .lib = lib };
    const cache = try std.fmt.allocPrint(gpa, "{s}/qcache", .{root});
    defer gpa.free(cache);
    var svc = service_mod.Service.init(gpa, testing.io, .{ .zigct = ct, .cache_dir = cache, .project_root = root, .args = service_mod.ArgsProvider.bind(&fixed, FixedArgs.args), .timeout_ms = 240_000 });
    defer svc.deinit();
    svc.setTrusted(true);
    const exprs = [_][]const u8{ eb, ee };
    try testing.expectEqual(service_mod.RequestResult.started, try svc.requestExprs(file, &exprs));
    var n: u32 = 0;
    while (svc.busy() and n < 100_000) : (n += 1) {
        _ = svc.poll();
        std.Io.sleep(testing.io, .fromMilliseconds(10), .awake) catch {};
    }
    const hb = svc.lookup(file, eb) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(facts.Kind.type, hb.entry.fact.kind);
    var has_items = false;
    for (hb.entry.fact.fields) |fl| {
        if (std.mem.eql(u8, fl.name, "items")) has_items = true;
    }
    try testing.expect(has_items);
    var has_append = false;
    for (hb.entry.fact.pub_decls) |d| {
        if (std.mem.eql(u8, d, "append")) has_append = true;
    }
    try testing.expect(has_append);

    // `info.@"enum"` is a std.builtin.Type.Enum: its fields are tag_type, fields, decls, is_exhaustive.
    const he = svc.lookup(file, ee) orelse return error.TestUnexpectedResult;
    if (he.entry.fact.kind == .failed) std.debug.print("probe error: {s}\nexpr: {s}\n", .{ he.entry.fact.text, ee });
    try testing.expectEqual(facts.Kind.type, he.entry.fact.kind);
    var has_tag = false;
    for (he.entry.fact.fields) |fl| {
        if (std.mem.eql(u8, fl.name, "tag_type")) has_tag = true;
    }
    try testing.expect(has_tag);
}
