//! Finding the `comptime` block to debug, and the small root file that makes the compiler
//! evaluate it (see `dap/zigct.zig`). No UI here.
//!
//!     var b = try findBlock(gpa, source, caret_offset) orelse return;   // innermost comptime
//!     defer b.deinit();
//!     b.start_line; b.end_line;     // 1-based, the whole `comptime { ... }` (or expression)
//!     b.fn_path;                    // "run" or "Counter.step": what must be referenced; "" at container level
//!     b.problem;                    // why it cannot be run from another file ("" when it can)
//!     b.in_test;                    // inside a `test` declaration (run in test mode)
//!     const root = try rootSource(gpa, "src/lib.zig", b.fn_path);   // text of the synthetic root
//!
//! **What the compiler needs.** A container-level `comptime {}` runs when its file is analyzed,
//! so importing the file is enough. A block inside a function runs only when the function's
//! body is analyzed, so the root also takes the function's address (`_ = &m.f;`). That works for
//! a `pub` function with no `comptime`/`anytype` parameters (their arguments are unknown), and
//! for `pub` nested containers; otherwise `problem` says what to change.

const std = @import("std");
const Ast = std.zig.Ast;

pub const Block = struct {
    arena: std.heap.ArenaAllocator,
    /// 1-based lines of the first and last token.
    start_line: u32,
    end_line: u32,
    /// The path to the enclosing function from the file's root ("" for a container-level block).
    fn_path: []const u8,
    problem: []const u8,
    /// The block is inside a `test` declaration: the compiler must analyze like `zig test`.
    in_test: bool = false,
    /// Not a `comptime` block but a container-level constant or variable whose initializer the
    /// compiler evaluates at comptime anyway (`const table = blk: { ... };`): how the file's scope
    /// names it (`table`, `Config.defaults`). The caller makes the compiler reference it.
    decl_ref: []const u8 = "",

    pub fn deinit(self: *Block) void {
        self.arena.deinit();
    }
};

fn lineOf(src: []const u8, offset: usize) u32 {
    var n: u32 = 1;
    for (src[0..@min(offset, src.len)]) |c| {
        if (c == '\n') n += 1;
    }
    return n;
}

fn span(ast: *const Ast, n: Ast.Node.Index) [2]usize {
    return .{ ast.tokenStart(ast.firstToken(n)), ast.tokenStart(ast.lastToken(n)) + ast.tokenSlice(ast.lastToken(n)).len };
}

/// The innermost `comptime` block or expression that contains `offset` (null when none does).
pub fn findBlock(gpa: std.mem.Allocator, source: [:0]const u8, offset: usize) !?Block {
    var ast = try Ast.parse(gpa, source, .{});
    defer ast.deinit(gpa);
    if (ast.errors.len > 0) return null;

    var best: ?Ast.Node.Index = null;
    var best_len: usize = std.math.maxInt(usize);
    var i: u32 = 0;
    while (i < ast.nodes.len) : (i += 1) {
        const n: Ast.Node.Index = @enumFromInt(i);
        if (ast.nodeTag(n) != .@"comptime") continue;
        const s = span(&ast, n);
        if (offset < s[0] or offset > s[1]) continue;
        if (s[1] - s[0] < best_len) {
            best = n;
            best_len = s[1] - s[0];
        }
    }
    const node = best orelse return findDeclInit(gpa, &ast, source, offset);
    const bs = span(&ast, node);

    var out: Block = .{ .arena = .init(gpa), .start_line = lineOf(source, bs[0]), .end_line = lineOf(source, bs[1] -| 1), .fn_path = "", .problem = "" };
    errdefer out.arena.deinit();
    const a = out.arena.allocator();

    // Inside a `test`? (Its body is analyzed when the compiler runs in test mode.)
    i = 0;
    while (i < ast.nodes.len) : (i += 1) {
        const n: Ast.Node.Index = @enumFromInt(i);
        if (ast.nodeTag(n) != .test_decl) continue;
        const s = span(&ast, n);
        if (s[0] <= bs[0] and s[1] >= bs[1]) out.in_test = true;
    }

    // Enclosing containers and the function, outermost first.
    const Item = struct { start: usize, len: usize, name: []const u8, is_fn: bool, ok: bool, why: []const u8 };
    var items: std.ArrayListUnmanaged(Item) = .empty;
    defer items.deinit(gpa);
    i = 0;
    while (i < ast.nodes.len) : (i += 1) {
        const n: Ast.Node.Index = @enumFromInt(i);
        const tag = ast.nodeTag(n);
        const s = span(&ast, n);
        if (s[0] > bs[0] or s[1] < bs[1] or n == node) continue;
        switch (tag) {
            .fn_decl => {
                var fb: [1]Ast.Node.Index = undefined;
                const fp = ast.fullFnProto(&fb, ast.nodeData(n).node_and_node[0]) orelse continue;
                const name_tok = fp.name_token orelse continue;
                var ok = fp.visib_token != null;
                var why: []const u8 = "";
                if (!ok) why = "the function is not `pub`: mark it `pub`, or move the block out of the function";
                var it = fp.iterate(&ast);
                while (it.next()) |p| {
                    if (p.comptime_noalias != null and ast.tokenTag(p.comptime_noalias.?) == .keyword_comptime) {
                        ok = false;
                        why = "the function has a `comptime` parameter, so its arguments are unknown";
                    }
                    if (p.type_expr) |te| if (ast.nodeTag(te) == .identifier and std.mem.eql(u8, ast.tokenSlice(ast.nodeMainToken(te)), "anytype")) {
                        ok = false;
                        why = "the function takes `anytype`, so its arguments are unknown";
                    };
                    if (p.anytype_ellipsis3 != null) {
                        ok = false;
                        why = "the function takes `anytype`, so its arguments are unknown";
                    }
                }
                try items.append(gpa, .{ .start = s[0], .len = s[1] - s[0], .name = ast.tokenSlice(name_tok), .is_fn = true, .ok = ok, .why = why });
            },
            .simple_var_decl, .global_var_decl, .aligned_var_decl, .local_var_decl => {
                const vd = ast.fullVarDecl(n) orelse continue;
                const init_node = vd.ast.init_node.unwrap() orelse continue;
                switch (ast.nodeTag(init_node)) {
                    .container_decl, .container_decl_trailing, .container_decl_two, .container_decl_two_trailing, .container_decl_arg, .container_decl_arg_trailing => {},
                    else => continue,
                }
                const ok = vd.visib_token != null;
                try items.append(gpa, .{ .start = s[0], .len = s[1] - s[0], .name = ast.tokenSlice(vd.ast.mut_token + 1), .is_fn = false, .ok = ok, .why = "an enclosing type is not `pub`" });
            },
            else => {},
        }
    }
    std.mem.sort(Item, items.items, {}, struct {
        fn less(_: void, x: Item, y: Item) bool {
            return x.len > y.len;
        }
    }.less);
    var has_fn = false;
    var path: std.ArrayListUnmanaged(u8) = .empty;
    for (items.items) |it| {
        if (path.items.len > 0) try path.append(a, '.');
        try path.appendSlice(a, it.name);
        if (it.is_fn) has_fn = true;
        if (!it.ok and out.problem.len == 0) out.problem = try a.dupe(u8, it.why);
    }
    if (has_fn) {
        out.fn_path = path.items;
    } else if (items.items.len > 0) {
        // Inside a type's declaration (not a function): a `comptime` field/decl block of that type
        // runs when the type is analyzed; referencing the type does that.
        out.fn_path = path.items;
    }
    return out;
}

/// A function the compiler runs at comptime when someone gives it arguments: it has a `comptime`
/// or `anytype` parameter, or returns `type`.
fn needsComptimeArgs(ast: *const Ast, fp: Ast.full.FnProto) bool {
    var it = fp.iterate(ast);
    while (it.next()) |p| {
        if (p.comptime_noalias) |t| if (ast.tokenTag(t) == .keyword_comptime) return true;
        if (p.anytype_ellipsis3 != null) return true;
        if (p.type_expr) |te| if (ast.nodeTag(te) == .identifier and std.mem.eql(u8, ast.tokenSlice(ast.nodeMainToken(te)), "anytype")) return true;
    }
    if (fp.ast.return_type.unwrap()) |rt| {
        if (ast.nodeTag(rt) == .identifier and std.mem.eql(u8, ast.tokenSlice(ast.nodeMainToken(rt)), "type")) return true;
    }
    return false;
}

pub const TargetKind = enum { main, comptime_block, comptime_fn };

pub const Target = struct {
    /// 1-based line of `fn main` / the `comptime` keyword.
    line: u32,
    kind: TargetKind,
    /// Byte offset of the construct (inside it, so a lookup by offset finds it even when
    /// the line starts with something else, as in `const T = comptime blk: {`).
    offset: usize = 0,
};

/// The declarations written directly in a container (the file's root, a struct, an enum...).
fn containerMembers(gpa: std.mem.Allocator, ast: *const Ast) ![]Ast.Node.Index {
    var out: std.ArrayListUnmanaged(Ast.Node.Index) = .empty;
    errdefer out.deinit(gpa);
    for (ast.rootDecls()) |d| try out.append(gpa, d);
    var i: u32 = 1; // node 0 is the root: its members were added above
    while (i < ast.nodes.len) : (i += 1) {
        const n: Ast.Node.Index = @enumFromInt(i);
        var buf: [2]Ast.Node.Index = undefined;
        const cd = ast.fullContainerDecl(&buf, n) orelse continue;
        for (cd.ast.members) |m| try out.append(gpa, m);
    }
    return out.toOwnedSlice(gpa);
}

fn isVarDeclTag(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .simple_var_decl, .global_var_decl, .aligned_var_decl, .local_var_decl => true,
        else => false,
    };
}

/// The name a container-level declaration has in its file's scope: enclosing container
/// declarations (`const S = struct { ... }`), then its own name.
fn declPath(gpa: std.mem.Allocator, a: std.mem.Allocator, ast: *const Ast, sp: [2]usize, own_name: []const u8) ![]const u8 {
    const Item = struct { len: usize, name: []const u8 };
    var items: std.ArrayListUnmanaged(Item) = .empty;
    defer items.deinit(gpa);
    var i: u32 = 0;
    while (i < ast.nodes.len) : (i += 1) {
        const n: Ast.Node.Index = @enumFromInt(i);
        if (!isVarDeclTag(ast.nodeTag(n))) continue;
        const nsp = span(ast, n);
        if (nsp[0] > sp[0] or nsp[1] < sp[1] or (nsp[0] == sp[0] and nsp[1] == sp[1])) continue;
        const vd = ast.fullVarDecl(n) orelse continue;
        const init_node = vd.ast.init_node.unwrap() orelse continue;
        var buf: [2]Ast.Node.Index = undefined;
        if (ast.fullContainerDecl(&buf, init_node) == null) continue;
        try items.append(gpa, .{ .len = nsp[1] - nsp[0], .name = ast.tokenSlice(vd.ast.mut_token + 1) });
    }
    std.mem.sort(Item, items.items, {}, struct {
        fn less(_: void, x: Item, y: Item) bool {
            return x.len > y.len;
        }
    }.less);
    var path: std.ArrayListUnmanaged(u8) = .empty;
    for (items.items) |it| {
        try path.appendSlice(a, it.name);
        try path.append(a, '.');
    }
    try path.appendSlice(a, own_name);
    return path.items;
}

/// No `comptime` keyword around the caret: is it in a container-level constant/variable whose
/// initializer the compiler evaluates at comptime anyway?
fn findDeclInit(gpa: std.mem.Allocator, ast: *const Ast, source: [:0]const u8, offset: usize) !?Block {
    const members = try containerMembers(gpa, ast);
    defer gpa.free(members);
    var best: ?Ast.Node.Index = null;
    var best_len: usize = std.math.maxInt(usize);
    for (members) |n| {
        if (!isVarDeclTag(ast.nodeTag(n))) continue;
        const vd = ast.fullVarDecl(n) orelse continue;
        if (vd.ast.init_node == .none) continue;
        const sp = span(ast, n);
        if (offset < sp[0] or offset > sp[1]) continue;
        if (sp[1] - sp[0] < best_len) {
            best = n;
            best_len = sp[1] - sp[0];
        }
    }
    const node = best orelse return null;
    const vd = ast.fullVarDecl(node).?;
    const sp = span(ast, node);
    var out: Block = .{ .arena = .init(gpa), .start_line = lineOf(source, sp[0]), .end_line = lineOf(source, sp[1] -| 1), .fn_path = "", .problem = "" };
    errdefer out.arena.deinit();
    const a = out.arena.allocator();
    out.decl_ref = try declPath(gpa, a, ast, sp, ast.tokenSlice(vd.ast.mut_token + 1));
    return out;
}

pub const Param = struct {
    name: []const u8,
    is_comptime: bool,
    /// The type as written ("type", "u32", "anytype").
    type_text: []const u8,
};

/// A function to call at comptime (see `findFunction`).
pub const Function = struct {
    arena: std.heap.ArenaAllocator,
    /// How the file's scope names it: `run`, `Counter.step`.
    path: []const u8,
    /// 1-based first and last line of the whole declaration (the body is what gets stepped).
    start_line: u32,
    end_line: u32,
    params: []Param,
    /// `fn Pair(comptime A: type, comptime B: type) type`, one line, for prompts.
    signature: []const u8,

    pub fn deinit(self: *Function) void {
        self.arena.deinit();
    }
};

/// The innermost function declaration that contains `offset` (null when none does).
pub fn findFunction(gpa: std.mem.Allocator, source: [:0]const u8, offset: usize) !?Function {
    var ast = try Ast.parse(gpa, source, .{});
    defer ast.deinit(gpa);
    if (ast.errors.len > 0) return null;
    var best: ?Ast.Node.Index = null;
    var best_len: usize = std.math.maxInt(usize);
    var i: u32 = 0;
    while (i < ast.nodes.len) : (i += 1) {
        const n: Ast.Node.Index = @enumFromInt(i);
        if (ast.nodeTag(n) != .fn_decl) continue;
        const sp = span(&ast, n);
        if (offset < sp[0] or offset > sp[1]) continue;
        if (sp[1] - sp[0] < best_len) {
            best = n;
            best_len = sp[1] - sp[0];
        }
    }
    const node = best orelse return null;
    const sp = span(&ast, node);
    var out: Function = .{ .arena = .init(gpa), .path = "", .start_line = lineOf(source, sp[0]), .end_line = lineOf(source, sp[1] -| 1), .params = &.{}, .signature = "" };
    errdefer out.arena.deinit();
    const a = out.arena.allocator();
    var fb: [1]Ast.Node.Index = undefined;
    const fp = ast.fullFnProto(&fb, ast.nodeData(node).node_and_node[0]) orelse return null;
    var params: std.ArrayListUnmanaged(Param) = .empty;
    var it = fp.iterate(&ast);
    while (it.next()) |p| {
        const is_ct = if (p.comptime_noalias) |t| ast.tokenTag(t) == .keyword_comptime else false;
        const name = if (p.name_token) |t| ast.tokenSlice(t) else "_";
        var ty: []const u8 = if (p.anytype_ellipsis3 != null) "anytype" else "";
        if (p.type_expr) |te| {
            const ts = span(&ast, te);
            ty = try a.dupe(u8, source[ts[0]..ts[1]]);
        }
        try params.append(a, .{ .name = try a.dupe(u8, name), .is_comptime = is_ct, .type_text = ty });
    }
    out.params = params.items;
    // The signature: from `fn` to the end of the return type.
    const first = fp.ast.fn_token;
    const last = if (fp.ast.return_type.unwrap()) |rt| ast.lastToken(rt) else ast.lastToken(ast.nodeData(node).node_and_node[0]);
    const sig_end = ast.tokenStart(last) + ast.tokenSlice(last).len;
    var sig: std.ArrayListUnmanaged(u8) = .empty;
    var prev_space = false;
    for (source[ast.tokenStart(first)..sig_end]) |c| {
        const sp_c = c == ' ' or c == '\n' or c == '\t' or c == '\r';
        if (sp_c) {
            if (!prev_space) try sig.append(a, ' ');
            prev_space = true;
        } else {
            try sig.append(a, c);
            prev_space = false;
        }
    }
    out.signature = sig.items;
    // The path: enclosing containers, then the function.
    const Item = struct { start: usize, len: usize, name: []const u8 };
    var items: std.ArrayListUnmanaged(Item) = .empty;
    defer items.deinit(gpa);
    i = 0;
    while (i < ast.nodes.len) : (i += 1) {
        const n: Ast.Node.Index = @enumFromInt(i);
        const nsp = span(&ast, n);
        if (nsp[0] > sp[0] or nsp[1] < sp[1]) continue;
        switch (ast.nodeTag(n)) {
            .simple_var_decl, .global_var_decl, .aligned_var_decl, .local_var_decl => {
                const vd = ast.fullVarDecl(n) orelse continue;
                const init_node = vd.ast.init_node.unwrap() orelse continue;
                switch (ast.nodeTag(init_node)) {
                    .container_decl, .container_decl_trailing, .container_decl_two, .container_decl_two_trailing, .container_decl_arg, .container_decl_arg_trailing => {},
                    else => continue,
                }
                try items.append(gpa, .{ .start = nsp[0], .len = nsp[1] - nsp[0], .name = ast.tokenSlice(vd.ast.mut_token + 1) });
            },
            else => {},
        }
    }
    std.mem.sort(Item, items.items, {}, struct {
        fn less(_: void, x: Item, y: Item) bool {
            return x.len > y.len;
        }
    }.less);
    var path: std.ArrayListUnmanaged(u8) = .empty;
    for (items.items) |item| {
        try path.appendSlice(a, item.name);
        try path.append(a, '.');
    }
    if (fp.name_token) |t| try path.appendSlice(a, ast.tokenSlice(t));
    out.path = path.items;
    return out;
}

/// The text appended to the file so that the compiler evaluates `path(args)` at comptime.
pub fn callSource(gpa: std.mem.Allocator, path: []const u8, args: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "\ncomptime {{\n    _ = {s}({s});\n}}\n", .{ path, std.mem.trim(u8, args, " \t\r\n") });
}

/// The places worth a run arrow in the gutter: top-level `fn main`, and every `comptime { ... }`
/// block (a block, not a `comptime` expression).
pub fn runTargets(gpa: std.mem.Allocator, source: [:0]const u8) ![]Target {
    var ast = try Ast.parse(gpa, source, .{});
    defer ast.deinit(gpa);
    var out: std.ArrayListUnmanaged(Target) = .empty;
    errdefer out.deinit(gpa);
    if (ast.errors.len > 0) return out.toOwnedSlice(gpa);
    for (ast.rootDecls()) |d| {
        if (ast.nodeTag(d) != .fn_decl) continue;
        var fb: [1]Ast.Node.Index = undefined;
        const fp = ast.fullFnProto(&fb, ast.nodeData(d).node_and_node[0]) orelse continue;
        const name_tok = fp.name_token orelse continue;
        if (!std.mem.eql(u8, ast.tokenSlice(name_tok), "main")) continue;
        try out.append(gpa, .{ .line = lineOf(source, ast.tokenStart(ast.firstToken(d))), .kind = .main, .offset = ast.tokenStart(ast.firstToken(d)) });
    }
    // `const table = blk: { ... };` at container level: evaluated at comptime without a keyword.
    {
        const members = try containerMembers(gpa, &ast);
        defer gpa.free(members);
        for (members) |m| {
            if (!isVarDeclTag(ast.nodeTag(m))) continue;
            const vd = ast.fullVarDecl(m) orelse continue;
            const init_node = vd.ast.init_node.unwrap() orelse continue;
            const ft = ast.firstToken(init_node);
            if (ast.tokenTag(ft) == .identifier and ft + 1 < ast.tokens.len and ast.tokenTag(ft + 1) == .colon) {
                try out.append(gpa, .{ .line = lineOf(source, ast.tokenStart(ast.firstToken(m))), .kind = .comptime_block, .offset = ast.tokenStart(ast.firstToken(init_node)) });
            }
        }
    }
    var i: u32 = 0;
    while (i < ast.nodes.len) : (i += 1) {
        const n: Ast.Node.Index = @enumFromInt(i);
        if (ast.nodeTag(n) == .fn_decl) {
            var fb: [1]Ast.Node.Index = undefined;
            const fp = ast.fullFnProto(&fb, ast.nodeData(n).node_and_node[0]) orelse continue;
            const name_tok = fp.name_token orelse continue;
            if (std.mem.eql(u8, ast.tokenSlice(name_tok), "main")) continue; // has its own arrow
            if (!needsComptimeArgs(&ast, fp)) continue;
            try out.append(gpa, .{ .line = lineOf(source, ast.tokenStart(ast.firstToken(n))), .kind = .comptime_fn, .offset = ast.tokenStart(ast.firstToken(n)) });
            continue;
        }
        if (ast.nodeTag(n) != .@"comptime") continue;
        switch (ast.nodeTag(ast.nodeData(n).node)) {
            .block, .block_semicolon, .block_two, .block_two_semicolon => {},
            else => continue,
        }
        try out.append(gpa, .{ .line = lineOf(source, ast.tokenStart(ast.firstToken(n))), .kind = .comptime_block, .offset = ast.tokenStart(ast.firstToken(n)) });
    }
    return out.toOwnedSlice(gpa);
}

/// The text of the synthetic root: it imports `rel_path` (relative to the project root, '/')
/// and references what the block needs.
pub fn rootSource(gpa: std.mem.Allocator, rel_path: []const u8, fn_path: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.print(gpa, "// Made by the zigui IDE for \"Debug comptime\"; deleted when the session ends.\nconst m = @import(\"{s}\");\ncomptime {{\n    _ = m;\n", .{rel_path});
    if (fn_path.len > 0) try out.print(gpa, "    _ = &m.{s};\n", .{fn_path});
    try out.appendSlice(gpa, "}\n");
    return out.toOwnedSlice(gpa);
}

const testing = std.testing;

test "the innermost comptime block is found, with the function it needs" {
    const src =
        \\const util = @import("util.zig");
        \\
        \\pub fn run(n: u32) u32 {
        \\    comptime {
        \\        var k: u32 = 5;
        \\        k += 1;
        \\    }
        \\    return n;
        \\}
        \\
        \\comptime {
        \\    var t: u32 = 0;
        \\    _ = &t;
        \\}
        \\
    ;
    const caret_in_fn = std.mem.indexOf(u8, src, "k += 1").?;
    var b = (try findBlock(testing.allocator, src, caret_in_fn)).?;
    defer b.deinit();
    try testing.expectEqual(@as(u32, 4), b.start_line);
    try testing.expectEqual(@as(u32, 7), b.end_line);
    try testing.expectEqualStrings("run", b.fn_path);
    try testing.expectEqualStrings("", b.problem);

    const caret_top = std.mem.indexOf(u8, src, "var t").?;
    var c = (try findBlock(testing.allocator, src, caret_top)).?;
    defer c.deinit();
    try testing.expectEqual(@as(u32, 11), c.start_line);
    try testing.expectEqual(@as(u32, 14), c.end_line);
    try testing.expectEqualStrings("", c.fn_path);

    const caret_none = std.mem.indexOf(u8, src, "return n").?;
    try testing.expect((try findBlock(testing.allocator, src, caret_none)) == null);

    const root = try rootSource(testing.allocator, "src/lib.zig", b.fn_path);
    defer testing.allocator.free(root);
    try testing.expect(std.mem.indexOf(u8, root, "@import(\"src/lib.zig\")") != null);
    try testing.expect(std.mem.indexOf(u8, root, "_ = &m.run;") != null);
}

test "a block inside a test declaration is recognised" {
    const src =
        \\test "x" {
        \\    comptime {
        \\        _ = 1;
        \\    }
        \\}
        \\comptime {
        \\    _ = 2;
        \\}
        \\
    ;
    var t = (try findBlock(testing.allocator, src, std.mem.indexOf(u8, src, "_ = 1").?)).?;
    defer t.deinit();
    try testing.expect(t.in_test);
    try testing.expectEqualStrings("", t.fn_path);
    var c = (try findBlock(testing.allocator, src, std.mem.indexOf(u8, src, "_ = 2").?)).?;
    defer c.deinit();
    try testing.expect(!c.in_test);
}

test "methods of types are reached by their path; private and generic functions are explained" {
    const src =
        \\pub const Counter = struct {
        \\    pub fn step(self: *Counter) void {
        \\        comptime {
        \\            _ = 1;
        \\        }
        \\        _ = self;
        \\    }
        \\};
        \\fn hidden() void {
        \\    comptime { _ = 2; }
        \\}
        \\pub fn gen(comptime T: type, x: T) T {
        \\    comptime { _ = 3; }
        \\    return x;
        \\}
        \\
    ;
    var m = (try findBlock(testing.allocator, src, std.mem.indexOf(u8, src, "_ = 1").?)).?;
    defer m.deinit();
    try testing.expectEqualStrings("Counter.step", m.fn_path);
    try testing.expectEqualStrings("", m.problem);

    var h = (try findBlock(testing.allocator, src, std.mem.indexOf(u8, src, "_ = 2").?)).?;
    defer h.deinit();
    try testing.expect(std.mem.indexOf(u8, h.problem, "pub") != null);

    var g = (try findBlock(testing.allocator, src, std.mem.indexOf(u8, src, "_ = 3").?)).?;
    defer g.deinit();
    try testing.expect(std.mem.indexOf(u8, g.problem, "comptime") != null);
}

test "run targets: main and comptime blocks, not comptime expressions" {
    const src =
        \\const x = comptime 1 + 2;
        \\comptime {
        \\    _ = 1;
        \\}
        \\pub fn main() void {
        \\    comptime {
        \\        _ = 2;
        \\    }
        \\    const y = comptime x;
        \\    _ = y;
        \\}
        \\fn other() void {}
        \\
    ;
    const t = try runTargets(testing.allocator, src);
    defer testing.allocator.free(t);
    try testing.expectEqual(@as(usize, 3), t.len);
    try testing.expectEqual(TargetKind.main, t[0].kind);
    try testing.expectEqual(@as(u32, 5), t[0].line);
    try testing.expectEqual(@as(u32, 2), t[1].line);
    try testing.expectEqual(@as(u32, 6), t[2].line);
}

test "findFunction: path, parameters, signature and lines; comptime functions get an arrow" {
    const src =
        \\pub const Box = struct {
        \\    pub fn Of(comptime T: type, n: usize) type {
        \\        return [n]T;
        \\    }
        \\};
        \\fn plain(x: u32) u32 {
        \\    return x;
        \\}
        \\
    ;
    var f = (try findFunction(testing.allocator, src, std.mem.indexOf(u8, src, "return [n]T").?)).?;
    defer f.deinit();
    try testing.expectEqualStrings("Box.Of", f.path);
    try testing.expectEqual(@as(u32, 2), f.start_line);
    try testing.expectEqual(@as(u32, 4), f.end_line);
    try testing.expectEqual(@as(usize, 2), f.params.len);
    try testing.expect(f.params[0].is_comptime);
    try testing.expectEqualStrings("T", f.params[0].name);
    try testing.expectEqualStrings("type", f.params[0].type_text);
    try testing.expect(!f.params[1].is_comptime);
    try testing.expectEqualStrings("fn Of(comptime T: type, n: usize) type", f.signature);
    const call = try callSource(testing.allocator, f.path, " u8, 3 ");
    defer testing.allocator.free(call);
    try testing.expect(std.mem.indexOf(u8, call, "_ = Box.Of(u8, 3);") != null);
    // Only the function with comptime parameters (or returning `type`) has an arrow.
    const t = try runTargets(testing.allocator, src);
    defer testing.allocator.free(t);
    try testing.expectEqual(@as(usize, 1), t.len);
    try testing.expectEqual(TargetKind.comptime_fn, t[0].kind);
    try testing.expectEqual(@as(u32, 2), t[0].line);
}

test "a container-level constant with a labeled-block initializer is a comptime context with an arrow" {
    const src =
        \\const n = 100;
        \\
        \\const seq = blk: {
        \\    var total: u32 = 0;
        \\    for (0..n) |i| total += @intCast(i);
        \\    break :blk total;
        \\};
        \\
        \\const Config = struct {
        \\    const table = blk: {
        \\        break :blk 1;
        \\    };
        \\};
        \\pub fn main() void {
        \\    const local = blk: {
        \\        break :blk 2;
        \\    };
        \\    _ = local;
        \\}
        \\
    ;
    var b = (try findBlock(testing.allocator, src, std.mem.indexOf(u8, src, "total += ").?)).?;
    defer b.deinit();
    try testing.expectEqualStrings("seq", b.decl_ref);
    try testing.expectEqual(@as(u32, 3), b.start_line);
    try testing.expectEqual(@as(u32, 7), b.end_line);
    var c = (try findBlock(testing.allocator, src, std.mem.indexOf(u8, src, "break :blk 1").?)).?;
    defer c.deinit();
    try testing.expectEqualStrings("Config.table", c.decl_ref);
    // A plain `const n = 100;` also counts (its initializer is evaluated at comptime too), a local does not.
    var d = (try findBlock(testing.allocator, src, 8)).?;
    defer d.deinit();
    try testing.expectEqualStrings("n", d.decl_ref);
    try testing.expect((try findBlock(testing.allocator, src, std.mem.indexOf(u8, src, "break :blk 2").?)) == null);
    // Arrows: the two container-level labeled blocks, not the local one.
    const t = try runTargets(testing.allocator, src);
    defer testing.allocator.free(t);
    var blocks: usize = 0;
    for (t) |x| if (x.kind == .comptime_block) {
        blocks += 1;
    };
    try testing.expectEqual(@as(usize, 2), blocks);
}
