//! Which declarations of a file are worth asking zigct about. A file-level `const NAME = init;`
//! is a probe: its expression is just `NAME`, evaluated in the file's own scope, so the answer is
//! what the compiler made of it (the layout of `const Pair32 = Pair(u32);`, the value of
//! `const table = blk: {...};`). No process in here; `comptime_query` asks.
//!
//!     const list = try find(gpa, source);     // sorted by position
//!     defer free(gpa, list);
//!     if (at(list, caret_offset)) |p| ...     // the probe whose name the caret is on
//!
//! **Which.** Constants (not `var`, not functions, not tests) whose initializer is not an
//! `@import`/`@cImport`/`@embedFile` (those answer nothing a reader wants). A plain
//! `const A = struct {...}` is a probe too (its layout and offsets are facts the source does not
//! show); `kind` says what the initializer looks like so callers can rank or hide: a call or
//! block is the interesting case ("generated").

const std = @import("std");
const Ast = std.zig.Ast;

pub const Kind = enum {
    /// `Pair(u32)`, `std.ArrayList(u8)`, `f()`: something computed.
    call,
    /// `struct {...}`, `enum {...}`, `union {...}`, `opaque {...}`: written out.
    container,
    /// A labeled block or other expression.
    other,
};

pub const Probe = struct {
    /// The declaration's name, also the expression to ask about.
    name: []const u8,
    /// Byte range of the name in the source.
    start: u32,
    end: u32,
    /// 1-based line of the name.
    line: u32,
    kind: Kind,
    is_pub: bool,
};

pub fn free(gpa: std.mem.Allocator, list: []Probe) void {
    gpa.free(list);
}

/// `name` slices point into `source`: keep it alive as long as the list.
pub fn find(gpa: std.mem.Allocator, source: [:0]const u8) ![]Probe {
    var ast = try Ast.parse(gpa, source, .{});
    defer ast.deinit(gpa);
    var out: std.ArrayListUnmanaged(Probe) = .empty;
    errdefer out.deinit(gpa);
    // A file that does not parse has no trustworthy declarations: ask about nothing.
    if (ast.errors.len > 0) return out.toOwnedSlice(gpa);

    var line: u32 = 1;
    var line_at: usize = 0;
    for (ast.rootDecls()) |node| {
        const decl = ast.fullVarDecl(node) orelse continue;
        if (!std.mem.eql(u8, ast.tokenSlice(decl.ast.mut_token), "const")) continue;
        const init = decl.ast.init_node.unwrap() orelse continue;
        const kind = classify(&ast, init) orelse continue;
        const name_tok = decl.ast.mut_token + 1;
        const start = ast.tokenStart(name_tok);
        const name = ast.tokenSlice(name_tok);
        if (std.mem.eql(u8, name, "_")) continue;
        // Declarations come in source order, so count lines incrementally.
        for (source[line_at..start]) |c| {
            if (c == '\n') line += 1;
        }
        line_at = start;
        try out.append(gpa, .{
            .name = name,
            .start = @intCast(start),
            .end = @intCast(start + name.len),
            .line = line,
            .kind = kind,
            .is_pub = decl.visib_token != null,
        });
    }
    return out.toOwnedSlice(gpa);
}

fn classify(ast: *const Ast, init: Ast.Node.Index) ?Kind {
    switch (ast.nodeTag(init)) {
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
            const name = ast.tokenSlice(ast.nodeMainToken(init));
            for ([_][]const u8{ "@import", "@cImport", "@embedFile" }) |skip| {
                if (std.mem.eql(u8, name, skip)) return null;
            }
            return .call;
        },
        .call_one, .call_one_comma, .call, .call_comma => return .call,
        .container_decl,
        .container_decl_trailing,
        .container_decl_two,
        .container_decl_two_trailing,
        .container_decl_arg,
        .container_decl_arg_trailing,
        .tagged_union,
        .tagged_union_trailing,
        .tagged_union_two,
        .tagged_union_two_trailing,
        .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing,
        => return .container,
        else => return .other,
    }
}

/// The probe whose name covers `offset` (a caret on it or just after its last letter).
pub fn at(list: []const Probe, offset: usize) ?Probe {
    for (list) |p| {
        if (offset >= p.start and offset <= p.end) return p;
    }
    return null;
}

const testing = std.testing;

test "file-level constants are probes; imports, functions, variables and tests are not" {
    const src =
        \\const std = @import("std");
        \\const Pair32 = Pair(u32);
        \\pub const Cfg = struct { a: u8 };
        \\const table = blk: { break :blk 3; };
        \\var counter: u32 = 0;
        \\const List = std.ArrayList(u8);
        \\fn Pair(comptime T: type) type { return struct { a: T }; }
        \\test "x" {}
        \\const n = 6 * 7;
        \\const _ = 1;
    ;
    const list = try find(testing.allocator, src);
    defer free(testing.allocator, list);
    try testing.expectEqual(@as(usize, 5), list.len);
    try testing.expectEqualStrings("Pair32", list[0].name);
    try testing.expectEqual(Kind.call, list[0].kind);
    try testing.expectEqual(@as(u32, 2), list[0].line);
    try testing.expectEqual(Kind.container, list[1].kind);
    try testing.expect(list[1].is_pub);
    try testing.expectEqual(Kind.other, list[2].kind);
    try testing.expectEqualStrings("List", list[3].name);
    try testing.expectEqual(@as(u32, 6), list[3].line);
    try testing.expectEqualStrings("n", list[4].name);
}

test "at finds the probe under the caret, and a file that does not parse has none" {
    const src = "const A = f();\nconst B = g();\n";
    const list = try find(testing.allocator, src);
    defer free(testing.allocator, list);
    try testing.expectEqualStrings("A", at(list, 6).?.name);
    try testing.expectEqualStrings("A", at(list, 7).?.name);
    try testing.expect(at(list, 9) == null);
    try testing.expectEqualStrings("B", at(list, 21).?.name);
    const bad = try find(testing.allocator, "const A = ;;; (");
    defer free(testing.allocator, bad);
    try testing.expectEqual(@as(usize, 0), bad.len);
}
