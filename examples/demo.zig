//! Demo: an IDE-style layout with working buttons. Layout pass, hit-testing,
//! events, widget state blocks, software renderer, and SDL3 shim together.
//!
//! Run:  zig build demo
//!
//!   Header buttons: "+ Card" adds a card, "- Card" removes one, "Sidebar"
//!   toggles the sidebar. Sidebar rows are flat buttons; click one to select it.
//!   The filter field narrows the sidebar as you type (Enter selects the first
//!   match). Tab / Shift+Tab move focus; Enter or Space activate a focused button.
//!
//!   Commands and shortcuts (the header buttons show theirs):
//!     Ctrl+N add card, Ctrl+D remove card, Ctrl+K Ctrl+X remove all cards,
//!     F3 frame-time overlay, Ctrl+B toggle sidebar, Ctrl+F focus the filter, Ctrl+T switch theme
//!     (an alternative theme with its own button painter and colors),
//!     Up / Down move through the files while focus is in the sidebar (panel
//!     scope), Esc clears the filter while it has focus (widget scope).
//!   Text uses system fonts (stb_truetype); override with ZIGUI_FONT / ZIGUI_MONO_FONT.
//!
//! Env (for headless checks, with SDL_VIDEODRIVER=dummy):
//!   ZIGUI_SCRIPT="move 100 20;click 60 20"   feed input after the first frame:
//!       move X Y | click X Y | press X Y | type TEXT | key [ctrl+][shift+]NAME | wait MS
//!   ZIGUI_SCREENSHOT=out.png                 write a PNG of the final frame and exit

const std = @import("std");
const zigui = @import("zigui");
const sdl = @import("zigui_sdl");
const stb = @import("zigui_stb");
const gpu = @import("zigui_gpu");

const Color = zigui.Color;
const Length = zigui.Length;
const Edges = zigui.style.Edges;
const Handle = zigui.Handle;
const Ui = zigui.Ui;
const Button = zigui.Button;

fn rgb(hex: u24) Color {
    return Color.rgb(@truncate(hex >> 16), @truncate(hex >> 8), @truncate(hex));
}

const background = rgb(0x1e1f22);
const card_palette = [_]u24{ 0x2f6f4f, 0x7a4b2a, 0x5a3f8a, 0x2a5f7a, 0x8a3f5a, 0x6a7a2a };
const max_cards = 8;

const SidebarItem = struct { app: *App, index: usize };

const App = struct {
    ui: *Ui,
    body: Handle = Handle.invalid,
    sidebar: Handle = Handle.invalid,
    cards: Handle = Handle.invalid,
    card_count: usize = 0,
    sidebar_visible: bool = true,
    selected: usize = 0,
    items: [9]*Button = undefined,
    item_ctx: [9]SidebarItem = undefined,
    clicks: u32 = 0,
    status: ?*zigui.Label = null,
    filter: ?*zigui.TextField = null,
    buttons: [3]*Button = undefined,
    names: [9][]const u8 = undefined,
    paths: [9][]const u8 = undefined,
    editor: ?*zigui.CodeEditor = null,
    language: *const zigui.syntax.Language = &zigui.syntax.plain,
    io: std.Io = undefined,
    gpa: std.mem.Allocator = undefined,
    last_status: [160]u8 = undefined,
    last_status_len: usize = 0,
    base_theme: zigui.Theme = .{},
    alt_theme: zigui.Theme = .{},
    alt_active: bool = false,
    card_serial: usize = 0,

    fn addNode(self: *App, parent: Handle, style: zigui.Style, visual: zigui.tree.Visual) !Handle {
        const h = try self.ui.tree.create(.{ .style = style, .visual = visual });
        try self.ui.tree.appendChild(parent, h);
        return h;
    }
};

fn addCard(a: *App) !void {
    const col = card_palette[a.card_serial % card_palette.len];
    const card = try a.addNode(a.cards, .{ .grow = 1, .padding = Edges.all(14) }, .{ .background = rgb(col), .radius = 12 });
    a.card_serial += 1;
    a.card_count += 1;
    var buf: [32]u8 = undefined;
    const name = std.fmt.bufPrint(&buf, "Card {d}", .{a.card_serial}) catch "Card";
    _ = try a.ui.add(zigui.Label, card, .{ .text = name, .size = 18, .color = Color.white });
}

/// Load the file behind sidebar row `index` into the editor.
fn openFile(a: *App, index: usize) void {
    const ed = a.editor orelse return;
    // Memory-mapped and indexed in the background: opens instantly at any size.
    ed.openFile(a.io, a.paths[index]) catch |err| {
        std.log.warn("could not open {s}: {s}", .{ a.paths[index], @errorName(err) });
        return;
    };
    a.language = zigui.syntax.languageForPath(a.paths[index]);
    ed.setLanguage(a.language) catch {};
}

fn onSelectItem(ctx: *SidebarItem, _: *zigui.Event) void {
    const a = ctx.app;
    a.clicks += 1;
    a.items[a.selected].setVariant(.flat);
    a.selected = ctx.index;
    a.items[a.selected].setVariant(.primary);
    openFile(a, a.selected);
}

// ---- commands (shared by shortcuts and buttons) ----

fn cmdAddCard(a: *App, _: *zigui.Event) void {
    a.clicks += 1;
    if (a.card_count < max_cards) addCard(a) catch {};
}

fn cmdRemoveCard(a: *App, _: *zigui.Event) void {
    a.clicks += 1;
    if (a.card_count == 0) return;
    _ = a.ui.tree.destroySubtree(a.ui.tree.get(a.cards).?.last_child);
    a.card_count -= 1;
}

fn cmdClearCards(a: *App, _: *zigui.Event) void {
    a.clicks += 1;
    while (a.card_count > 0) {
        _ = a.ui.tree.destroySubtree(a.ui.tree.get(a.cards).?.last_child);
        a.card_count -= 1;
    }
}

fn cmdToggleSidebar(a: *App, _: *zigui.Event) void {
    a.clicks += 1;
    a.sidebar_visible = !a.sidebar_visible;
    a.ui.setHidden(a.sidebar, !a.sidebar_visible);
}

/// An alternative button look: flat, square, with an accent bar along the bottom.
fn flatButtonPainter(pc: *zigui.PaintCtx, b: *const Button) zigui.paint_ctx.Error!void {
    const c = b.colors();
    const bg = if (!b.props.enabled) c.disabled else if (b.out.pressed) c.pressed else if (b.out.hovered) c.hover else c.normal;
    try pc.list.fillRect(pc.rect, zigui.draw_list.Paint.solid(bg));
    const bar: zigui.geometry.Rect = .{ .x = pc.rect.x, .y = pc.rect.bottom() - 3, .w = pc.rect.w, .h = 3 };
    try pc.list.fillRect(bar, zigui.draw_list.Paint.solid(if (b.out.focus_visible) b.ui.theme.focus_ring else rgb(0xf0a030)));
    pc.text_color = if (b.props.enabled) c.text else c.text_disabled;
}

fn cmdSwitchTheme(a: *App, _: *zigui.Event) void {
    a.alt_active = !a.alt_active;
    a.ui.setTheme(if (a.alt_active) a.alt_theme else a.base_theme);
}

fn cmdToggleStats(a: *App, _: *zigui.Event) void {
    a.ui.show_stats = !a.ui.show_stats;
    a.ui.tree.markDirty(a.ui.tree.root, .{ .paint = true });
}

fn cmdFocusFilter(a: *App, _: *zigui.Event) void {
    if (a.filter) |f| a.ui.setFocus(f.node);
}

/// Esc in the filter: clear it, or leave it if it is already empty.
fn cmdClearFilter(a: *App, _: *zigui.Event) void {
    const f = a.filter orelse return;
    if (f.text().len == 0) {
        a.ui.setFocus(null);
        return;
    }
    f.setText("") catch return;
    applyFilter(a);
}

fn moveSelection(a: *App, step: isize) void {
    var i: isize = @intCast(a.selected);
    const n: isize = @intCast(a.items.len);
    while (true) {
        i += step;
        if (i < 0 or i >= n) return;
        if (!a.ui.tree.get(a.items[@intCast(i)].node).?.flags.hidden) break;
    }
    a.items[a.selected].setVariant(.flat);
    a.selected = @intCast(i);
    a.items[a.selected].setVariant(.primary);
    a.ui.setFocus(a.items[a.selected].node);
    a.clicks += 1;
    openFile(a, a.selected);
}

fn cmdNextFile(a: *App, _: *zigui.Event) void {
    moveSelection(a, 1);
}

fn cmdPrevFile(a: *App, _: *zigui.Event) void {
    moveSelection(a, -1);
}

fn setupCommands(a: *App) !void {
    const ui = a.ui;
    _ = try ui.registerCommand("cards.add", .{ .title = "+ Card", .run = .bind(a, cmdAddCard) });
    _ = try ui.registerCommand("cards.remove", .{ .title = "- Card", .run = .bind(a, cmdRemoveCard) });
    _ = try ui.registerCommand("cards.clear", .{ .title = "Clear cards", .run = .bind(a, cmdClearCards) });
    _ = try ui.registerCommand("view.sidebar", .{ .title = "Sidebar", .run = .bind(a, cmdToggleSidebar) });
    _ = try ui.registerCommand("view.stats", .{ .title = "Frame stats", .run = .bind(a, cmdToggleStats) });
    _ = try ui.registerCommand("view.theme", .{ .title = "Switch theme", .run = .bind(a, cmdSwitchTheme) });
    _ = try ui.registerCommand("filter.focus", .{ .title = "Filter", .run = .bind(a, cmdFocusFilter) });
    _ = try ui.registerCommand("filter.clear", .{ .title = "Clear filter", .run = .bind(a, cmdClearFilter) });
    _ = try ui.registerCommand("file.next", .{ .title = "Next file", .run = .bind(a, cmdNextFile), .repeat = true });
    _ = try ui.registerCommand("file.prev", .{ .title = "Previous file", .run = .bind(a, cmdPrevFile), .repeat = true });

    // App-wide bindings come from keymap text, like a user's keymap file.
    const report = ui.loadKeymap(
        \\ctrl+n = cards.add
        \\ctrl+d = cards.remove
        \\ctrl+k ctrl+x = cards.clear   # a two-key chord
        \\ctrl+b = view.sidebar
        \\ctrl+f = filter.focus
        \\ctrl+t = view.theme
        \\f3 = view.stats
        \\
    );
    if (report.errors > 0) std.log.warn("keymap: {d} bad line(s), first at line {d}", .{ report.errors, report.first_error_line });

    // Scoped bindings need node handles, so they are made in code.
    try ui.bindShortcut("down", "file.next", .panel, a.sidebar);
    try ui.bindShortcut("up", "file.prev", .panel, a.sidebar);
    try ui.bindShortcut("escape", "filter.clear", .widget, a.filter.?.node);

    // Header buttons run the same commands, so they stay in sync with shortcuts.
    const linked = [_][]const u8{ "cards.add", "cards.remove", "view.sidebar" };
    for (a.buttons, linked) |b, name| {
        try b.setCommand(name);
        var buf: [48]u8 = undefined;
        const title = ui.commands.get(ui.commands.find(name).?).?.title;
        var label_buf: [96]u8 = undefined;
        const text = if (ui.shortcutText(name, &buf)) |sc|
            std.fmt.bufPrint(&label_buf, "{s}   {s}", .{ title, sc }) catch title
        else
            title;
        try b.setText(text);
    }
}

fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    return std.ascii.findIgnoreCase(hay, needle) != null;
}

fn applyFilter(a: *App) void {
    const f = a.filter orelse return;
    const needle = f.text();
    for (a.items, a.names) |b, name| a.ui.setHidden(b.node, !containsIgnoreCase(name, needle));
}

fn onFilterChanged(a: *App, _: *zigui.Event) void {
    applyFilter(a);
}

/// Enter in the filter selects the first row that is still visible.
fn onFilterSubmit(a: *App, _: *zigui.Event) void {
    a.clicks += 1;
    for (a.items, 0..) |b, i| {
        if (a.ui.tree.get(b.node).?.flags.hidden) continue;
        a.items[a.selected].setVariant(.flat);
        a.selected = i;
        b.setVariant(.primary);
        openFile(a, i);
        return;
    }
}

fn buildUi(a: *App) !void {
    const ui = a.ui;
    const tree = &ui.tree;
    tree.get(tree.root).?.style = .{ .direction = .column };
    tree.get(tree.root).?.visual = .{ .background = background };

    // Icons: bitmaps registered once, then used by any button or label.
    var art: [64 * 64 * 4]u8 = undefined;
    makeIcon(&art);
    const logo = try ui.addIcon(&art, 64, 64);

    // Header.
    const header = try a.addNode(tree.root, .{
        .direction = .row,
        .height = Length.px(44),
        .padding = Edges.xy(12, 8),
        .gap = Length.px(8),
        .shrink = 0,
    }, .{ .background = rgb(0x2b2d30) });
    const variants = [_]zigui.button.Variant{ .primary, .normal, .normal };
    const tips = [_][]const u8{ "Add a card to the board", "Remove the last card", "Show or hide the file list" };
    for (&a.buttons, variants, tips) |*slot, variant, tip| {
        slot.* = try ui.add(zigui.Button, header, .{
            .tooltip = tip,
            .style = .{ .padding = Edges.xy(14, 0), .shrink = 0 },
            .variant = variant,
        });
    }
    _ = try ui.add(zigui.Label, header, .{ .text = "zigui", .icon = logo, .icon_size = 20, .style = .{ .shrink = 0 } });
    _ = try a.addNode(header, .{ .grow = 1 }, .{});
    a.filter = try ui.add(zigui.TextField, header, .{
        .style = .{ .width = .px(220), .padding = Edges.xy(8, 0), .shrink = 0 },
        .placeholder = "Filter files...",
        .on_change = .bind(a, onFilterChanged),
        .on_submit = .bind(a, onFilterSubmit),
    });
    _ = try ui.add(zigui.Button, header, .{
        .style = .{ .padding = Edges.xy(14, 0), .shrink = 0 },
        .text = "Disabled",
        .icon = logo,
        .enabled = false,
        .tooltip = "Disabled widgets can still explain why",
    });

    // Body.
    a.body = try a.addNode(tree.root, .{
        .direction = .row,
        .grow = 1,
        .padding = Edges.all(8),
        .gap = Length.px(8),
    }, .{});
    a.sidebar = try a.addNode(a.body, .{
        .direction = .column,
        .width = Length.pct(20),
        .min_width = Length.px(150),
        .max_width = Length.px(360),
        .shrink = 0,
        .padding = Edges.all(8),
        .gap = Length.px(4),
    }, .{ .background = rgb(0x2b2d30), .radius = 8 });
    const names = [9][]const u8{ "editor.zig", "piece_table.zig", "document.zig", "code_editor.zig", "layout.zig", "ui.zig", "shortcuts.zig", "demo.zig", "README.md" };
    const paths = [9][]const u8{ "src/editor/editor.zig", "src/editor/piece_table.zig", "src/editor/document.zig", "src/widgets/code_editor.zig", "src/core/layout.zig", "src/core/ui.zig", "src/core/shortcuts.zig", "examples/demo.zig", "README.md" };
    for (0..a.items.len) |i| {
        const indent: f32 = @floatFromInt((i % 3) * 10);
        a.names[i] = names[i];
        a.paths[i] = paths[i];
        a.item_ctx[i] = .{ .app = a, .index = i };
        a.items[i] = try ui.add(zigui.Button, a.sidebar, .{
            .style = .{
                .height = .px(28),
                .shrink = 0,
                .padding = Edges.xy(10, 0),
                .margin = .{ .left = .px(indent) },
            },
            .text = names[i],
            .text_align = .start,
            .variant = if (i == a.selected) .primary else .flat,
            .on_click = .bind(&a.item_ctx[i], onSelectItem),
        });
    }

    const content = try a.addNode(a.body, .{ .direction = .column, .grow = 1, .gap = Length.px(8) }, .{});
    a.cards = try a.addNode(content, .{ .direction = .row, .height = Length.px(120), .gap = Length.px(8), .shrink = 0 }, .{});
    for (0..4) |_| try addCard(a);
    a.editor = try ui.add(zigui.CodeEditor, content, .{ .style = .{ .grow = 1 }, .size = 13 });
    openFile(a, a.selected);

    // Status bar.
    const status_bar = try a.addNode(tree.root, .{ .height = Length.px(24), .shrink = 0, .padding = Edges.xy(10, 0) }, .{ .background = rgb(0x3574f0) });
    a.status = try ui.add(zigui.Label, status_bar, .{
        .style = .{ .grow = 1 },
        .text = "Ready",
        .size = 12,
        .color = Color.white,
    });
}

const Script = struct {
    fn keyByName(name: []const u8) zigui.keys.Key {
        return zigui.keys.parseKey(name) orelse .unknown;
    }

    /// Apply ";"-separated commands to the UI.
    fn run(ui: *Ui, text: []const u8) void {
        var cmds = std.mem.tokenizeScalar(u8, text, ';');
        while (cmds.next()) |cmd| runOne(ui, cmd);
    }

    /// Apply one command (the main loop draws a frame between commands).
    fn runOne(ui: *Ui, cmd: []const u8) void {
        {
            const sp = std.mem.indexOfScalar(u8, cmd, ' ') orelse return;
            const verb = cmd[0..sp];
            const rest = cmd[sp + 1 ..];
            if (std.mem.eql(u8, verb, "type")) {
                ui.textInput(rest);
            } else if (std.mem.eql(u8, verb, "key")) {
                var mods: zigui.keys.Mods = .{};
                var parts = std.mem.splitScalar(u8, rest, '+');
                var last: []const u8 = "";
                while (parts.next()) |p| {
                    if (std.mem.eql(u8, p, "ctrl")) {
                        mods.ctrl = true;
                    } else if (std.mem.eql(u8, p, "shift")) {
                        mods.shift = true;
                    } else if (std.mem.eql(u8, p, "alt")) {
                        mods.alt = true;
                    } else {
                        last = p;
                    }
                }
                const k = keyByName(last);
                ui.key(k, mods, true, false);
                ui.key(k, mods, false, false);
            } else {
                var nums = std.mem.tokenizeScalar(u8, rest, ' ');
                const x = std.fmt.parseFloat(f32, nums.next() orelse return) catch return;
                const y = std.fmt.parseFloat(f32, nums.next() orelse return) catch return;
                if (std.mem.eql(u8, verb, "move")) {
                    ui.pointerMove(x, y);
                } else if (std.mem.eql(u8, verb, "click")) {
                    ui.pointerMove(x, y);
                    ui.pointerButtonEx(x, y, 1, true, 1);
                    ui.pointerButtonEx(x, y, 1, false, 1);
                } else if (std.mem.eql(u8, verb, "press")) {
                    ui.pointerMove(x, y);
                    ui.pointerButtonEx(x, y, 1, true, 1);
                }
            }
        }
    }
};

/// A window icon drawn in code: a blue rounded square with a white "Z".
fn makeIcon(pixels: *[64 * 64 * 4]u8) void {
    for (0..64) |y| for (0..64) |x| {
        const xi: i32 = @intCast(x);
        const yi: i32 = @intCast(y);
        const cx = @max(12 - xi, xi - 51, 0);
        const cy = @max(12 - yi, yi - 51, 0);
        const bar = x >= 18 and x < 46 and ((y >= 16 and y < 23) or (y >= 41 and y < 48));
        const slash = y >= 23 and y < 41 and x + y >= 58 and x + y < 68;
        const alpha: u8 = if (cx * cx + cy * cy <= 144) 255 else 0;
        pixels[(y * 64 + x) * 4 ..][0..4].* = if (bar or slash) .{ 255, 255, 255, 255 } else .{ 0x35, 0x74, 0xf0, alpha };
    };
}

/// Shows software frames in the SDL window.
const WindowPresenter = struct {
    window: *sdl.Window,

    fn present(ctx: ?*anyopaque, rgba: []const u8, w: u32, h: u32) zigui.render_backend.Error!void {
        const self: *WindowPresenter = @ptrCast(@alignCast(ctx.?));
        self.window.present(rgba, w, h) catch return error.PresentFailed;
    }

    fn presenter(self: *WindowPresenter) zigui.software_backend.Presenter {
        return .{ .ctx = self, .present = present };
    }
};

fn clipGet(_: ?*anyopaque, gpa: std.mem.Allocator) ?[]u8 {
    return sdl.clipboardGet(gpa);
}

fn clipSet(_: ?*anyopaque, text: []const u8) void {
    sdl.clipboardSet(text);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    sdl.setAppId("zigui demo", "0.1.0", "org.zigui.demo");
    try sdl.init();
    defer sdl.quit();

    // ZIGUI_RENDERER=gpu draws with the SDL3 GPU backend instead of the software one.
    const use_gpu = std.mem.eql(u8, init.environ_map.get("ZIGUI_RENDERER") orelse "software", "gpu");
    var window = (if (use_gpu) sdl.Window.createGpu("zigui demo", 960, 600) else sdl.Window.create("zigui demo", 960, 600)) catch |err| {
        std.log.err("could not create window: {s} ({s})", .{ @errorName(err), sdl.lastError() });
        return err;
    };
    defer window.destroy();
    var icon: [64 * 64 * 4]u8 = undefined;
    makeIcon(&icon);
    window.setIcon(&icon, 64, 64) catch std.log.info("window icon not taken: {s}", .{sdl.lastError()});

    var ui = try Ui.init(gpa);
    ui.clock = sdl.ticksNs;
    ui.wake = sdl.wake;
    defer ui.deinit();

    // Fonts: the file bytes and StbFont structs must outlive the Ui.
    const ui_bytes = stb.loadFirst(io, gpa, init.environ_map.get("ZIGUI_FONT"), &stb.ui_font_candidates);
    defer if (ui_bytes) |b| gpa.free(b);
    const mono_bytes = stb.loadFirst(io, gpa, init.environ_map.get("ZIGUI_MONO_FONT"), &stb.mono_font_candidates);
    defer if (mono_bytes) |b| gpa.free(b);
    var ui_font: stb.StbFont = undefined;
    var mono_font: stb.StbFont = undefined;
    if (ui_bytes) |bytes| {
        try ui_font.init(bytes, 0);
        _ = try ui.addFont(ui_font.backend());
        if (mono_bytes) |mb| {
            try mono_font.init(mb, 0);
            ui.theme.mono_font = try ui.addFont(mono_font.backend());
        }
    } else {
        std.log.warn("no UI font found (set ZIGUI_FONT=/path/to/font.ttf); text will not be drawn", .{});
    }
    ui.clipboard = .{ .get = clipGet, .set = clipSet };
    var state: App = .{ .ui = &ui, .io = io, .gpa = gpa };
    state.base_theme = ui.theme;
    state.alt_theme = ui.theme;
    state.alt_theme.button_painter = flatButtonPainter;
    state.alt_theme.corner_radius = 0;
    state.alt_theme.font_size = 15;
    state.alt_theme.button_colors[0].normal = rgb(0x5a4a38);
    state.alt_theme.button_colors[0].hover = rgb(0x6e5a44);
    state.alt_theme.button_colors[1].normal = rgb(0xb8541f);
    state.alt_theme.button_colors[1].hover = rgb(0xd06428);
    state.alt_theme.field.border_focus = rgb(0xf0a030);
    state.alt_theme.editor.background = rgb(0x1a1612);
    state.alt_theme.editor.current_line = rgb(0x26201a);
    state.alt_theme.editor.syntax[@backingInt(zigui.syntax.TokenKind.keyword)] = rgb(0xf0a030);
    try buildUi(&state);
    try setupCommands(&state);

    // Highlighted code emits one glyph run per token color change, so the
    // list needs room: a full screen of code is a few thousand commands.
    const commands = try gpa.alloc(zigui.draw_list.Command, 32768);
    defer gpa.free(commands);
    const glyphs = try gpa.alloc(zigui.draw_list.Glyph, 65536);
    defer gpa.free(glyphs);
    var list = zigui.DrawList.init(commands, glyphs);
    var prewarmed_scale: f32 = 0;

    var presenter: WindowPresenter = .{ .window = &window };
    var software_renderer: ?zigui.software_backend.SoftwareBackend = null;
    defer if (software_renderer) |*r| r.deinit();
    var gpu_renderer: ?*gpu.GpuBackend = null;
    defer if (gpu_renderer) |g| g.destroy();
    const backend = if (use_gpu) blk: {
        gpu_renderer = try gpu.GpuBackend.create(gpa, .{ .window = window.handle });
        std.log.info("renderer: sdl gpu ({s})", .{gpu_renderer.?.driver()});
        break :blk gpu_renderer.?.backend();
    } else blk: {
        software_renderer = try zigui.software_backend.SoftwareBackend.init(gpa, presenter.presenter());
        break :blk software_renderer.?.backend();
    };

    var force = true; // first frame, resize, or expose: redraw even if the tree is clean
    var last_frame_ms: u64 = 0; // expose events that follow our own present would loop forever (Wayland)

    const screenshot = init.environ_map.get("ZIGUI_SCREENSHOT");
    var script = std.mem.tokenizeScalar(u8, init.environ_map.get("ZIGUI_SCRIPT") orelse "", ';');
    var frames_drawn: u32 = 0;

    var text_input_on = false;
    var running = true;

    var lastFocused = ui.tree.focused;

    while (running) {
        _ = ui.tick(sdl.ticks());
        // Settle widget state from last iteration's input, then refresh the
        // status text from it (so it never lags a keystroke behind).
        ui.update();

        if (!lastFocused.eql(ui.tree.focused)) {
            lastFocused = ui.tree.focused;
            std.debug.print("Focused: {}\n", .{lastFocused});
        }

        if (state.status) |st| {
            const ed = state.editor.?;
            var sbuf: [160]u8 = undefined;
            const msg = std.fmt.bufPrint(&sbuf, "{s} ({s})   Ln {d}, Col {d}{s}   |   {d} lines   |   {d} cursor(s)   |   {d} cards   |   {d} clicks", .{
                state.names[state.selected],
                state.language.name,
                ed.out.caret_line + 1,
                ed.out.caret_column + 1,
                if (ed.out.modified) "   (modified)" else "",
                ed.out.line_count,
                ed.out.selection_count,
                state.card_count,
                state.clicks,
            }) catch "";
            if (!std.mem.eql(u8, msg, state.last_status[0..state.last_status_len])) {
                @memcpy(state.last_status[0..msg.len], msg);
                state.last_status_len = msg.len;
                try st.setText(msg);
                var tbuf: [96]u8 = undefined;
                const title = std.mem.printSentinel(&tbuf, "zigui demo - {s}{s}", .{ state.names[state.selected], if (ed.out.modified) " *" else "" }, 0) catch "zigui demo";
                window.setTitle(title);
            }
        }
        ui.update();
        if (force or ui.isDirty()) {
            const px = window.pixelSize();
            const scale = window.scale();
            if (scale != prewarmed_scale) {
                // Rasterize common glyphs up front so first draw does not stall.
                prewarmed_scale = scale;
                for (0..ui.text.fonts.items.len) |f| {
                    ui.text.prewarmAscii(@intCast(f), ui.theme.font_size * scale);
                    ui.text.prewarmAscii(@intCast(f), 13 * scale);
                }
            }
            try ui.renderFrame(backend, &list, .{ .pixel_w = px.w, .pixel_h = px.h, .scale = scale, .clear = background });
            force = false;
            last_frame_ms = sdl.ticks();
            frames_drawn += 1;
        }
        ui.endFrame();

        // Headless mode: after the first frame has laid things out, feed the
        // scripted input, then let the loop redraw once more and finish.
        if (screenshot != null) {
            if (script.next()) |cmd| {
                const verb = std.mem.trim(u8, cmd, " ");
                if (std.mem.startsWith(u8, verb, "wait ")) {
                    // Jump the UI clock ahead so timers (tooltips) fire.
                    _ = ui.tick(ui.now_ms + (std.fmt.parseInt(u64, verb[5..], 10) catch 0));
                } else Script.runOne(&ui, cmd);
                continue;
            }
            const path = screenshot.?;
            const img = try backend.readback(gpa);
            defer img.deinit(gpa);
            const png = try zigui.png.encodeRgba(gpa, img.rgba, img.width, img.height);
            defer gpa.free(png);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = png });
            {
                const sm = ui.stats.summary();
                std.log.info("frames {d}: avg {d:.2} ms, max {d:.2} ms, avg cmds {d}, missed {d}", .{ sm.frames, @as(f64, @floatFromInt(sm.avg_total_ns)) / 1e6, @as(f64, @floatFromInt(sm.max_total_ns)) / 1e6, sm.avg_commands, sm.missed });
            }
            {
                var u: u64 = 0;
                var l: u64 = 0;
                var bl: u64 = 0;
                var sb: u64 = 0;
                var h: u64 = 0;
                const n = ui.stats.len();
                for (0..n) |i| {
                    const f = ui.stats.recent(i).?;
                    u += f.update_ns;
                    l += f.layout_ns;
                    bl += f.build_ns;
                    sb += f.submit_ns;
                    h += f.handler_ns;
                }
                const d = @as(f64, @floatFromInt(@max(n, 1))) * 1e6;
                std.log.info("per frame (ms): update {d:.3} layout {d:.3} build {d:.3} submit {d:.3} handlers {d:.3}", .{ @as(f64, @floatFromInt(u)) / d, @as(f64, @floatFromInt(l)) / d, @as(f64, @floatFromInt(bl)) / d, @as(f64, @floatFromInt(sb)) / d, @as(f64, @floatFromInt(h)) / d });
            }
            std.log.info("wrote {s}: {d}x{d}, {d} frames drawn, {d} clicks, {d} cards", .{
                path, img.width, img.height, frames_drawn, state.clicks, state.card_count,
            });
            return;
        }

        // Platform sync: IME/text input follows the focused text field, and the
        // mouse cursor follows what is under the pointer.
        if (ui.textInputRect()) |r| {
            if (!text_input_on) sdl.startTextInput(&window);
            text_input_on = true;
            sdl.setTextInputArea(&window, r.x, r.y, r.w, r.h);
        } else if (text_input_on) {
            sdl.stopTextInput(&window);
            text_input_on = false;
        }
        sdl.setUiCursor(ui.cursor());

        // Sleep until input, or until the caret next needs to blink.
        const timeout: i32 = if (ui.nextWakeMs()) |ms| @intCast(ms) else -1;
        var ev = sdl.waitEvent(timeout);
        _ = ui.tick(sdl.ticks()); // time as of this input, for chord timeouts and blinking
        while (ev) |e| : (ev = sdl.pollEvent()) {
            switch (e.data) {
                .quit, .close_requested => running = false,
                .resized => force = true,
                .expose => if (sdl.ticks() -% last_frame_ms > 100) {
                    force = true;
                },
                .mouse_move => |m| ui.pointerMove(m.x, m.y),
                .mouse_button => |m| ui.pointerButtonEx(m.x, m.y, @backingInt(m.button), m.down, m.clicks),
                .mouse_wheel => |m| ui.wheel(m.px, m.py, m.x, m.y),
                .pointer_left => ui.pointerLeft(),
                .focus_lost => ui.pointerCancel(),
                .text_input => |t| ui.textInput(t.bytes[0..t.len]),
                .text_editing => |t| ui.textEditing(t.bytes[0..t.len], t.cursor),
                .key => |k| {
                    const used = ui.keyHandled(k.key, k.mods, k.down, k.repeat);
                    // Escape that nothing used: leave a focused widget, else quit.
                    if (k.down and k.key == .escape and !used) {
                        if (ui.focused() != null) ui.setFocus(null) else running = false;
                    }
                },
            }
        }
    }
}
