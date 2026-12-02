//! Paint pass: walks the laid-out tree and emits draw commands.
//!
//! Per node, in order: its `Visual` (plain containers use this), then its
//! painter (`Node.paint_hook`, which widgets install to run the theme's
//! painter), then its text, then its children in sibling order. Nodes flagged
//! `clip_children` clip everything after their own box. The painter can recolor
//! the text through the `PaintCtx`.
//!
//! The list is always rebuilt in full (the renderer redraws only damaged areas;
//! see `damage.zig`), but a subtree rooted at a repaint boundary (`NodeFlags.
//! repaint_boundary`: code editors and canvases set it) is recorded once and
//! replayed, translated, until something inside it is dirty. See `Cache`.

const std = @import("std");
const Handle = @import("handle.zig").Handle;
const Tree = @import("tree.zig").Tree;
const DrawList = @import("draw_list.zig").DrawList;
const Paint = @import("draw_list.zig").Paint;
const Color = @import("geometry.zig").Color;
const Rect = @import("geometry.zig").Rect;
const layout_mod = @import("layout.zig");
const PaintCtx = @import("paint_ctx.zig").PaintCtx;

pub const Error = @import("paint_ctx.zig").Error;

/// Rebuild `list` from `tree`, with no caching. Resets the list first.
pub fn build(tree: *Tree, list: *DrawList) Error!void {
    list.reset();
    try paintNode(tree, tree.root, 0, 0, list, null, null);
}

/// Like `build`, replaying clean repaint-boundary subtrees from `cache`.
pub fn buildCached(tree: *Tree, list: *DrawList, cache: *Cache) Error!void {
    list.reset();
    cache.beginFrame(tree);
    try paintNode(tree, tree.root, 0, 0, list, cache, null);
}

const Command = draw_list.Command;
const Glyph = draw_list.Glyph;
const draw_list = @import("draw_list.zig");

/// Recorded draw commands for repaint-boundary subtrees, kept as drawn (window
/// coordinates) with the origin they were drawn at: replayed at the same origin
/// they are bit-identical, and elsewhere they are moved by the difference.
/// Buffers grow to what the subtree needs and are then reused, so steady-state
/// frames do not allocate.
pub const Cache = struct {
    gpa: std.mem.Allocator,
    entries: std.AutoHashMapUnmanaged(u64, Entry) = .empty,
    /// Subtrees replayed / re-recorded since `beginFrame`.
    hits: u32 = 0,
    misses: u32 = 0,

    const Entry = struct {
        cmds: std.ArrayListUnmanaged(Command) = .empty,
        glyphs: std.ArrayListUnmanaged(Glyph) = .empty,
        ox: f32 = 0,
        oy: f32 = 0,
        w: f32 = 0,
        h: f32 = 0,
        valid: bool = false,
    };

    pub fn init(gpa: std.mem.Allocator) Cache {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Cache) void {
        var it = self.entries.valueIterator();
        while (it.next()) |e| {
            e.cmds.deinit(self.gpa);
            e.glyphs.deinit(self.gpa);
        }
        self.entries.deinit(self.gpa);
    }

    fn key(h: Handle) u64 {
        return (@as(u64, h.index) << 32) | h.generation;
    }

    fn fromKey(k: u64) Handle {
        return .{ .index = @intCast(k >> 32), .generation = @intCast(k & 0xffff_ffff) };
    }

    /// Reset the counters and drop entries of nodes that no longer exist.
    fn beginFrame(self: *Cache, tree: *Tree) void {
        self.hits = 0;
        self.misses = 0;
        var stale: [16]u64 = undefined;
        var n: usize = 0;
        var it = self.entries.iterator();
        while (it.next()) |kv| {
            if (n == stale.len) break;
            if (!tree.isValid(fromKey(kv.key_ptr.*))) {
                stale[n] = kv.key_ptr.*;
                n += 1;
            }
        }
        for (stale[0..n]) |k| {
            if (self.entries.fetchRemove(k)) |kv| {
                var e = kv.value;
                e.cmds.deinit(self.gpa);
                e.glyphs.deinit(self.gpa);
            }
        }
    }

    pub fn count(self: *const Cache) usize {
        return self.entries.count();
    }
};

fn shift(r: Rect, dx: f32, dy: f32) Rect {
    return .{ .x = r.x + dx, .y = r.y + dy, .w = r.w, .h = r.h };
}

fn shiftPaint(p: draw_list.Paint, dx: f32, dy: f32) draw_list.Paint {
    return switch (p) {
        .linear_gradient => |g| .{ .linear_gradient = shiftGradient(g, dx, dy) },
        .radial_gradient => |g| .{ .radial_gradient = shiftGradient(g, dx, dy) },
        else => p,
    };
}

fn shiftGradient(g: anytype, dx: f32, dy: f32) @TypeOf(g) {
    var out = g;
    out.from = .{ .x = g.from.x + dx, .y = g.from.y + dy };
    out.to = .{ .x = g.to.x + dx, .y = g.to.y + dy };
    return out;
}

/// `cmd` moved by (dx, dy). Glyph runs keep their `offset` (the caller fixes it
/// up) and only their bounds move.
fn translate(cmd: Command, dx: f32, dy: f32) Command {
    return switch (cmd) {
        .fill_rect => |f| .{ .fill_rect = .{ .rect = shift(f.rect, dx, dy), .paint = shiftPaint(f.paint, dx, dy) } },
        .stroke_rect => |s| blk: {
            var o = s;
            o.rect = shift(s.rect, dx, dy);
            o.paint = shiftPaint(s.paint, dx, dy);
            break :blk .{ .stroke_rect = o };
        },
        .fill_rounded_rect => |f| blk: {
            var o = f;
            o.rect = shift(f.rect, dx, dy);
            o.paint = shiftPaint(f.paint, dx, dy);
            break :blk .{ .fill_rounded_rect = o };
        },
        .line => |l| blk: {
            var o = l;
            o.from = .{ .x = l.from.x + dx, .y = l.from.y + dy };
            o.to = .{ .x = l.to.x + dx, .y = l.to.y + dy };
            o.paint = shiftPaint(l.paint, dx, dy);
            break :blk .{ .line = o };
        },
        .push_clip => |r| .{ .push_clip = shift(r, dx, dy) },
        .glyph_run => |g| blk: {
            var o = g;
            o.bounds = shift(g.bounds, dx, dy);
            break :blk .{ .glyph_run = o };
        },
        .mono_run => |m| blk: {
            var o = m;
            o.bounds = shift(m.bounds, dx, dy);
            o.first_x += dx;
            o.baseline_y += dy;
            break :blk .{ .mono_run = o };
        },
        .image => |im| blk: {
            var o = im;
            o.rect = shift(im.rect, dx, dy);
            break :blk .{ .image = o };
        },
        .pop_clip, .push_opacity, .pop_opacity => cmd,
    };
}

/// Append `entry`'s commands to `list`, moved by (dx, dy).
fn replay(list: *DrawList, entry: *const Cache.Entry, dx: f32, dy: f32) Error!void {
    for (entry.cmds.items) |c| {
        var cmd = if (dx == 0 and dy == 0) c else translate(c, dx, dy);
        switch (cmd) {
            .push_clip => |r| try list.pushClip(r),
            .pop_clip => _ = try list.popClip(),
            .push_opacity => |o| try list.pushOpacity(o),
            .pop_opacity => _ = try list.popOpacity(),
            .glyph_run => |*g| {
                const src = entry.glyphs.items[g.offset..][0..g.count];
                if (list.glyph_len + src.len > list.glyphs.len) return error.GlyphBufferFull;
                const at = list.glyph_len;
                for (src, list.glyphs[at .. at + src.len]) |s, *d| d.* = if (dx == 0 and dy == 0) s else .{ .id = s.id, .x = s.x + dx, .y = s.y + dy };
                list.glyph_len += src.len;
                g.offset = @intCast(at);
                try list.push(cmd);
            },
            .mono_run => |*m| {
                // Cell ids only: nothing in the side array moves with the run.
                const src = entry.glyphs.items[m.offset..][0..m.count];
                if (list.glyph_len + src.len > list.glyphs.len) return error.GlyphBufferFull;
                const at = list.glyph_len;
                @memcpy(list.glyphs[at .. at + src.len], src);
                list.glyph_len += src.len;
                m.offset = @intCast(at);
                try list.push(cmd);
            },
            else => try list.push(cmd),
        }
    }
}

/// Copy what was appended to `list` since (`c0`, `g0`) into `entry`, drawn with
/// its origin at (ox, oy).
fn record(cache: *Cache, entry: *Cache.Entry, list: *const DrawList, c0: usize, g0: usize, ox: f32, oy: f32, w: f32, h: f32) Error!void {
    entry.valid = false;
    entry.cmds.clearRetainingCapacity();
    entry.glyphs.clearRetainingCapacity();
    try entry.cmds.ensureTotalCapacity(cache.gpa, list.len - c0);
    try entry.glyphs.ensureTotalCapacity(cache.gpa, list.glyph_len - g0);
    for (list.commands[c0..list.len]) |c| {
        var cmd = c;
        if (cmd == .glyph_run) cmd.glyph_run.offset -= @intCast(g0);
        if (cmd == .mono_run) cmd.mono_run.offset -= @intCast(g0);
        entry.cmds.appendAssumeCapacity(cmd);
    }
    entry.glyphs.appendSliceAssumeCapacity(list.glyphs[g0..list.glyph_len]);
    entry.ox = ox;
    entry.oy = oy;
    entry.w = w;
    entry.h = h;
    entry.valid = true;
}

/// How far outside a clipping ancestor a node may be and still be painted
/// (shadows and focus rings are drawn a little beyond a node's rectangle).
const cull_margin: f32 = 32;

/// Draw `h` and its subtree. `clip` is the innermost clipping ancestor's
/// rectangle (window coordinates) within the recording being made, or null:
/// a node entirely outside it cannot be seen and is skipped, so a scroll view
/// holding thousands of rows paints only the ones in view. (Absolutely
/// positioned nodes are never skipped, as they can sit anywhere.)
fn paintNode(tree: *Tree, h: Handle, ox: f32, oy: f32, list: *DrawList, cache: ?*Cache, clip: ?Rect) Error!void {
    const node = tree.get(h) orelse return;
    if (node.flags.hidden) return;

    const abs: Rect = .{ .x = ox + node.rect.x, .y = oy + node.rect.y, .w = node.rect.w, .h = node.rect.h };
    if (clip) |c| {
        if (node.style.position != .absolute and
            (abs.x > c.x + c.w + cull_margin or abs.x + abs.w < c.x - cull_margin or
            abs.y > c.y + c.h + cull_margin or abs.y + abs.h < c.y - cull_margin)) return;
    }

    // A repaint boundary: replay the recording while nothing inside changed.
    if (cache) |c| {
        if (node.flags.repaint_boundary and !Handle.eql(h, tree.root)) {
            const k = Cache.key(h);
            const dirty = node.dirty.needsPaint() or node.dirty.child_paint;
            if (c.entries.getPtr(k)) |e| {
                if (e.valid and !dirty and e.w == abs.w and e.h == abs.h) {
                    try replay(list, e, abs.x - e.ox, abs.y - e.oy);
                    c.hits += 1;
                    return;
                }
            }
            const c0 = list.len;
            const g0 = list.glyph_len;
            // A recording is replayed elsewhere, so it must not depend on the clip around it.
            try paintSubtree(tree, h, node, abs, list, cache, null);
            // (Painting may have added entries for nested boundaries, so look up again.)
            const gop = try c.entries.getOrPut(c.gpa, k);
            if (!gop.found_existing) gop.value_ptr.* = .{};
            const entry = gop.value_ptr;
            try record(c, entry, list, c0, g0, abs.x, abs.y, abs.w, abs.h);
            c.misses += 1;
            return;
        }
    }
    try paintSubtree(tree, h, node, abs, list, cache, clip);
}

fn intersect(a: Rect, b: Rect) Rect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @min(a.x + a.w, b.x + b.w);
    const y1 = @min(a.y + a.h, b.y + b.h);
    return .{ .x = x0, .y = y0, .w = @max(x1 - x0, 0), .h = @max(y1 - y0, 0) };
}

fn paintSubtree(tree: *Tree, h: Handle, node: *@import("tree.zig").Node, abs: Rect, list: *DrawList, cache: ?*Cache, clip: ?Rect) Error!void {
    var pc: PaintCtx = .{ .list = list, .rect = abs };
    try pc.box(node.visual);

    const clip_on = node.flags.clip_children;
    if (clip_on) try list.pushClip(abs);
    // The painter draws the node's own commands; it may recolor the text.
    if (node.paint_hook) |hook| try hook.run(hook.ctx, &pc);
    var lead: f32 = 0;
    if (node.icon) |icon| lead = try paintIcon(icon, node.text, node.style.padding, &pc);
    if (node.text) |block| try paintText(block, node.style.padding, lead, &pc);
    var it = tree.children(h);
    const child_clip: ?Rect = if (clip_on) (if (clip) |c| intersect(c, abs) else abs) else clip;
    while (it.next()) |c| try paintNode(tree, c, abs.x - node.scroll_x, abs.y - node.scroll_y, list, cache, child_clip);
    if (node.overlay_hook) |hook| try hook.run(hook.ctx, &pc);
    if (clip_on) _ = try list.popClip();
}

/// Draw a node's icon at the start of its icon-and-text group and return how
/// far the text moves right. The group is aligned like the text (an icon alone
/// is centered).
fn paintIcon(icon: @import("tree.zig").NodeIcon, text: ?*const @import("../text/block.zig").TextBlock, padding: @import("style.zig").Edges, pc: *const PaintCtx) Error!f32 {
    const pad = layout_mod.resolveEdges(padding, null);
    const content_w = @max(pc.rect.w - pad.l - pad.r, 0);
    const content_h = @max(pc.rect.h - pad.t - pad.b, 0);
    const text_w: f32 = if (text) |t| t.width else 0;
    const lead = icon.width + (if (text_w > 0) icon.gap else 0);
    const free = content_w - lead - text_w;
    const dx: f32 = if (text == null or text_w == 0) @max(free / 2, 0) else switch (text.?.align_x) {
        .start => 0,
        .center => @max(free / 2, 0),
        .end => @max(free, 0),
    };
    if (!Handle.eql(icon.slot.texture, Handle.invalid)) {
        var tint: Color = .white;
        if (icon.follow_text) tint = pc.text_color orelse (if (text) |t| t.color else Color.white);
        tint.a = @intCast(@as(u16, tint.a) * pc.icon_alpha / 255);
        try pc.list.image(.{
            // Whole logical pixels keep small artwork crisp at 1x.
            .rect = .{ .x = @round(pc.rect.x + pad.l + dx), .y = @round(pc.rect.y + pad.t + (content_h - icon.height) / 2), .w = icon.width, .h = icon.height },
            .texture = icon.slot.texture,
            .tint = tint,
        });
    }
    return lead;
}

/// Draw a node's text block in its content box: vertically centered, aligned
/// horizontally per the block. Text wider than the box is clipped to it.
/// Colors come from the painter's overrides, else from the block.
fn paintText(block: *const @import("../text/block.zig").TextBlock, padding: @import("style.zig").Edges, lead: f32, pc: *const PaintCtx) Error!void {
    const list = pc.list;
    const abs = pc.rect;
    const decor = block.decor;
    if (block.glyphs.len == 0 and !decor.sel_on and !decor.caret_on and !decor.ul_on) return;
    const pad = layout_mod.resolveEdges(padding, null);
    const content: Rect = .{
        .x = abs.x + pad.l,
        .y = abs.y + pad.t,
        .w = @max(abs.w - pad.l - pad.r, 0),
        .h = @max(abs.h - pad.t - pad.b, 0),
    };
    const free = content.w - lead - block.width;
    const dx: f32 = switch (block.align_x) {
        .start => 0,
        .center => @max(free / 2, 0),
        .end => @max(free, 0),
    };
    const gap = block.line_height - block.ascent - block.descent;
    const baseline = content.y + (content.h - block.line_height) / 2 + gap / 2 + block.ascent;
    const origin_x = content.x + lead + dx - decor.scroll_x;
    const line_top = content.y + (content.h - block.line_height) / 2;
    const bounds: Rect = .{ .x = origin_x, .y = baseline - block.ascent, .w = block.width, .h = block.line_height };

    const clip = lead + block.width > content.w or decor.active();
    if (clip) try list.pushClip(content);
    if (decor.sel_on and decor.sel_x1 > decor.sel_x0) {
        try list.fillRect(.{ .x = origin_x + decor.sel_x0, .y = line_top, .w = decor.sel_x1 - decor.sel_x0, .h = block.line_height }, Paint.solid(pc.selection_color));
    }
    if (block.glyphs.len > 0) {
        try list.glyphRunAt(bounds, block.glyphs, .{ .x = origin_x, .y = baseline }, pc.text_color orelse block.color, block.font, block.size, block.subpixel);
    }
    if (decor.ul_on and decor.ul_x1 > decor.ul_x0) {
        try list.fillRect(.{ .x = origin_x + decor.ul_x0, .y = baseline + 2, .w = decor.ul_x1 - decor.ul_x0, .h = 1 }, Paint.solid(pc.text_color orelse block.color));
    }
    if (decor.caret_on) {
        // Whole logical pixels keep the caret crisp at 1x.
        try list.fillRect(.{ .x = @round(origin_x + decor.caret_x), .y = line_top, .w = 1, .h = block.line_height }, Paint.solid(pc.caret_color));
    }
    if (clip) _ = try list.popClip();
}

test "paints backgrounds in tree order with absolute coordinates" {
    const Layout = @import("layout.zig").Layout;
    const Length = @import("length.zig").Length;

    var tree = try Tree.init(std.testing.allocator);
    defer tree.deinit();
    var layout = Layout.init(std.testing.allocator);
    defer layout.deinit();

    tree.get(tree.root).?.visual.background = Color.white;
    const panel = try tree.create(.{ .style = .{ .width = Length.px(100), .height = Length.px(50), .padding = .all(10) } });
    try tree.appendChild(tree.root, panel);
    tree.get(panel).?.visual.background = Color.rgb(1, 2, 3);
    const inner = try tree.create(.{ .style = .{ .grow = 1 } });
    try tree.appendChild(panel, inner);
    tree.get(inner).?.visual = .{ .background = Color.rgb(9, 9, 9), .radius = 4 };

    try layout.run(&tree, .{ .w = 300, .h = 200 });

    var cmds: [16]@import("draw_list.zig").Command = undefined;
    var list = DrawList.init(&cmds, &.{});
    try build(&tree, &list);
    const items = list.items();
    try std.testing.expectEqual(@as(usize, 3), items.len);
    try std.testing.expectEqual(@as(f32, 300), items[0].fill_rect.rect.w);
    try std.testing.expectEqual(@as(f32, 100), items[1].fill_rect.rect.w);
    try std.testing.expectEqual(@as(f32, 10), items[2].fill_rounded_rect.rect.x); // panel x + padding
    try std.testing.expectEqual(@as(f32, 80), items[2].fill_rounded_rect.rect.w);
    try std.testing.expectEqual(@as(f32, 4), items[2].fill_rounded_rect.radii[0]);
}

test "clip_children brackets the subtree" {
    var tree = try Tree.init(std.testing.allocator);
    defer tree.deinit();
    tree.get(tree.root).?.flags.clip_children = true;
    const c = try tree.create(.{ .visual = .{ .background = .{ .r = 1, .g = 1, .b = 1, .a = 255 } } });
    try tree.appendChild(tree.root, c);

    var cmds: [16]@import("draw_list.zig").Command = undefined;
    var list = DrawList.init(&cmds, &.{});
    try build(&tree, &list);
    try std.testing.expect(list.isBalanced());
    try std.testing.expectEqual(@as(usize, 3), list.items().len); // push, fill, pop
}

/// Equality for draw commands and glyphs that tolerates the rounding a move
/// introduces (floats within 1/1000 px).
pub fn approxEql(a: anytype, b: anytype) bool {
    const T = @TypeOf(a);
    switch (@typeInfo(T)) {
        .float => return @abs(a - b) <= 1e-3,
        .@"struct" => |s| {
            inline for (s.field_names) |n| if (!approxEql(@field(a, n), @field(b, n))) return false;
            return true;
        },
        .@"union" => {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            switch (a) {
                inline else => |payload, tag| return approxEql(payload, @field(b, @tagName(tag))),
            }
        },
        .array => {
            for (a, b) |x, y| if (!approxEql(x, y)) return false;
            return true;
        },
        .optional => {
            if (a == null or b == null) return a == null and b == null;
            return approxEql(a.?, b.?);
        },
        else => return std.meta.eql(a, b),
    }
}
