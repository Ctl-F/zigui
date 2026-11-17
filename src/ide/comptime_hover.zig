//! Hover for comptime-generated declarations: when the pointer rests on the name of a file-level
//! constant that zigct has answered about (`comptime_service`), the tooltip says what the compiler
//! made of it: kind, size, alignment, layout and the fields with their offsets, or the value, or
//! the compile error. It only reads the service's store; it never starts a run (the analysis is
//! asked for explicitly in `on_demand` mode).
//!
//!     var h: Hover = .{ .gpa = gpa, .docs = docs, .project = &project, .service = &app.comptime_service };
//!     try hover.addProvider(h.provider());

const std = @import("std");
const hover_mod = @import("../widgets/hover.zig");
const facts = @import("comptime_facts.zig");
const service = @import("comptime_service.zig");
const documents = @import("documents.zig");
const project_mod = @import("project.zig");
const probes_mod = @import("comptime_probes.zig");
const settings = @import("settings.zig");
const CodeEditor = @import("../widgets/code_editor.zig").CodeEditor;
const Decoration = @import("../widgets/code_editor.zig").Decoration;

/// Decoration owner of the underlines (see `mark`).
pub const deco_owner = 6;

const max_fields = 12;

pub const Hover = struct {
    gpa: std.mem.Allocator,
    docs: *documents.Documents,
    project: *const project_mod.Project,
    /// Pointer to the app's (lazily created) service.
    service: *?*service.Service,
    /// The setting (`comptime.analysis`): nothing is offered when it is `off`.
    mode: *const settings.ComptimeMode,

    pub fn provider(self: *Hover) hover_mod.HoverProvider {
        return hover_mod.HoverProvider.bind(self, hover);
    }

    fn hover(self: *Hover, req: *const hover_mod.HoverRequest, out: *hover_mod.Lines) void {
        if (self.mode.* == .off) return;
        const doc = for (self.docs.docs.items) |d| {
            if (d.editor == req.editor) break d;
        } else return;
        if (!std.mem.endsWith(u8, doc.path, ".zig")) return;
        const abs = self.project.absPath(self.gpa, doc.path) catch return;
        defer self.gpa.free(abs);
        if (self.service.*) |svc| {
            if (svc.lookup(abs, req.word)) |hit| return describe(req.word, hit.entry, hit.fresh, out);
            if (svc.busy()) {
                if (self.isProbe(req)) out.add("comptime: analyzing...");
                return;
            }
        }
        // Not answered yet: say so for names that can be, and how to ask.
        if (self.isProbe(req)) out.add("comptime: not analyzed yet (Zig > Comptime: Analyze File)");
    }

    /// Is the word under the pointer a file-level constant, so analysis has something to say about it?
    fn isProbe(self: *Hover, req: *const hover_mod.HoverRequest) bool {
        const core = req.editor.core();
        const text = core.doc.textAlloc(self.gpa, 0, core.doc.len()) catch return false;
        defer self.gpa.free(text);
        const src = self.gpa.dupeSentinel(u8, text, 0) catch return false;
        defer self.gpa.free(src);
        const list = probes_mod.find(self.gpa, src) catch return false;
        defer probes_mod.free(self.gpa, list);
        for (list) |p| {
            if (std.mem.eql(u8, p.name, req.word)) return true;
        }
        return false;
    }
};

/// Underline the names of `source` (the text of `abs`, shown in `ed`) that have answers: teal when
/// fresh, grey when the file changed since. Replaces the earlier underlines of this feature.
pub fn mark(gpa: std.mem.Allocator, svc: *service.Service, ed: *CodeEditor, abs: []const u8, source: [:0]const u8) void {
    const list = probes_mod.find(gpa, source) catch return;
    defer probes_mod.free(gpa, list);
    var decos: std.ArrayListUnmanaged(Decoration) = .empty;
    defer decos.deinit(gpa);
    for (list) |p| {
        const hit = svc.lookup(abs, p.name) orelse continue;
        decos.append(gpa, .{ .start = p.start, .end = p.end, .kind = if (hit.fresh) .comptime_fact else .comptime_stale }) catch return;
    }
    if (decos.items.len == 0) ed.clearDecorations(deco_owner) else ed.setDecorations(deco_owner, decos.items) catch {};
}

/// The tooltip lines for one answer.
pub fn describe(name: []const u8, entry: *const facts.Entry, fresh: bool, out: *hover_mod.Lines) void {
    const f = entry.fact;
    var buf: [400]u8 = undefined;
    const stale: []const u8 = if (fresh) "" else " (out of date: the file changed since; analyze again)";
    switch (f.kind) {
        .failed => out.add(std.fmt.bufPrint(&buf, "comptime error in {s}: {s}{s}", .{ name, f.text[0..@min(f.text.len, 250)], stale }) catch "comptime error"),
        .value => out.add(std.fmt.bufPrint(&buf, "comptime: {s} = {s}{s}", .{ f.name, f.text[0..@min(f.text.len, 250)], stale }) catch "comptime value"),
        .unknown => {},
        .type => {
            const head = std.fmt.bufPrint(&buf, "comptime: {s} {s}", .{ f.type_kind, f.name }) catch "comptime type";
            out.add(head);
            if (f.size != 0 or f.alignment != 0) {
                var b2: [200]u8 = undefined;
                out.add(std.fmt.bufPrint(&b2, "{d} bytes, align {d}, {s} layout{s}", .{ f.size, f.alignment, f.layout, stale }) catch "");
            } else if (stale.len > 0) out.add(std.mem.trim(u8, stale, " "));
            for (f.fields[0..@min(f.fields.len, max_fields)]) |fl| {
                var b3: [300]u8 = undefined;
                const off: []const u8 = if (fl.offset) |o| std.fmt.bufPrint(b3[200..], " @{d}", .{o}) catch "" else "";
                out.add(std.fmt.bufPrint(b3[0..200], "  {s}: {s}{s}{s}", .{ fl.name, fl.type_name, off, if (fl.has_default) " = default" else "" }) catch "");
            }
            if (f.fields.len > max_fields) {
                var b4: [60]u8 = undefined;
                out.add(std.fmt.bufPrint(&b4, "  ... {d} more fields", .{f.fields.len - max_fields}) catch "");
            }
        },
    }
}

const testing = std.testing;

test "describe: a struct lists size, layout and fields with offsets; a failure shows the message" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var list: std.ArrayListUnmanaged([]const u8) = .empty;
    var lines: hover_mod.Lines = .{ .arena = arena.allocator(), .list = &list };

    const fields = [_]facts.Field{
        .{ .name = "a", .type_name = "u32", .offset = 0 },
        .{ .name = "b", .type_name = "u8", .offset = 4, .has_default = true },
    };
    var e: facts.Entry = .{ .arena = undefined, .fact = .{ .kind = .type, .name = "Pair(u32)", .type_kind = "struct", .size = 8, .alignment = 4, .layout = "auto", .fields = &fields }, .deps = &.{}, .files = &.{} };
    describe("P", &e, true, &lines);
    try testing.expectEqual(@as(usize, 4), list.items.len);
    try testing.expectEqualStrings("comptime: struct Pair(u32)", list.items[0]);
    try testing.expectEqualStrings("8 bytes, align 4, auto layout", list.items[1]);
    try testing.expectEqualStrings("  a: u32 @0", list.items[2]);
    try testing.expectEqualStrings("  b: u8 @4 = default", list.items[3]);

    list.clearRetainingCapacity();
    e.fact = .{ .kind = .failed, .text = "zero" };
    describe("E", &e, false, &lines);
    try testing.expect(std.mem.startsWith(u8, list.items[0], "comptime error in E: zero (out of date"));
}
