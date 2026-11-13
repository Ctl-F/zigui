//! The Performance panel: how much memory the IDE uses (the process, the heap counted at the
//! allocator, and each open text buffer) and how long its frames take.
//!
//!     const sp = try StatsPanel.create(&ui, parent, io, docs, .{ .counting = &counting, .frames = &frames, .dock = dock, .panel = stats_dock_panel });
//!     defer sp.destroy();
//!     sp.poll();           // every loop iteration; it refreshes twice a second, only while on screen
//!
//! The numbers come from `stats.zig`. A buffer's size is an estimate from container capacities:
//! its text and line indexes, the change log, and the undo/redo history. A memory-mapped file
//! (opened read-only because it is large) is listed apart, since it is the OS's page cache, not
//! heap. Highlighting, folding and decorations are not counted per buffer; they are in the
//! allocator total.
//!
//! IDE-level code: it builds on `Documents`, `TreeView` and `Dock`.

const std = @import("std");
const Handle = @import("../core/handle.zig").Handle;
const Ui = @import("../core/ui.zig").Ui;
const event = @import("../core/event.zig");
const Style = @import("../core/style.zig").Style;
const Edges = @import("../core/style.zig").Edges;
const Length = @import("../core/length.zig").Length;
const tree_view = @import("../widgets/tree_view.zig");
const TreeView = tree_view.TreeView;
const Label = @import("../widgets/label.zig").Label;
const dock_mod = @import("../widgets/dock.zig");
const documents = @import("documents.zig");
const stats = @import("stats.zig");

pub const Options = struct {
    style: Style = .{},
    counting: ?*const stats.CountingAllocator = null,
    frames: ?*const stats.FrameStats = null,
    /// The panel's dock and tab, so refreshing stops while it is not on screen.
    dock: ?*const dock_mod.Dock = null,
    panel: ?*const dock_mod.Panel = null,
    refresh_ms: u64 = 500,
};

const Row = struct { index: usize, heap: usize };

pub const StatsPanel = struct {
    gpa: std.mem.Allocator,
    ui: *Ui,
    io: std.Io,
    node: Handle,
    docs: *documents.Documents,
    opts: Options,
    process: *Label,
    heap: *Label,
    buffers_sum: *Label,
    frame: *Label,
    list: *TreeView,
    timer: ?@import("../core/ui.zig").TimerId = null,

    pub fn create(ui: *Ui, parent: Handle, io: std.Io, docs: *documents.Documents, opts: Options) !*StatsPanel {
        const self = try ui.gpa.create(StatsPanel);
        errdefer ui.gpa.destroy(self);
        var style = opts.style;
        style.direction = .column;
        if (std.meta.eql(style.padding, .{})) style.padding = Edges.all(6);
        style.gap = Length.px(4);
        if (style.grow == 0) style.grow = 1;
        const node = try ui.tree.create(.{ .style = style, .role = .panel });
        errdefer _ = ui.tree.destroySubtree(node);
        try ui.tree.appendChild(parent, node);
        try ui.tree.setLabel(node, "Performance");
        const lbl: Style = .{ .shrink = 0 };
        const process = try ui.add(Label, node, .{ .text = "", .style = lbl });
        const heap = try ui.add(Label, node, .{ .text = "", .style = lbl });
        const frame = try ui.add(Label, node, .{ .text = "", .style = lbl });
        const sum = try ui.add(Label, node, .{ .text = "", .style = lbl });
        const list = try ui.add(TreeView, node, .{ .style = .{ .grow = 1 }, .label = "Memory per open buffer", .activate_toggles = false });
        self.* = .{ .gpa = ui.gpa, .ui = ui, .io = io, .node = node, .docs = docs, .opts = opts, .process = process, .heap = heap, .buffers_sum = sum, .frame = frame, .list = list };
        self.refresh();
        return self;
    }

    pub fn destroy(self: *StatsPanel) void {
        if (self.timer) |t| self.ui.cancelTimer(t);
        _ = self.ui.tree.destroySubtree(self.node);
        self.gpa.destroy(self);
    }

    fn showing(self: *const StatsPanel) bool {
        const d = self.opts.dock orelse return true;
        const p = self.opts.panel orelse return true;
        return d.isShowing(p);
    }

    /// Call every loop iteration: starts the refresh when the panel is on screen (however it got
    /// there: a command, a click on its tab, a restored layout) and does nothing while it is not.
    pub fn poll(self: *StatsPanel) void {
        if (self.timer == null and self.showing()) self.start();
    }

    /// Begin the periodic refresh (harmless if already running).
    pub fn start(self: *StatsPanel) void {
        self.refresh();
        if (self.timer != null) return;
        self.timer = self.ui.setTimer(self.opts.refresh_ms, event.Callback.bind(self, onTimer)) catch null;
    }

    fn onTimer(self: *StatsPanel, _: *event.Event) void {
        self.timer = null;
        // Not on screen: stop (and cost nothing, not even a wake-up) until shown again.
        if (!self.showing()) return;
        self.refresh();
        self.timer = self.ui.setTimer(self.opts.refresh_ms, event.Callback.bind(self, onTimer)) catch null;
    }

    fn setLine(label: *Label, comptime fmt: []const u8, args: anytype) void {
        var buf: [256]u8 = undefined;
        label.setText(std.fmt.bufPrint(&buf, fmt, args) catch "") catch {};
    }

    pub fn refresh(self: *StatsPanel) void {
        var a: [32]u8 = undefined;
        var b: [32]u8 = undefined;
        if (stats.residentBytes(self.io)) |rss| {
            setLine(self.process, "Process memory (resident): {s}", .{stats.fmtBytes(&a, rss)});
        } else setLine(self.process, "Process memory (resident): not available on this system", .{});
        if (self.opts.counting) |ca| {
            setLine(self.heap, "IDE heap (counted at the allocator): {s} in use, peak {s}, {d} allocations so far", .{
                stats.fmtBytes(&a, ca.live.load(.monotonic)), stats.fmtBytes(&b, ca.peak.load(.monotonic)), ca.allocs.load(.monotonic),
            });
        } else setLine(self.heap, "IDE heap: not counted", .{});
        if (self.opts.frames) |fs| {
            const s = fs.summary();
            if (s.count == 0) {
                setLine(self.frame, "Frames: none drawn yet", .{});
            } else {
                const ms = struct {
                    fn f(ns: u64) f64 {
                        return @as(f64, @floatFromInt(ns)) / 1e6;
                    }
                }.f;
                setLine(self.frame, "Frame time (last {d}): last {d:.2} ms, average {d:.2}, 95th percentile {d:.2}, max {d:.2}; worst ever {d:.2}; {d} frames drawn",
                    .{ s.count, ms(s.last_ns), ms(s.avg_ns), ms(s.p95_ns), ms(s.max_ns), ms(fs.worst_ns), fs.frames });
            }
        }
        self.rebuildBuffers();
    }

    fn rebuildBuffers(self: *StatsPanel) void {
        var rows: std.ArrayListUnmanaged(Row) = .empty;
        defer rows.deinit(self.gpa);
        var total: usize = 0;
        var mapped: usize = 0;
        for (self.docs.docs.items, 0..) |d, i| {
            const core = d.editor.core();
            const h = core.heapBytes();
            total += h;
            mapped += core.doc.table.mappedBytes();
            rows.append(self.gpa, .{ .index = i, .heap = h }) catch return;
        }
        std.mem.sort(Row, rows.items, {}, struct {
            fn more(_: void, x: Row, y: Row) bool {
                return x.heap > y.heap;
            }
        }.more);
        var a: [32]u8 = undefined;
        var b: [32]u8 = undefined;
        setLine(self.buffers_sum, "Open buffers: {d}, {s} on the heap (text, indexes, undo history){s}{s}", .{
            self.docs.docs.items.len, stats.fmtBytes(&a, total),
            if (mapped > 0) ", plus memory-mapped: " else "",
            if (mapped > 0) stats.fmtBytes(&b, mapped) else "",
        });
        self.list.clear();
        for (rows.items) |r| {
            const d = self.docs.docs.items[r.index];
            const core = d.editor.core();
            var t1: [32]u8 = undefined;
            var t2: [32]u8 = undefined;
            var line: [512]u8 = undefined;
            const text = std.fmt.bufPrint(&line, "{s}   heap {s}   text {s}, {d} lines{s}", .{
                d.path,                            stats.fmtBytes(&t1, r.heap),
                stats.fmtBytes(&t2, core.doc.len()), core.doc.lineCount(),
                if (core.doc.table.mappedBytes() > 0) "   (memory-mapped)" else "",
            }) catch d.path;
            _ = self.list.addItem(tree_view.no_item, text) catch return;
        }
    }
};
