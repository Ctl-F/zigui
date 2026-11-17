//! The IDE: a project's files, find in project, tabbed source editors, and the
//! Output panel, all in one dock. This is the workbench's sibling that edits a
//! folder of code instead of one UI document.
//!
//! Run:  zig build ide                     (opens the current folder)
//!       zig-out/bin/ide path/to/project
//!
//! Double-click a file in Files to open it; Ctrl+S saves; Ctrl+F finds in the
//! file, Ctrl+Shift+F finds in the project; F5 runs `zig build run`, Ctrl+B `zig build`, Ctrl+Shift+F6 restarts the IDE (a fresh copy of the executable on the
//! same folder and files), Ctrl+Shift+F5 builds and restarts if the build succeeds, Ctrl+` opens the terminal, and Ctrl+Shift+T
//! `zig build test` (double-click an error in Output to jump to it).
//!
//! Env (headless checks, with SDL_VIDEODRIVER=dummy):
//!   ZIGUI_SCRIPT="open src/main.zig;search needle;sleep 300"   open PATH[:LINE] |
//!       search TEXT | sleep MS | wheel X Y DY | click X Y | type TEXT | key [mods+]NAME
//!   ZIGUI_SCREENSHOT=out.png

const std = @import("std");
const zigui = @import("zigui");
const sdl = @import("zigui_sdl");
const stb = @import("zigui_stb");

const Ui = zigui.Ui;
const ide = zigui.ide;

/// The IDE's key bindings (the `mod` key is Ctrl, or Cmd on macOS); users change them in a keymap file.
const default_bindings = [_][2][]const u8{
    .{ "f5", "debug.start" },
    .{ "mod+f5", "ide.run" },
    .{ "shift+f5", "debug.stop" },
    .{ "f9", "debug.toggle_breakpoint" },
    .{ "shift+f9", "debug.breakpoint_condition" },
    .{ "f10", "debug.step_over" },
    .{ "f11", "debug.step_in" },
    .{ "shift+f11", "debug.step_out" },
    .{ "ctrl+f7", "debug.comptime_here" },
    .{ "ctrl+shift+f7", "debug.comptime_call" },
    .{ "mod+b", "ide.build" },
    .{ "ctrl+shift+f6", "ide.restart" },
    .{ "ctrl+shift+f5", "ide.build_restart" },
    .{ "mod+shift+t", "ide.test" },
    .{ "mod+s", "file.save" },
    .{ "mod+shift+s", "file.save_all" },
    .{ "mod+w", "file.close" },
    .{ "mod+z", "edit.undo" },
    .{ "mod+shift+z", "edit.redo" },
    .{ "mod+x", "edit.cut" },
    .{ "mod+c", "edit.copy" },
    .{ "mod+v", "edit.paste" },
    .{ "mod+a", "edit.select_all" },
    .{ "mod+f", "edit.find" },
    .{ "mod+h", "edit.replace" },
    .{ "mod+shift+f", "project.search" },
    .{ "mod+,", "project.quick_open" },
    .{ "mod+shift+d", "project.search_docs" },
    .{ "f12", "editor.definition" },
    .{ "alt+left", "nav.back" },
    .{ "alt+right", "nav.forward" },
    .{ "f2", "refactor.rename_handler" },
    .{ "mod+`", "view.terminal" },
};

const App = struct {
    /// The menu bar, so on/off settings can show a check mark (`syncMenuChecks`).
    menubar: *zigui.MenuBar = undefined,
    gpa: std.mem.Allocator,
    io: std.Io,
    ui: *Ui,
    project: *ide.Project,
    dock: *zigui.Dock,
    docs: *ide.Documents = undefined,
    files: *ide.FilesPanel = undefined,
    search: *ide.SearchPanel = undefined,
    output: *ide.OutputPanel = undefined,
    status: *zigui.Label = undefined,
    lsp: *ide.lsp_assist.Assist = undefined,
    terminal: *ide.TerminalPanel = undefined,
    designer: *ide.designer.Designer = undefined,
    environ: ?*const std.process.Environ.Map = null,
    /// Settings and keymaps as last read (the strings live in its arena).
    loaded: ide.settings.Loaded = undefined,
    /// The theme's own text size, to go back to when a setting is removed.
    base_font_size: f32 = 14,
    /// The arrangement the IDE started with (before a saved session changed it), for Reset Panel Layout.
    default_layout: []u8 = &.{},
    prompt: *ide.prompt.Prompt = undefined,
    file_dialog: *zigui.file_dialog.FileDialog = undefined,
    quick: *ide.QuickOpen = undefined,
    docsearch: *ide.doc_search.DocSearch = undefined,
    modules: *ide.ModulesPanel = undefined,
    gitp: *ide.GitPanel = undefined,
    testp: *ide.TestPanel = undefined,
    tests_panel: *zigui.dock.Panel = undefined,
    git_panel: *zigui.dock.Panel = undefined,
    modules_panel: *zigui.dock.Panel = undefined,
    modules_seen: u32 = 0,
    zv: *ide.zig_versions.Versions = undefined,
    watch: *ide.WatchPanel = undefined,
    problems_panel: *zigui.dock.Panel = undefined,
    /// The `build_watch` setting as last applied (a change starts or stops the watch).
    prev_build_watch: bool = false,
    watch_ready: bool = false,
    /// Places jumped from, for the mouse's Back/Forward buttons.
    nav: ide.nav_history.History = undefined,
    navigating: bool = false,
    /// The template chosen in New Project, while the Zig version is being picked.
    new_template: usize = 0,
    /// The zigui source this IDE was built from, for the zigui app template (null: not found).
    zigui_root: ?[]u8 = null,
    /// A new project being made: where, and what it is called, while its template is chosen.
    new_parent: [std.fs.max_path_bytes]u8 = undefined,
    new_parent_len: usize = 0,
    new_name: [64]u8 = undefined,
    new_name_len: usize = 0,
    welcome_panel: *zigui.dock.Panel = undefined,
    output_panel: *zigui.dock.Panel = undefined,
    /// An edit command (Undo, Copy...) is forwarding itself as a key press; the
    /// shortcut for it must not run it again if nothing used the key.
    forwarding: bool = false,
    /// Quit was asked while files had unsaved changes: asking again discards them.
    quit_armed: bool = false,
    /// Renaming a handler: what was found, and the new name once confirmed.
    rename_scan: ?ide.handlers.Scan = null,
    rename_index: usize = 0,
    rename_pending: [96]u8 = undefined,
    rename_pending_len: usize = 0,
    /// Moving a handler: the structs offered (indexes into the scan's containers) and the one picked.
    move_map: [64]usize = undefined,
    move_count: usize = 0,
    move_pick: usize = 0,
    /// Leave the main loop (set when a new instance has been started).
    quit: bool = false,
    /// Scripted (headless) runs only log what a restart would start: the new
    /// instance would inherit the script and restart again.
    dry_restart: bool = false,
    /// Read and write the session (off in scripted runs unless ZIGUI_SESSION=1, so tests leave no trace).
    session_enabled: bool = true,
    /// A build was started to be followed by a restart if it succeeds.
    restart_after_build: bool = false,
    dbg: *ide.debugger.Debugger = undefined,
    dbgp: *ide.DebugPanel = undefined,
    typesp: *ide.TypesPanel = undefined,
    /// The breakpoint whose condition the prompt is asking for.
    cond_file: ?[]u8 = null,
    cond_line: u32 = 0,
    /// The function whose arguments the prompt is asking for, and the last arguments given.
    call_file: ?[]u8 = null,
    call_path: ?[]u8 = null,
    call_start: u32 = 0,
    call_end: u32 = 0,
    last_call_path: ?[]u8 = null,
    last_call_args: ?[]u8 = null,
    stats_dock_panel: *zigui.dock.Panel = undefined,
    statsp: *ide.StatsPanel = undefined,
    counting: *ide.stats.CountingAllocator = undefined,
    stats_log_ms: u64 = 0,
    types_dock_panel: *zigui.dock.Panel = undefined,
    debug_dock_panel: *zigui.dock.Panel = undefined,
    /// Start the debugger when the build that is running succeeds.
    debug_after_build: bool = false,
    debug_stop_seen: u32 = 0,
    debug_ready: bool = false,
    debug_docs_seen: u32 = 0,
    /// The Zig in use ("0.17.0") and its `lib` directory: the comptime debugger needs both.
    zig_version: []const u8 = "",
    zig_lib_dir: []const u8 = "",
    /// Comptime analysis (see docs/comptime-analysis.html): created at the first request.
    ct_service: ?*ide.comptime_service.Service = null,
    ct_graph: ?*ide.comptime_args.GraphSource = null,
    ct_arena: std.heap.ArenaAllocator = undefined,
    ct_hover: ide.comptime_hover.Hover = undefined,
    /// A file (absolute) waiting for the module graph before its probes are asked.
    ct_want: ?[]u8 = null,
    ct_trust_asked: bool = false,
    ct_completer: ide.comptime_complete.Completer = undefined,
    ct_completion: ?*zigui.completion.Completion = null,
    ct_jobs_seen: u32 = 0,
    /// What the status bar says about the analysis (the loop resets the bar every frame, so this is kept here).
    ct_say: [200]u8 = undefined,
    ct_say_len: usize = 0,
    ct_say_until_ms: u64 = 0,
    ct_marked_gen: u64 = std.math.maxInt(u64),
    ct_marked_doc: ?*ide.documents.Doc = null,
    terminal_panel: *zigui.dock.Panel = undefined,
    files_panel: *zigui.dock.Panel = undefined,
    search_panel: *zigui.dock.Panel = undefined,

    fn openFile(self: *App, path: []const u8) void {
        if (ide.designer.isUiDocument(path)) {
            self.designer.open(path) catch |err| self.setStatus("could not open {s} in the designer: {s}", .{ path, @errorName(err) });
            return;
        }
        self.openAt(path, 0, 0);
    }

    /// The file tree changed something on disk: open documents, the handler registry and
    /// the generated binding file follow.
    fn fileChanged(self: *App, op: ide.files_panel.Op, a: []const u8, b: []const u8) void {
        switch (op) {
            .created => {},
            .renamed, .moved => {
                self.docs.pathChanged(a, b);
                self.designer.service.pathChanged(a, b) catch |err| self.setStatus("could not update the handler registry: {s}", .{@errorName(err)});
            },
            .deleted => self.docs.closeUnder(a),
        }
    }

    /// Where the caret is now, as a history entry (null with no document open).
    fn here(self: *App) ?ide.nav_history.Location {
        const d = self.docs.active() orelse return null;
        const ed = d.editor.core();
        const head = ed.primaryHead();
        const line = ed.doc.lineOfOffset(head);
        return .{ .path = d.path, .line = @intCast(line + 1), .col = @intCast(head - ed.doc.lineStart(line) + 1) };
    }

    /// Mouse Back / Forward (and Alt+Left / Alt+Right): return to a place jumped from, or go on again.
    fn navigate(self: *App, go_forward: bool) void {
        const loc = (if (go_forward) self.nav.forward(self.here()) else self.nav.back(self.here())) orelse
            return self.setStatus("no {s} location", .{if (go_forward) "next" else "previous"});
        self.navigating = true;
        defer self.navigating = false;
        self.openAt(loc.path, loc.line, loc.col);
    }

    fn openAt(self: *App, path: []const u8, line: u32, col: u32) void {
        // The place being left joins the history (unless this is Back/Forward itself).
        if (!self.navigating) {
            if (self.here()) |h| self.nav.record(h);
        }
        // Compiler output carries paths relative to where the build ran (the
        // project root) or absolute ones.
        const rel = self.project.relPath(path) orelse path;
        _ = self.docs.open(rel, line, col) catch |err| {
            var buf: [200]u8 = undefined;
            self.status.setText(std.fmt.bufPrint(&buf, "could not open {s}: {s}", .{ rel, @errorName(err) }) catch "could not open file") catch {};
        };
    }

    // ---- debugging ----

    /// The absolute path of a document.
    fn docAbs(self: *App, path: []const u8) ?[]u8 {
        if (std.fs.path.isAbsolute(path)) return self.gpa.dupe(u8, path) catch null;
        return self.project.absPath(self.gpa, path) catch null;
    }

    fn onGutter(self: *App, doc: *ide.documents.Doc, line: usize) void {
        const abs = self.docAbs(doc.path) orelse return;
        defer self.gpa.free(abs);
        _ = self.dbg.session.toggleBreakpoint(abs, @intCast(line + 1)) catch {};
    }

    /// A click on a run arrow: `main` debugs the program, a `comptime` block debugs that block.
    fn onRun(self: *App, doc: *ide.documents.Doc, line: usize) void {
        const ed = doc.editor.core();
        const text = ed.doc.textAlloc(self.gpa, 0, ed.doc.len()) catch return;
        defer self.gpa.free(text);
        const src = self.gpa.dupeSentinel(u8, text, 0) catch return;
        defer self.gpa.free(src);
        const targets = ide.comptime_scan.runTargets(self.gpa, src) catch return;
        defer self.gpa.free(targets);
        for (targets) |t| {
            if (t.line != line + 1) continue;
            switch (t.kind) {
                .main => return self.debugStart(),
                .comptime_fn => {
                    var at = ed.doc.lineStart(line);
                    while (at < text.len and (text[at] == ' ' or text[at] == '\t')) at += 1;
                    return self.comptimeCall(doc, at + 1);
                },
                .comptime_block => {
                    // The block that starts on the clicked line, wherever the caret is.
                    if (!self.comptimeGuard()) return;
                    return self.debugComptimeAt(doc, t.offset, "the arrow's line");
                },
            }
        }
    }

    fn runThunk(ctx: ?*anyopaque, doc: *ide.documents.Doc, line: usize) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        self.onRun(doc, line);
    }

    /// What changed in the debugger: redraw marks, open the file where the program stopped.
    fn debugChanged(self: *App) void {
        if (!self.debug_ready) return;
        ide.debug_marks.sync(self.gpa, self.docs, self.project, self.dbg.session);
        const s = self.dbg.session;
        if (s.state == .stopped and s.stop_count != self.debug_stop_seen and s.frames.len > 0) {
            const f = s.frames[0];
            if (f.path.len > 0 and f.line > 0) {
                self.debug_stop_seen = s.stop_count;
                const rel = self.project.relPath(f.path) orelse f.path;
                _ = self.docs.open(rel, f.line, @max(f.column, 1)) catch {};
                ide.debug_marks.sync(self.gpa, self.docs, self.project, s);
            }
        }
        self.dbgp.refresh();
        if (s.state == .stopped) self.typesp.refresh();
    }

    /// After `Ui.update`: breakpoints follow the lines the edits just moved.
    fn driftBreakpoints(self: *App) void {
        if (!self.debug_ready) return;
        // A document opened now needs its breakpoint marks and trackers (breakpoints loaded from
        // .zigide/debug.zon have not been drawn in it yet).
        if (self.docs.opened_count != self.debug_docs_seen) {
            self.debug_docs_seen = self.docs.opened_count;
            self.debugChanged();
        }
        if (ide.debug_marks.drift(self.gpa, self.docs, self.project, self.dbg.session)) self.debugChanged();
    }

    fn pollDebug(self: *App) void {
        if (!self.debug_ready) return;
        self.dbg.poll(self.ui.now_ms);
        if (ide.debug_marks.drift(self.gpa, self.docs, self.project, self.dbg.session)) self.debugChanged();
        if (self.debug_after_build and !self.output.running) {
            self.debug_after_build = false;
            if (self.output.exit_code == 0) self.debugLaunch() else self.setStatus("build failed: not debugging", .{});
        }
    }

    /// F5: continue when stopped, else build and start.
    fn debugStart(self: *App) void {
        const s = self.dbg.session;
        if (s.state == .stopped) return s.continueRun();
        if (s.active() or self.debug_after_build) return;
        self.showPanel(self.debug_dock_panel);
        if (self.dbg.adapter() == null) {
            const note = self.dbg.missingNote();
            defer self.gpa.free(note);
            self.dbgp.clearConsole();
            s.say(note);
            self.setStatus("{s}", .{note});
            self.dbgp.refresh();
            return;
        }
        if (self.dbg.config.program.len > 0 and !self.project.hasBuildZig()) return self.debugLaunch();
        self.runBuild("");
        self.debug_after_build = self.output.running;
        if (!self.debug_after_build) self.setStatus("could not start the build", .{});
    }

    fn debugLaunch(self: *App) void {
        var why: []const u8 = "";
        const program = self.dbg.findProgram(&why) orelse return self.setStatus("cannot debug: {s}", .{why});
        defer self.gpa.free(program);
        self.dbgp.clearConsole();
        self.setStatus("debugging {s}", .{program});
        self.dbg.start(.{ .program = program, .args = self.dbg.config.args, .cwd = self.dbg.config.cwd, .stop_on_entry = self.dbg.config.stop_on_entry }) catch |err| {
            self.setStatus("could not start debugging: {s}", .{@errorName(err)});
        };
    }

    /// The checks every comptime command shares (false: it said why).
    fn comptimeGuard(self: *App) bool {
        const s = self.dbg.session;
        if (s.active() or self.dbg.preparing()) {
            self.setStatus("a debug session is already running", .{});
            return false;
        }
        self.showPanel(self.debug_dock_panel);
        self.dbgp.clearConsole();
        if (!std.mem.eql(u8, self.zig_version, "0.17.0")) {
            self.refuseComptime("comptime debugging needs Zig 0.17.0 (see Zig > Switch Zig Version)");
            return false;
        }
        _ = self.docs.saveAll(); // the compiler reads the files from disk
        self.typesp.clear();
        return true;
    }

    /// The active document's text with a sentinel (caller frees).
    fn docSource(self: *App, d: *ide.documents.Doc) ?[:0]u8 {
        const ed = d.editor.core();
        const text = ed.doc.textAlloc(self.gpa, 0, ed.doc.len()) catch return null;
        defer self.gpa.free(text);
        return self.gpa.dupeSentinel(u8, text, 0) catch null;
    }


    // ---- comptime analysis (hover facts from zigct) ----

    /// A line for the status bar, kept for a few seconds (longer while a run is going).
    fn comptimeSay(self: *App, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&self.ct_say, fmt, args) catch self.ct_say[0..0];
        self.ct_say_len = text.len;
        self.ct_say_until_ms = self.ui.now_ms + 8000;
        std.log.warn("{s}", .{text});
    }

    /// The comptime line while it is current ("" otherwise).
    fn comptimeStatus(self: *App) []const u8 {
        if (self.ct_say_len == 0) return "";
        const running = if (self.ct_service) |s| s.busy() else false;
        if (!running and self.ui.now_ms > self.ct_say_until_ms) return "";
        return self.ct_say[0..self.ct_say_len];
    }

    /// Underline the analyzed names of the active document when the answers or the document changed.
    fn markComptime(self: *App, force: bool) void {
        const svc = self.ct_service orelse return;
        const d = self.docs.active() orelse return;
        if (!force and self.ct_marked_gen == svc.generation and self.ct_marked_doc == d) return;
        self.ct_marked_gen = svc.generation;
        self.ct_marked_doc = d;
        if (!std.mem.endsWith(u8, d.path, ".zig")) return;
        const abs = self.docAbs(d.path) orelse return;
        defer self.gpa.free(abs);
        const src = self.docSource(d) orelse return;
        defer self.gpa.free(src);
        ide.comptime_hover.mark(self.gpa, svc, d.editor, abs, src);
    }

    /// Create the service and the module-graph reader on first use. False (with a status) when
    /// zigct or the Zig library directory is missing.
    fn ensureComptime(self: *App) bool {
        if (self.ct_service != null) return true;
        if (!std.mem.eql(u8, self.zig_version, "0.17.0")) {
            self.comptimeSay("comptime analysis needs Zig 0.17.0 (see Zig > Switch Zig Version)", .{});
            return false;
        }
        const ct = ide.dap_zigct.find(self.gpa, self.io, self.environ) orelse {
            self.comptimeSay("comptime analysis needs zigct: use Zig > Build Comptime Debugger", .{});
            return false;
        };
        defer self.gpa.free(ct);
        const home = self.homeDir();
        if (home.len == 0 or self.zig_lib_dir.len == 0) {
            self.comptimeSay("comptime analysis: cannot tell where Zig's lib directory is", .{});
            return false;
        }
        const a = self.ct_arena.allocator();
        const root = a.dupe(u8, self.project.root) catch return false;
        const ct_path = a.dupe(u8, ct) catch return false;
        const graph = self.gpa.create(ide.comptime_args.GraphSource) catch return false;
        graph.* = ide.comptime_args.GraphSource.init(self.gpa, self.io, .{
            .project_root = root,
            .zigct = ct_path,
            .zig_lib_dir = a.dupe(u8, self.zig_lib_dir) catch return false,
            .home = a.dupe(u8, home) catch return false,
            .wake = sdl.wake,
        });
        const svc = self.gpa.create(ide.comptime_service.Service) catch return false;
        const s = self.loaded.settings;
        svc.* = ide.comptime_service.Service.init(self.gpa, self.io, .{
            .zigct = ct_path,
            .cache_dir = std.fmt.allocPrint(a, "{s}/.cache/zigui-ide/zigct/cache-query", .{home}) catch return false,
            .project_root = root,
            .args = graph.provider(),
            .wake = sdl.wake,
            .cap_bytes = @as(usize, s.comptime_cache_mb) * 1024 * 1024,
            .timeout_ms = @as(u64, s.comptime_timeout_s) * 1000,
        });
        // A project without a build.zig runs none: nothing to ask the user.
        svc.setTrusted(!self.project.hasBuildZig() or ide.comptime_trust.isTrusted(self.gpa, self.io, self.environ, root));
        self.ct_graph = graph;
        self.ct_service = svc;
        return true;
    }

    fn comptimeShutdown(self: *App) void {
        if (self.ct_service) |svc| {
            svc.deinit();
            self.gpa.destroy(svc);
        }
        if (self.ct_graph) |g| {
            g.deinit();
            self.gpa.destroy(g);
        }
        if (self.ct_want) |w| self.gpa.free(w);
        self.ct_arena.deinit();
    }

    /// Comptime: Analyze File. Asks zigct about the file's declarations (after the trust check
    /// and, for a project with a build, reading its module graph); hover then shows the answers.
    fn analyzeComptime(self: *App) void {
        const s = self.loaded.settings;
        if (s.comptime_analysis == .off) return self.comptimeSay("comptime analysis is off (comptime.analysis in the settings)", .{});
        const d = self.docs.active() orelse return self.comptimeSay("open a .zig file to analyze", .{});
        if (!std.mem.endsWith(u8, d.path, ".zig")) return self.comptimeSay("this is not a .zig file", .{});
        if (!self.ensureComptime()) return;
        const svc = self.ct_service.?;
        svc.setMode(s.comptime_analysis);
        svc.store.setCap(@as(usize, s.comptime_cache_mb) * 1024 * 1024);
        svc.cfg.timeout_ms = @as(u64, s.comptime_timeout_s) * 1000;
        if (!svc.trusted) {
            self.prompt.ask("Analyzing runs this project's build.zig. Only do that for a project you trust. Trust it? (yes/no):", "no", .bind(self, onComptimeTrust));
            return;
        }
        _ = self.docs.saveAll(); // the compiler reads the files from disk
        self.ct_completer.forget();
        const abs = self.docAbs(d.path) orelse return;
        if (self.ct_want) |w| self.gpa.free(w);
        self.ct_want = abs;
        self.ct_graph.?.ensure(self.ui.now_ms);
        self.comptimeSay("comptime analysis: working...", .{});
        self.pollComptime();
    }

    fn onComptimeTrust(self: *App, text: []const u8) void {
        const t = std.mem.trim(u8, text, " \t");
        if (!std.ascii.eqlIgnoreCase(t, "yes")) return self.comptimeSay("comptime analysis stays off for this project", .{});
        ide.comptime_trust.setTrusted(self.gpa, self.io, self.environ, self.project.root, true) catch |err| {
            return self.comptimeSay("could not remember the choice: {s}", .{@errorName(err)});
        };
        if (self.ct_service) |svc| svc.setTrusted(true);
        self.analyzeComptime();
    }

    fn pollComptime(self: *App) void {
        self.ct_completer.tick(self.ui.now_ms);
        const note = self.ct_completer.takeNote();
        if (note.len > 0) self.comptimeSay("{s}", .{note});
        const svc = self.ct_service orelse return;
        self.markComptime(false);
        const graph = self.ct_graph.?;
        if (graph.poll(self.ui.now_ms) and graph.state == .failed) {
            if (self.ct_want) |w| self.gpa.free(w);
            self.ct_want = null;
            self.comptimeSay("comptime analysis: could not read the build's module graph", .{});
        }
        if (self.ct_want != null and graph.state == .ready) {
            const path = self.ct_want.?;
            self.ct_want = null;
            defer self.gpa.free(path);
            const d = for (self.docs.docs.items) |x| {
                const abs = self.docAbs(x.path) orelse continue;
                defer self.gpa.free(abs);
                if (std.mem.eql(u8, abs, path)) break x;
            } else null;
            if (d) |doc| if (self.docSource(doc)) |src| {
                defer self.gpa.free(src);
                if (svc.request(path, src)) |r| {
                    switch (r) {
                        .cached => self.comptimeSay("comptime analysis: up to date", .{}),
                        .nothing => self.comptimeSay("comptime analysis: nothing to analyze in this file", .{}),
                        else => {},
                    }
                } else |err| switch (err) {
                    error.NoModuleGraph => self.comptimeSay("comptime analysis: this file is not in the build's root module (dependency modules are not supported yet)", .{}),
                    else => self.comptimeSay("comptime analysis: {s}", .{@errorName(err)}),
                }
            };
        }
        const changed = svc.poll();
        // A finished job (answered or not) is what a completion was waiting for: open the list again.
        if (svc.status.jobs_done != self.ct_jobs_seen) {
            self.ct_jobs_seen = svc.status.jobs_done;
            if (self.ct_completer.waiting and !svc.busy()) {
                self.ct_completer.waiting = false;
                if (self.ct_completion) |c| if (self.docs.active()) |d| c.trigger(d.editor);
            }
        }
        if (changed) {
            self.markComptime(true);
            const st = svc.status;
            self.comptimeSay("comptime analysis done ({d} ms): underlined names have answers, hover them{s}", .{ st.last_ms, if (st.last_unanswered > 0) "; some declarations could not be evaluated" else "" });
        }
    }

    /// Ctrl+F7: debug the `comptime` block under the cursor with zigct.
    fn debugComptime(self: *App) void {
        if (!self.comptimeGuard()) return;
        const d = self.docs.active() orelse return self.refuseComptime("open a .zig file and put the cursor in a comptime block");
        self.debugComptimeAt(d, d.editor.core().primaryHead(), "the cursor");
    }

    /// Debug the comptime block or container-level constant that contains `offset` of `d`
    /// (the guard has passed). `where` names how the place was chosen, for messages.
    fn debugComptimeAt(self: *App, d: *ide.documents.Doc, offset: usize, where: []const u8) void {
        if (!std.mem.endsWith(u8, d.path, ".zig")) return self.refuseComptime("this is not a .zig file");
        const src = self.docSource(d) orelse return;
        defer self.gpa.free(src);
        var b = (ide.comptime_scan.findBlock(self.gpa, src, offset) catch null) orelse {
            var buf: [300]u8 = undefined;
            return self.refuseComptime(std.fmt.bufPrint(&buf, "{s} is not inside a comptime block or a container-level constant (or the file has syntax errors); to run a function with arguments use Ctrl+Shift+F7", .{where}) catch "not inside a comptime block");
        };
        
        
        
        defer b.deinit();
        if (b.problem.len > 0) return self.refuseComptime(b.problem);
        const abs = self.docAbs(d.path) orelse return;
        defer self.gpa.free(abs);
        // A container-level constant is evaluated when something refers to it: refer to it.
        var inject: ?[]u8 = null;
        defer if (inject) |t| self.gpa.free(t);
        if (b.decl_ref.len > 0) inject = std.fmt.allocPrint(self.gpa, "\ncomptime {{\n    _ = {s};\n}}\n", .{b.decl_ref}) catch null;
        self.setStatus("debugging the comptime {s} at line {d}", .{ if (b.decl_ref.len > 0) "evaluation of the declaration" else "block", b.start_line });
        self.dbg.startComptime(.{ .file = abs, .start_line = b.start_line, .end_line = b.end_line, .fn_path = b.fn_path, .inject_text = inject orelse "", .test_mode = b.in_test, .zig_lib_dir = self.zig_lib_dir }) catch |err| {
            self.setStatus("could not start comptime debugging: {s}", .{@errorName(err)});
        };
    }

    /// Ctrl+Shift+F7 (and the arrow on a function with comptime parameters): ask for arguments and
    /// debug the function's body being run at comptime with them.
    fn comptimeCall(self: *App, doc_opt: ?*ide.documents.Doc, at_offset: ?usize) void {
        if (!self.comptimeGuard()) return;
        const d = doc_opt orelse (self.docs.active() orelse return self.refuseComptime("open a .zig file and put the cursor in a function"));
        if (!std.mem.endsWith(u8, d.path, ".zig")) return self.refuseComptime("the cursor is not in a .zig file");
        const ed = d.editor.core();
        const src = self.docSource(d) orelse return;
        defer self.gpa.free(src);
        var f = (ide.comptime_scan.findFunction(self.gpa, src, at_offset orelse ed.primaryHead()) catch null) orelse
            return self.refuseComptime("the cursor is not inside a function (or the file has syntax errors)");
        defer f.deinit();
        const abs = self.docAbs(d.path) orelse return;
        if (self.call_file) |old| self.gpa.free(old);
        if (self.call_path) |old| self.gpa.free(old);
        self.call_file = abs;
        self.call_path = self.gpa.dupe(u8, f.path) catch null;
        self.call_start = f.start_line;
        self.call_end = f.end_line;
        // A starting point: the last arguments for this function, or a guess from the parameter types.
        var guess: std.ArrayListUnmanaged(u8) = .empty;
        defer guess.deinit(self.gpa);
        if (self.last_call_path != null and self.last_call_args != null and std.mem.eql(u8, self.last_call_path.?, f.path)) {
            guess.appendSlice(self.gpa, self.last_call_args.?) catch {};
        } else for (f.params, 0..) |p, i| {
            if (i > 0) guess.appendSlice(self.gpa, ", ") catch {};
            const t = p.type_text;
            const g: []const u8 = if (std.mem.eql(u8, t, "type")) "u32" else if (std.mem.eql(u8, t, "bool")) "false" else if (std.mem.startsWith(u8, t, "[]const u8")) "\"\"" else if (t.len > 0 and (t[0] == 'u' or t[0] == 'i' or std.mem.eql(u8, t, "usize") or std.mem.eql(u8, t, "comptime_int"))) "0" else if (std.mem.eql(u8, t, "f32") or std.mem.eql(u8, t, "f64")) "0.0" else "undefined";
            guess.appendSlice(self.gpa, g) catch {};
        }
        var buf: [400]u8 = undefined;
        self.prompt.ask(
            std.fmt.bufPrint(&buf, "Run at comptime: {s}  - arguments, as Zig expressions in this file's scope:", .{f.signature}) catch "Arguments to run the function with:",
            guess.items,
            .bind(self, onCallArgs),
        );
    }

    fn onCallArgs(self: *App, text: []const u8) void {
        const file = self.call_file orelse return;
        const path = self.call_path orelse return;
        const inject = ide.comptime_scan.callSource(self.gpa, path, text) catch return;
        defer self.gpa.free(inject);
        if (self.last_call_path) |o| self.gpa.free(o);
        if (self.last_call_args) |o| self.gpa.free(o);
        self.last_call_path = self.gpa.dupe(u8, path) catch null;
        self.last_call_args = self.gpa.dupe(u8, std.mem.trim(u8, text, " \t")) catch null;
        self.setStatus("debugging {s}({s}) at comptime", .{ path, std.mem.trim(u8, text, " \t") });
        self.dbg.startComptime(.{ .file = file, .start_line = self.call_start, .end_line = self.call_end, .inject_text = inject, .zig_lib_dir = self.zig_lib_dir }) catch |err| {
            self.setStatus("could not start comptime debugging: {s}", .{@errorName(err)});
        };
    }

    /// Debug > Debug Comptime Evaluation of the Build: the compiler's own comptime work for the
    /// whole artifact (container-level initializers, generic instantiations, comptime-known loops,
    /// explicit blocks), with your breakpoints. Needs a build.zig.
    fn comptimeBuild(self: *App) void {
        if (!self.comptimeGuard()) return;
        self.setStatus("debugging the comptime evaluation of the build", .{});
        self.dbg.startComptime(.{ .file = "", .start_line = 0, .end_line = 0, .whole_build = true, .zig_lib_dir = self.zig_lib_dir }) catch |err| {
            self.setStatus("could not start comptime debugging: {s}", .{@errorName(err)});
        };
    }

    fn refuseComptime(self: *App, why: []const u8) void {
        self.dbg.session.say(why);
        self.setStatus("{s}", .{why});
        self.dbgp.refresh();
    }

    /// Zig > Build Comptime Debugger: ask for the mode (the setting is the answer to start from),
    /// write zigct's build script out and run it in the Output panel.
    fn buildZigct(self: *App) void {
        if (self.output.running) return self.setStatus("another command is running in the Output panel", .{});
        self.prompt.ask("Build zigct as Debug (about 3 minutes, slower to run), ReleaseSafe (about 17 minutes) or ReleaseFast:", self.loaded.settings.zigct_optimize, .bind(self, onZigctMode));
    }

    fn onZigctMode(self: *App, text: []const u8) void {
        const t = std.mem.trim(u8, text, " \t");
        const modes = [_][]const u8{ "Debug", "ReleaseSafe", "ReleaseFast" };
        var mode: ?[]const u8 = null;
        for (modes) |m| {
            if (std.ascii.eqlIgnoreCase(t, m)) mode = m;
        }
        const chosen = mode orelse return self.setStatus("not a mode: use Debug, ReleaseSafe or ReleaseFast", .{});
        const script = ide.dap_zigct.installTool(self.gpa, self.io, self.environ) catch |err| return self.setStatus("could not write the zigct build script: {s}", .{@errorName(err)});
        defer self.gpa.free(script);
        var env_arg: [40]u8 = undefined;
        const opt = std.fmt.bufPrint(&env_arg, "ZIGCT_OPTIMIZE={s}", .{chosen}) catch return;
        self.showPanel(self.output_panel);
        self.output.run(self.io, &.{ "env", opt, "sh", script }, self.project.root, sdl.wake) catch |err| {
            self.setStatus("could not run the zigct build: {s}", .{@errorName(err)});
        };
    }

    /// Shift+F9: set (or change) the condition of the breakpoint on the cursor's line; an empty
    /// answer makes it unconditional. Creates the breakpoint when there is none.
    fn breakpointCondition(self: *App) void {
        const d = self.docs.active() orelse return self.setStatus("open a file and put the cursor on the line", .{});
        const ed = d.editor.core();
        const line: u32 = @intCast(ed.doc.lineOfOffset(ed.primaryHead()) + 1);
        const abs = self.docAbs(d.path) orelse return;
        if (self.cond_file) |f| self.gpa.free(f);
        self.cond_file = abs;
        self.cond_line = line;
        const s = self.dbg.session;
        const current: []const u8 = if (s.findBreakpoint(abs, line)) |i| s.breakpoints.items[i].condition else "";
        var buf: [300]u8 = undefined;
        self.prompt.ask(
            std.fmt.bufPrint(&buf, "Stop at {s}:{d} only if (empty: always; e.g. i == 3  or  p.x > 2 and name != 0):", .{ std.fs.path.basename(d.path), line }) catch "Breakpoint condition:",
            current,
            .bind(self, onConditionAnswer),
        );
    }

    fn onConditionAnswer(self: *App, text: []const u8) void {
        const file = self.cond_file orelse return;
        const s = self.dbg.session;
        const enabled = if (s.findBreakpoint(file, self.cond_line)) |i| s.breakpoints.items[i].enabled else true;
        s.setBreakpoint(file, self.cond_line, enabled, std.mem.trim(u8, text, " \t")) catch |err| return self.setStatus("could not set the condition: {s}", .{@errorName(err)});
        self.setStatus("breakpoint at line {d}: {s}", .{ self.cond_line, if (std.mem.trim(u8, text, " \t").len > 0) "conditional" else "always stops" });
    }

    fn debugCommand(self: *App, name: []const u8) void {
        const eq = std.mem.eql;
        const s = self.dbg.session;
        if (eq(u8, name, "debug.start")) {
            self.debugStart();
        } else if (eq(u8, name, "debug.comptime_here")) {
            self.debugComptime();
        } else if (eq(u8, name, "debug.comptime_call")) {
            self.comptimeCall(null, null);
        } else if (eq(u8, name, "debug.comptime_build")) {
            self.comptimeBuild();
        } else if (eq(u8, name, "debug.breakpoint_condition")) {
            self.breakpointCondition();
        } else if (eq(u8, name, "debug.toggle_compile_log")) {
            s.break_compile_log = !s.break_compile_log;
            s.sendExceptionFilters();
            self.syncMenuChecks();
            self.setStatus("comptime debugging {s} at @compileLog", .{if (s.break_compile_log) "stops" else "does not stop"});
        } else if (eq(u8, name, "debug.toggle_comptime_std")) {
            s.setComptimeStd(!s.comptime_std);
            self.syncMenuChecks();
            self.setStatus("comptime debugging {s} into the standard library{s}", .{ if (s.comptime_std) "steps" else "does not step", if (s.comptime_std and s.zigct_outdated) " (but this zigct is older than the IDE: rebuild it)" else "" });
        } else if (eq(u8, name, "debug.toggle_compile_error")) {
            s.break_compile_error = !s.break_compile_error;
            s.sendExceptionFilters();
            self.syncMenuChecks();
            self.setStatus("comptime debugging {s} at compile errors", .{if (s.break_compile_error) "stops" else "does not stop"});
        } else if (eq(u8, name, "debug.stop")) {
            self.debug_after_build = false;
            self.dbg.stop();
        } else if (eq(u8, name, "debug.step_over")) {
            s.stepOver();
        } else if (eq(u8, name, "debug.step_in")) {
            s.stepIn();
        } else if (eq(u8, name, "debug.step_out")) {
            s.stepOut();
        } else if (eq(u8, name, "debug.toggle_breakpoint")) {
            const d = self.docs.active() orelse return;
            const ed = d.editor.core();
            const line = ed.doc.lineOfOffset(ed.primaryHead());
            self.onGutter(d, line);
        } else if (eq(u8, name, "debug.remove_breakpoints")) {
            while (s.breakpoints.items.len > 0) {
                const b = s.breakpoints.items[s.breakpoints.items.len - 1];
                const file = self.gpa.dupe(u8, b.file) catch return;
                defer self.gpa.free(file);
                s.removeBreakpoint(file, b.line);
            }
        }
    }

    fn runBuild(self: *App, step: []const u8) void {
        if (self.dock.panelNamed("Output")) |p| {
            if (p.state == .hidden) self.dock.showPanel(p) catch {};
        }
        _ = self.docs.saveAll();
        const argv: []const []const u8 = if (step.len == 0) &.{ "zig", "build" } else &.{ "zig", "build", step };
        self.output.run(self.io, argv, self.project.root, sdl.wake) catch |err| {
            std.log.err("could not start zig build: {s}", .{@errorName(err)});
        };
    }

    /// A `d:` prefix in Ctrl+, hands over to the documentation search.
    fn docsFor(self: *App, query: []const u8) void {
        self.docsearch.showWith(query);
    }

    /// "Search the web" from the documentation search: the query goes to Google, in the default browser.
    fn openWeb(self: *App, query: []const u8) void {
        const url = ide.doc_search.webSearchUrl(self.gpa, query) catch return;
        defer self.gpa.free(url);
        const z = self.gpa.dupeSentinel(u8, url, 0) catch return;
        defer self.gpa.free(z);
        if (self.dry_restart) return std.log.info("web search: would open {s}", .{url});
        if (!sdl.openUrl(z)) self.setStatus("could not open the browser for {s}", .{url});
    }

    fn showOutputPanel(self: *App) void {
        self.showPanel(self.output_panel);
    }

    /// Start a new copy of this program on the same folder and files, then quit.
    fn restartNow(self: *App) void {
        self.launchOn(self.project.root);
    }

    /// Save everything, then start a new instance of this program on folder `root` and quit
    /// (the new instance reopens that folder's own session).
    fn launchOn(self: *App, root: []const u8) void {
        _ = self.docs.saveAll();
        self.saveSession();
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const exe = std.process.executablePathAlloc(self.io, a) catch |err| {
            self.setStatus("cannot start a new instance: no executable path ({s})", .{@errorName(err)});
            return;
        };
        const target = ide.relaunch.resolveExe(a, self.io, exe) catch exe;
        const cmd = ide.relaunch.argv(a, target, root, &.{}) catch return;
        if (self.dry_restart) {
            std.log.info("restart: would start {s} {s}", .{ cmd[0], cmd[1] });
            self.quit = true;
            return;
        }
        ide.relaunch.spawnDetached(self.io, cmd) catch |err| {
            self.setStatus("cannot start a new instance: could not start {s} ({s})", .{ cmd[0], @errorName(err) });
            return;
        };
        self.quit = true;
    }

    // ---- projects ----

    fn homeDir(self: *const App) []const u8 {
        return if (self.environ) |e| (e.get("HOME") orelse "") else "";
    }

    fn startDir(self: *const App) []const u8 {
        return std.fs.path.dirname(self.project.root) orelse self.project.root;
    }

    fn openProjectDialog(self: *App) void {
        self.file_dialog.show(.{ .title = "Open project folder", .mode = .open_folder, .start_dir = self.startDir(), .home = self.homeDir(), .on_result = .bind(self, onProjectPicked) });
    }

    fn newProjectDialog(self: *App) void {
        self.file_dialog.show(.{ .title = "New project: choose a folder and a name", .mode = .new_folder, .start_dir = self.startDir(), .home = self.homeDir(), .name = "myproject", .ok_label = "Next", .on_result = .bind(self, onNewProjectPicked) });
    }

    fn onProjectPicked(self: *App, path: []const u8) void {
        if (std.mem.eql(u8, path, self.project.root)) return self.setStatus("{s} is already open", .{path});
        self.launchOn(path);
    }

    fn onNewProjectPicked(self: *App, path: []const u8) void {
        const name = std.fs.path.basename(path);
        const parent = std.fs.path.dirname(path) orelse ".";
        if (!ide.new_project.validName(name)) return self.setStatus("\"{s}\" is not a valid project name: use letters, digits and underscores, starting with a letter", .{name});
        if (parent.len > self.new_parent.len or name.len > self.new_name.len) return;
        @memcpy(self.new_parent[0..parent.len], parent);
        self.new_parent_len = parent.len;
        @memcpy(self.new_name[0..name.len], name);
        self.new_name_len = name.len;
        var items: [ide.new_project.templates.len]zigui.menu.Item = undefined;
        var labels: [ide.new_project.templates.len][160]u8 = undefined;
        for (ide.new_project.templates, 0..) |t, i| {
            const unavailable = t.template == .zigui_app and self.zigui_root == null;
            items[i] = .{
                .label = std.fmt.bufPrint(&labels[i], "{s}{s}", .{ t.title, if (unavailable) " (zigui source not found: set ZIGUI_ROOT)" else "" }) catch t.title,
                .enabled = !unavailable,
            };
        }
        self.ui.openMenu(&items, 320, 60, .{ .on_pick = zigui.menu.PickHook.bind(self, onTemplatePick), .min_width = 320 }) catch {};
    }

    fn onTemplatePick(self: *App, index: usize) void {
        if (index >= ide.new_project.templates.len) return;
        self.new_template = index;
        // With ZVM and some Zig installed, choose which version makes the project.
        if (self.zv.showProjectVersions(self, onNewProjectVersion)) return;
        self.createProject(null);
    }

    fn onNewProjectVersion(ctx: ?*anyopaque, version: []const u8) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        self.createProject(version);
    }

    fn createProject(self: *App, version: ?[]const u8) void {
        const t = ide.new_project.templates[self.new_template];
        var report: ide.new_project.Report = .{};
        const exe: ?[]u8 = if (version) |v| self.zv.zigPathFor(v) else null;
        defer if (exe) |e| self.gpa.free(e);
        const zig: ide.new_project.Zig = .{ .exe = exe orelse "zig", .version = version };
        const made = ide.new_project.create(self.gpa, self.io, self.new_parent[0..self.new_parent_len], self.new_name[0..self.new_name_len], t.template, self.zigui_root, zig, &report) catch |err| {
            return self.setStatus("could not create the project: {s}", .{if (report.len > 0) report.text() else @errorName(err)});
        };
        defer self.gpa.free(made);
        self.launchOn(made);
    }

    /// ZIGUI_STATS_LOG=MS: log heap and resident memory every MS milliseconds (a timer in the real
    /// loop, so it watches a normally idle IDE; the first line is the baseline).
    fn onStatsLog(self: *App, _: *zigui.Event) void {
        var a: [32]u8 = undefined;
        var b: [32]u8 = undefined;
        var c2: [32]u8 = undefined;
        std.log.info("stats: heap live {s}, peak {s}, allocs {d}, resident {s}", .{
            ide.stats.fmtBytes(&a, self.counting.live.load(.monotonic)), ide.stats.fmtBytes(&b, self.counting.peak.load(.monotonic)),
            self.counting.allocs.load(.monotonic), ide.stats.fmtBytes(&c2, ide.stats.residentBytes(self.io) orelse 0),
        });
        _ = self.ui.setTimer(self.stats_log_ms, zigui.event.Callback.bind(self, onStatsLog)) catch {};
    }

    /// Check marks on the Debug menu's on/off settings, from the debug session's flags.
    fn syncMenuChecks(self: *App) void {
        if (!self.debug_ready) return;
        const s = self.dbg.session;
        _ = self.menubar.setChecked("debug.toggle_compile_error", s.break_compile_error);
        _ = self.menubar.setChecked("debug.toggle_compile_log", s.break_compile_log);
        _ = self.menubar.setChecked("debug.toggle_comptime_std", s.comptime_std);
    }

    fn setStatus(self: *App, comptime fmt: []const u8, args: anytype) void {
        var buf: [240]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, fmt, args) catch "";
        std.log.warn("{s}", .{text});
        self.status.setText(text) catch {};
    }

    /// Make panel `p` visible and bring it forward.
    fn showPanel(self: *App, p: *zigui.dock.Panel) void {
        self.dock.showPanel(p) catch {};
        self.dock.activatePanel(p);
    }

    /// Edit commands act on whatever has focus by pressing the key it would
    /// have used (so they work in editors, text fields and the designer alike).
    fn forward(self: *App, key: zigui.keys.Key, mods: zigui.keys.Mods) void {
        if (self.forwarding) return;
        self.forwarding = true;
        defer self.forwarding = false;
        self.ui.key(key, mods, true, false);
        self.ui.key(key, mods, false, false);
    }

    fn focusInTerminal(self: *App) bool {
        return self.ui.focused() != null and self.ui.focused().?.eql(self.terminal.term.node);
    }

    fn editCommand(self: *App, name: []const u8) void {
        const K = zigui.keys.Key;
        // A terminal copies and pastes with Ctrl+Shift (Ctrl+C is an interrupt there).
        if (self.focusInTerminal()) {
            if (std.mem.eql(u8, name, "edit.copy")) return self.forward(K.c, .{ .ctrl = true, .shift = true });
            if (std.mem.eql(u8, name, "edit.paste")) return self.forward(K.v, .{ .ctrl = true, .shift = true });
            return;
        }
        if (std.mem.eql(u8, name, "edit.undo")) self.forward(K.z, .{ .ctrl = true }) else if (std.mem.eql(u8, name, "edit.redo")) self.forward(K.z, .{ .ctrl = true, .shift = true }) else if (std.mem.eql(u8, name, "edit.cut")) self.forward(K.x, .{ .ctrl = true }) else if (std.mem.eql(u8, name, "edit.copy")) self.forward(K.c, .{ .ctrl = true }) else if (std.mem.eql(u8, name, "edit.paste")) self.forward(K.v, .{ .ctrl = true }) else if (std.mem.eql(u8, name, "edit.select_all")) self.forward(K.a, .{ .ctrl = true }) else if (std.mem.eql(u8, name, "edit.find")) self.forward(K.f, .{ .ctrl = true }) else if (std.mem.eql(u8, name, "edit.replace")) self.forward(K.h, .{ .ctrl = true });
    }

    // ---- settings, keymap, session ----

    /// Read the settings and keymaps (the global files, then the project's) and apply them.
    fn reloadSettings(self: *App) void {
        const fresh = ide.settings.load(self.gpa, self.io, self.project, self.environ) catch |err| return self.setStatus("could not read settings: {s}", .{@errorName(err)});
        self.loaded.deinit();
        self.loaded = fresh;
        self.applySettings();
    }

    fn applySettings(self: *App) void {
        const s = self.loaded.settings;
        self.ui.theme.font_size = if (s.ui_font_size > 0) s.ui_font_size else self.base_font_size;
        self.docs.defaults = .{ .size = s.editor_font_size, .tab_width = s.tab_width, .line_numbers = s.line_numbers, .folding = s.folding };
        self.docs.applyDefaults();
        self.ui.tree.markDirty(self.ui.tree.root, .{ .layout = true, .paint = true });
        if (self.watch_ready) {
            self.watch.configure(s.build_watch_step, s.build_watch_incremental);
            if (s.build_watch != self.prev_build_watch) {
                self.prev_build_watch = s.build_watch;
                if (s.build_watch) self.watch.start() else self.watch.stop();
            }
        }
        if (s.problems > 0) self.setStatus("settings: {d} entries were not understood and were ignored", .{s.problems});
    }

    fn applyKeymap(self: *App) void {
        if (self.loaded.keymap.len == 0) return;
        const report = self.ui.loadKeymap(self.loaded.keymap);
        if (report.errors > 0) self.setStatus("keybindings: {d} lines were not understood (first: line {d})", .{ report.errors, report.first_error_line });
    }

    /// Open a file under `.zigide/`, creating it from `text` first if it is missing.
    fn openConfig(self: *App, rel: []const u8, text: []const u8) void {
        if (self.project.readFile(self.gpa, rel, 16)) |existing| self.gpa.free(existing) else |_| {
            self.project.dir.createDirPath(self.io, ".zigide") catch {};
            self.project.writeFile(rel, text) catch |err| return self.setStatus("could not create {s}: {s}", .{ rel, @errorName(err) });
        }
        _ = self.docs.open(rel, 0, 0) catch |err| self.setStatus("could not open {s}: {s}", .{ rel, @errorName(err) });
    }

    /// A document was saved: reread the settings or keymap if that is what it was.
    fn gutterThunk(ctx: ?*anyopaque, doc: *ide.documents.Doc, line: usize) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        self.onGutter(doc, line);
    }

    fn savedThunk(ctx: ?*anyopaque, doc: *ide.documents.Doc) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        self.onSaved(doc);
    }

    fn onSaved(self: *App, doc: *ide.documents.Doc) void {
        self.gitp.refresh();
        self.testp.refresh();
        if (std.mem.eql(u8, doc.path, ide.settings.project_settings) or std.mem.eql(u8, doc.path, ide.settings.project_keymap)) {
            self.reloadSettings();
            self.applyKeymap();
        }
    }

    fn saveSession(self: *App) void {
        if (!self.session_enabled) return;
        ide.session.save(self.gpa, self.project, self.docs, self.dock, self.designer) catch |err| std.log.warn("could not save the session: {s}", .{@errorName(err)});
    }

    fn onCommand(self: *App, ev: *zigui.Event) void {
        const name = ev.text;
        const eq = std.mem.eql;
        if (std.mem.startsWith(u8, name, "edit.")) return self.editCommand(name);
        if (!eq(u8, name, "file.quit")) self.quit_armed = false;
        if (eq(u8, name, "ide.restart")) {
            self.restartNow();
        } else if (eq(u8, name, "ide.build_restart")) {
            self.runBuild("");
            self.restart_after_build = self.output.running;
        } else if (eq(u8, name, "ide.build")) {
            self.runBuild("");
        } else if (std.mem.startsWith(u8, name, "debug.")) {
            self.debugCommand(name);
        } else if (eq(u8, name, "ide.run")) {
            self.runBuild("run");
        } else if (eq(u8, name, "ide.test")) {
            self.runBuild("test");
        } else if (eq(u8, name, "file.save")) {
            _ = self.docs.saveActive();
        } else if (eq(u8, name, "file.save_all")) {
            _ = self.docs.saveAll();
        } else if (eq(u8, name, "file.close")) {
            if (self.docs.active()) |d| self.dock.requestClose(d.panel);
        } else if (eq(u8, name, "file.new_project")) {
            self.newProjectDialog();
        } else if (eq(u8, name, "file.open_project")) {
            self.openProjectDialog();
        } else if (eq(u8, name, "file.new_ui")) {
            self.prompt.ask("New UI document (a path ending in .ui.zon):", "ui/untitled.ui.zon", .bind(self, onNewUiName));
        } else if (eq(u8, name, "file.design")) {
            const d = self.docs.active() orelse return self.setStatus("open a .zon document to design it", .{});
            if (!std.mem.endsWith(u8, d.path, ".zon")) return self.setStatus("{s} is not a .zon document", .{d.path});
            self.designer.attach(d) catch |err| self.setStatus("cannot design {s}: {s}", .{ d.path, @errorName(err) });
        } else if (eq(u8, name, "file.refresh")) {
            self.files.reload() catch {};
        } else if (eq(u8, name, "file.settings")) {
            self.openConfig(ide.settings.project_settings, ide.settings.template);
        } else if (eq(u8, name, "file.keybindings")) {
            var arena = std.heap.ArenaAllocator.init(self.gpa);
            defer arena.deinit();
            const text = ide.settings.keymapTemplate(arena.allocator(), &default_bindings) catch return;
            self.openConfig(ide.settings.project_keymap, text);
        } else if (eq(u8, name, "view.reset_layout")) {
            self.dock.loadLayout(self.default_layout) catch |err| self.setStatus("could not reset the layout: {s}", .{@errorName(err)});
        } else if (eq(u8, name, "file.quit")) {
            if (self.docs.anyDirty() and !self.quit_armed) {
                self.quit_armed = true;
                self.setStatus("unsaved changes: Save All first, or choose Quit again to discard them", .{});
            } else self.quit = true;
        } else if (eq(u8, name, "view.files")) {
            self.showPanel(self.files_panel);
        } else if (eq(u8, name, "view.search")) {
            self.showPanel(self.search_panel);
        } else if (eq(u8, name, "view.debug")) {
            self.showPanel(self.debug_dock_panel);
        } else if (eq(u8, name, "view.types")) {
            self.showPanel(self.types_dock_panel);
        } else if (eq(u8, name, "view.stats")) {
            self.showPanel(self.stats_dock_panel);
            self.statsp.start();
        } else if (eq(u8, name, "view.tests")) {
            self.showPanel(self.tests_panel);
            self.testp.refresh();
        } else if (eq(u8, name, "view.git")) {
            self.showPanel(self.git_panel);
            self.gitp.refresh();
        } else if (eq(u8, name, "view.modules")) {
            self.showPanel(self.modules_panel);
        } else if (eq(u8, name, "view.output")) {
            self.showPanel(self.output_panel);
        } else if (eq(u8, name, "view.terminal")) {
            self.showPanel(self.terminal_panel);
            self.terminal.focus();
        } else if (eq(u8, name, "view.welcome")) {
            self.showPanel(self.welcome_panel);
        } else if (eq(u8, name, "view.designer")) {
            if (self.designer.builder) |b| b.setPanelsVisible(true) else self.setStatus("open a .ui.zon document first (File > New UI Document)", .{});
        } else if (eq(u8, name, "editor.definition")) {
            if (self.docs.active()) |d| self.lsp.gotoDefinition(d.editor);
        } else if (eq(u8, name, "nav.back")) {
            self.navigate(false);
        } else if (eq(u8, name, "nav.forward")) {
            self.navigate(true);
        } else if (eq(u8, name, "build.watch_toggle")) {
            self.watch.toggle();
            self.showPanel(self.problems_panel);
        } else if (eq(u8, name, "zig.switch_version")) {
            self.zv.showSwitcher();
        } else if (eq(u8, name, "zig.install_version")) {
            self.zv.showInstaller();
        } else if (eq(u8, name, "comptime.analyze")) {
            self.analyzeComptime();
        } else if (eq(u8, name, "zig.build_zigct")) {
            self.buildZigct();
        } else if (eq(u8, name, "zig.install_zls")) {
            self.zv.installZls();
        } else if (eq(u8, name, "zig.install_zvm")) {
            if (self.zv.zvmInstall() != null) self.setStatus("ZVM is already installed", .{}) else self.zv.offerZvm();
        } else if (eq(u8, name, "project.search_docs")) {
            self.docsearch.show();
        } else if (eq(u8, name, "project.quick_open")) {
            self.quick.show();
        } else if (eq(u8, name, "project.search")) {
            self.showPanel(self.search_panel);
            self.ui.setFocus(self.search.field.node);
        } else if (eq(u8, name, "refactor.rename_handler")) {
            self.beginRename();
        } else if (eq(u8, name, "refactor.move_handler")) {
            self.beginMove();
        } else if (eq(u8, name, "refactor.regenerate")) {
            self.designer.service.commit() catch |err| return self.setStatus("could not regenerate {s}: {s}", .{ ide.handlers.binding_file, @errorName(err) });
            self.setStatus("regenerated {s}", .{ide.handlers.binding_file});
        }
    }

    // ---- UI documents ----

    fn onNewUiName(self: *App, text: []const u8) void {
        var name = std.mem.trim(u8, text, " \t");
        if (name.len == 0) return;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (!std.mem.endsWith(u8, name, ".ui.zon")) name = std.fmt.bufPrint(&buf, "{s}.ui.zon", .{name}) catch return;
        if (self.project.readFile(self.gpa, name, 16)) |existing| {
            self.gpa.free(existing);
            return self.setStatus("{s} already exists", .{name});
        } else |_| {}
        if (std.fs.path.dirname(name)) |dir| self.project.dir.createDirPath(self.io, dir) catch {};
        var doc = zigui.uidoc.Doc.init(self.gpa) catch return;
        defer doc.deinit();
        const zon = doc.toZon(self.gpa) catch return;
        defer self.gpa.free(zon);
        self.project.writeFile(name, zon) catch |err| return self.setStatus("could not create {s}: {s}", .{ name, @errorName(err) });
        // The Zig file that goes with it, where its event handlers will live.
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        if (ide.handlers.companionFor(arena.allocator(), name)) |t| {
            if (self.project.readFile(self.gpa, t.file, 16)) |existing| self.gpa.free(existing) else |_| {
                if (ide.handlers.newFileText(arena.allocator(), t, "")) |body| self.project.writeFile(t.file, body) catch {} else |_| {}
            }
        } else |_| {}
        self.files.reload() catch {};
        self.designer.open(name) catch |err| self.setStatus("could not open {s}: {s}", .{ name, @errorName(err) });
    }

    // ---- renaming a handler ----

    /// The identifier around byte offset `at` of `text`.
    fn wordAt(text: []const u8, at: usize) []const u8 {
        var s = @min(at, text.len);
        var e = s;
        while (s > 0 and (std.ascii.isAlphanumeric(text[s - 1]) or text[s - 1] == '_')) s -= 1;
        while (e < text.len and (std.ascii.isAlphanumeric(text[e]) or text[e] == '_')) e += 1;
        return text[s..e];
    }

    /// The event handler whose name the caret is on, found with a fresh scan kept in `rename_scan`.
    fn handlerAtCaret(self: *App) ?usize {
        const d = self.docs.active() orelse {
            self.setStatus("open the file with the handler and put the caret on its name", .{});
            return null;
        };
        const head = d.editor.core().primaryHead();
        const text = d.editor.textAlloc(self.gpa) catch return null;
        defer self.gpa.free(text);
        const word = wordAt(text, head);
        if (word.len == 0) {
            self.setStatus("put the caret on the handler's name", .{});
            return null;
        }
        if (self.rename_scan) |*old| old.deinit();
        self.rename_scan = ide.handlers.scan(self.gpa, self.project) catch null;
        const sc = &(self.rename_scan orelse return null);
        var found: ?usize = null;
        for (sc.handlers, 0..) |h, i| {
            if (std.mem.eql(u8, h.file, d.path) and std.mem.eql(u8, h.name, word)) found = i;
        }
        if (found == null) self.setStatus("{s} is not an event handler (a method taking *Event)", .{word});
        return found;
    }

    fn beginRename(self: *App) void {
        const i = self.handlerAtCaret() orelse return;
        const word = self.rename_scan.?.handlers[i].name;
        self.rename_index = i;
        self.rename_pending_len = 0;
        var buf: [160]u8 = undefined;
        self.prompt.ask(std.fmt.bufPrint(&buf, "Rename handler {s} to:", .{word}) catch "Rename handler to:", word, .bind(self, onRenameAnswer));
    }

    // ---- moving a handler ----

    /// Offer the structs the handler under the caret can move to.
    fn beginMove(self: *App) void {
        const i = self.handlerAtCaret() orelse return;
        self.rename_index = i;
        const sc = &self.rename_scan.?;
        const h = sc.handlers[i];
        var items: [64]zigui.menu.Item = undefined;
        var labels: [64][160]u8 = undefined;
        var n: usize = 0;
        self.move_count = 0;
        for (sc.containers, 0..) |c, ci| {
            if (n == items.len) break;
            if (std.mem.eql(u8, c.file, h.file) and std.mem.eql(u8, c.name, h.container)) continue;
            items[n] = .{ .label = std.fmt.bufPrint(&labels[n], "{s}: {s}", .{ c.file, c.name }) catch c.name };
            self.move_map[n] = ci;
            n += 1;
        }
        self.move_count = n;
        if (n == 0) return self.setStatus("there is no other struct to move {s} to; create one first", .{h.name});
        self.ui.openMenu(items[0..n], 320, 60, .{ .on_pick = zigui.menu.PickHook.bind(self, onMovePick), .min_width = 260 }) catch {};
    }

    fn moveTarget(self: *App, index: usize) ?ide.handlers.Target {
        if (index >= self.move_count) return null;
        const sc = &(self.rename_scan orelse return null);
        const c = sc.containers[self.move_map[index]];
        return .{ .file = c.file, .container = c.name };
    }

    fn onMovePick(self: *App, index: usize) void {
        const want = self.moveTarget(index) orelse return;
        const sc = &(self.rename_scan orelse return);
        const h = sc.handlers[self.rename_index];
        var unfixed: std.ArrayListUnmanaged(ide.handlers.Reference) = .empty;
        defer freeRefs(self.gpa, &unfixed);
        var plan = ide.handlers.planMove(self.gpa, self.project, sc, h, want, &unfixed) catch |err| {
            return switch (err) {
                error.UsesReceiver => self.setStatus("{s} uses its receiver (self); it cannot become a method of {s}", .{ h.name, want.container }),
                error.NameTaken => self.setStatus("{s} already has a member named {s}", .{ want.container, h.name }),
                else => self.setStatus("cannot move {s}: {s}", .{ h.name, @errorName(err) }),
            };
        };
        plan.deinit();
        self.move_pick = index;
        var buf: [220]u8 = undefined;
        self.prompt.ask(std.fmt.bufPrint(&buf, "Move {s} to {s}: {s}; {d} other uses to fix by hand. Enter to apply:", .{ h.name, want.file, want.container, unfixed.items.len }) catch "Enter to apply the move:", "", .bind(self, onMoveConfirm));
    }

    fn onMoveConfirm(self: *App, _: []const u8) void {
        const want = self.moveTarget(self.move_pick) orelse return;
        const sc = &(self.rename_scan orelse return);
        const h = sc.handlers[self.rename_index];
        var unfixed: std.ArrayListUnmanaged(ide.handlers.Reference) = .empty;
        defer freeRefs(self.gpa, &unfixed);
        self.designer.service.move(h, want, &unfixed) catch |err| return self.setStatus("move failed: {s}", .{@errorName(err)});
        if (unfixed.items.len > 0) {
            self.setStatus("moved {s} to {s}; {d} uses still name the old place, first: {s}:{d}", .{ h.name, want.container, unfixed.items.len, unfixed.items[0].file, unfixed.items[0].line });
        } else self.setStatus("moved {s} to {s}: {s}; {s} updated", .{ h.name, want.file, want.container, ide.handlers.binding_file });
    }

    fn freeRefs(gpa: std.mem.Allocator, list: *std.ArrayListUnmanaged(ide.handlers.Reference)) void {
        for (list.items) |r| {
            gpa.free(r.file);
            gpa.free(r.text);
        }
        list.deinit(gpa);
    }

    /// First Enter: say what would change. Enter again with the same name: do it.
    fn onRenameAnswer(self: *App, answer: []const u8) void {
        const sc = &(self.rename_scan orelse return);
        const h = sc.handlers[self.rename_index];
        const new_name = std.mem.trim(u8, answer, " \t");
        if (new_name.len == 0 or std.mem.eql(u8, new_name, h.name)) return;
        if (!ide.handlers.isIdentifier(new_name)) return self.setStatus("{s} is not a valid name", .{new_name});
        const confirmed = self.rename_pending_len == new_name.len and std.mem.eql(u8, self.rename_pending[0..new_name.len], new_name);
        if (confirmed) {
            self.rename_pending_len = 0;
            self.designer.service.rename(h, new_name) catch |err| return self.setStatus("rename failed: {s}", .{@errorName(err)});
            self.setStatus("renamed {s} to {s}; references and {s} updated", .{ h.name, new_name, ide.handlers.binding_file });
            return;
        }
        var refs: std.ArrayListUnmanaged(ide.handlers.Reference) = .empty;
        defer {
            for (refs.items) |r| {
                self.gpa.free(r.file);
                self.gpa.free(r.text);
            }
            refs.deinit(self.gpa);
        }
        var plan = ide.handlers.planRename(self.gpa, self.project, h, new_name, &refs) catch |err| return self.setStatus("cannot rename: {s}", .{@errorName(err)});
        plan.deinit();
        var files: usize = 0;
        var last: []const u8 = "";
        for (refs.items) |r| {
            if (!std.mem.eql(u8, r.file, last)) files += 1;
            last = r.file;
        }
        if (new_name.len > self.rename_pending.len) return;
        @memcpy(self.rename_pending[0..new_name.len], new_name);
        self.rename_pending_len = new_name.len;
        var buf: [200]u8 = undefined;
        self.prompt.setTitle(std.fmt.bufPrint(&buf, "{s} -> {s}: {d} places in {d} files. Enter again to apply:", .{ h.name, new_name, refs.items.len, files }) catch "Enter again to apply:");
        self.prompt.keepOpen();
    }

    fn poll(self: *App) void {
        self.output.poll();
        if (self.restart_after_build and !self.output.running) {
            self.restart_after_build = false;
            if (self.output.exit_code == 0) self.restartNow() else self.setStatus("build failed: not restarting", .{});
        }
        self.search.poll();
        self.quick.poll();
        self.docsearch.poll();
        if (self.quick.generation != self.modules_seen) {
            self.modules_seen = self.quick.generation;
            self.modules.setRoots(self.quick.modRoots()) catch {};
        }
        self.zv.poll();
        self.gitp.poll();
        self.testp.poll();
        self.pollDebug();
        self.pollComptime();
        self.watch.poll();
        self.docs.poll();
        self.lsp.poll();
        self.terminal.poll();
        self.designer.poll();
        const doc_msg = self.docs.statusText();
        const msg = if (doc_msg.len > 0) doc_msg else if (self.comptimeStatus().len > 0) self.comptimeStatus() else if (self.files.statusText().len > 0) self.files.statusText() else if (self.designer.problemText().len > 0) self.designer.problemText() else self.lsp.statusText();
        if (!std.mem.eql(u8, msg, self.status.props.text.bytes)) self.status.setText(msg) catch {};
    }
};

fn runCommand(app: *App, ui: *Ui, cmd: []const u8) void {
    if (std.mem.startsWith(u8, cmd, "sleep ")) {
        const ms = std.fmt.parseInt(u64, cmd["sleep ".len..], 10) catch 0;
        // Sleep in slices, polling workers (debugger, build...) as the real loop would.
        var left = ms;
        while (left > 0) {
            const slice: u64 = @min(left, 50);
            var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = @intCast(@as(u64, slice) * 1_000_000) };
            _ = std.os.linux.nanosleep(&ts, null);
            app.poll();
            left -= slice;
        }
        app.poll();
        return;
    }
    const sp = std.mem.indexOfScalar(u8, cmd, ' ') orelse return;
    const verb = cmd[0..sp];
    const rest = cmd[sp + 1 ..];
    if (std.mem.eql(u8, verb, "open")) {
        // path[:line[:col]]
        var path = rest;
        var line: u32 = 0;
        var col: u32 = 1;
        var nums: [2]u32 = undefined;
        var n: usize = 0;
        while (n < 2) {
            const c = std.mem.lastIndexOfScalar(u8, path, ':') orelse break;
            const v = std.fmt.parseInt(u32, path[c + 1 ..], 10) catch break;
            nums[n] = v;
            n += 1;
            path = path[0..c];
        }
        if (n == 1) line = nums[0];
        if (n == 2) {
            line = nums[1];
            col = nums[0];
        }
        app.openAt(path, line, col);
    } else if (std.mem.eql(u8, verb, "stats")) {
        // `stats LABEL`: log heap and resident memory (for watching growth in a long idle run).
        var a: [32]u8 = undefined;
        var b: [32]u8 = undefined;
        var c2: [32]u8 = undefined;
        std.log.info("stats {s}: heap live {s}, peak {s}, allocs {d}, resident {s}", .{
            rest, ide.stats.fmtBytes(&a, app.counting.live.load(.monotonic)), ide.stats.fmtBytes(&b, app.counting.peak.load(.monotonic)),
            app.counting.allocs.load(.monotonic), ide.stats.fmtBytes(&c2, ide.stats.residentBytes(app.io) orelse 0),
        });
    } else if (std.mem.eql(u8, verb, "cmd")) {
        _ = ui.invokeCommand(rest);
    } else if (std.mem.eql(u8, verb, "ask")) {
        // Answer the prompt bar: type the text and press Enter.
        ui.textInput(rest);
        ui.key(.enter, .{}, true, false);
        ui.key(.enter, .{}, false, false);
    } else if (std.mem.eql(u8, verb, "search")) {
        app.dock.activatePanel(app.search_panel);
        app.search.setQuery(rest);
        app.search.start();
    } else if (std.mem.eql(u8, verb, "searchstd")) {
        app.dock.activatePanel(app.search_panel);
        app.search.setIncludeStd(true);
        app.search.setQuery(rest);
        app.search.start();
    } else if (std.mem.eql(u8, verb, "type")) {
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
            } else last = p;
        }
        const k = zigui.keys.parseKey(last) orelse .unknown;
        ui.key(k, mods, true, false);
        ui.key(k, mods, false, false);
    } else if (std.mem.eql(u8, verb, "wheel")) {
        var nums = std.mem.tokenizeScalar(u8, rest, ' ');
        const x = std.fmt.parseFloat(f32, nums.next() orelse return) catch return;
        const y = std.fmt.parseFloat(f32, nums.next() orelse return) catch return;
        const dy = std.fmt.parseFloat(f32, nums.next() orelse return) catch return;
        ui.pointerMove(x, y);
        ui.wheel(x, y, 0, dy);
    } else if (std.mem.eql(u8, verb, "rclick")) {
        var nums = std.mem.tokenizeScalar(u8, rest, ' ');
        const x = std.fmt.parseFloat(f32, nums.next() orelse return) catch return;
        const y = std.fmt.parseFloat(f32, nums.next() orelse return) catch return;
        ui.pointerMove(x, y);
        ui.pointerButtonEx(x, y, 3, true, 1);
        ui.pointerButtonEx(x, y, 3, false, 1);
    } else if (std.mem.eql(u8, verb, "click") or std.mem.eql(u8, verb, "move")) {
        var nums = std.mem.tokenizeScalar(u8, rest, ' ');
        const x = std.fmt.parseFloat(f32, nums.next() orelse return) catch return;
        const y = std.fmt.parseFloat(f32, nums.next() orelse return) catch return;
        ui.pointerMove(x, y);
        if (verb[0] == 'c') {
            ui.pointerButtonEx(x, y, 1, true, 1);
            ui.pointerButtonEx(x, y, 1, false, 1);
        }
    }
}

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
    // Everything allocates through this wrapper, so the Performance panel can show heap use.
    // ZIGUI_LEAK_TRACE=1: allocate from a SafeAllocator that records 24 frames per allocation, so the
    // report at exit (it prints what was never freed) says where each leak was allocated.
    const leak_trace = init.environ_map.get("ZIGUI_LEAK_TRACE") != null;
    var traced: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{ .stack_trace_frames = 24 });
    defer if (leak_trace) {
        _ = traced.deinit();
    };
    var counting = ide.stats.CountingAllocator.init(if (leak_trace) traced.allocator() else init.gpa);
    const gpa = counting.allocator();
    var frame_stats: ide.stats.FrameStats = .{};
    // (App.counting is set once `app` exists, below.)
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const dir_arg: []const u8 = if (args.len > 1) args[1] else ".";

    _ = comptime blk: {
        const _a = struct { payload: u32 };
        const _lst = std.ArrayList(_a);
        const _b: _lst = .empty;
            
        _ = _b;
            
        break :blk false;
    };

    const reopen = try ide.relaunch.openFilesFrom(init.arena.allocator(), if (args.len > 2) args[2..] else &.{});
    var project = ide.Project.open(gpa, io, dir_arg) catch |err| {
        std.log.err("could not open project folder {s}: {s}", .{ dir_arg, @errorName(err) });
        return err;
    };
    defer project.close();

    try sdl.init();
    defer sdl.quit();
    var title_buf: [256]u8 = undefined;
    const title: [:0]const u8 = std.fmt.bufPrintSentinel(&title_buf, "zigui ide - {s}", .{project.name}, 0) catch "zigui ide";
    var window = sdl.Window.create(title, 1500, 860) catch |err| {
        std.log.err("could not create window: {s} ({s})", .{ @errorName(err), sdl.lastError() });
        return err;
    };
    defer window.destroy();

    var ui = try Ui.init(gpa);
    ui.clock = sdl.ticksNs;
    ui.wake = sdl.wake;
    defer ui.deinit();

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

    const scripted = init.environ_map.get("ZIGUI_SCREENSHOT") != null;
    var app: App = .{ .counting = &counting, .dry_restart = scripted, .session_enabled = !scripted or init.environ_map.get("ZIGUI_SESSION") != null, .gpa = gpa, .io = io, .ui = &ui, .project = &project, .dock = undefined };
    defer if (app.cond_file) |f| gpa.free(f);
    defer {
        for ([_]?[]u8{ app.call_file, app.call_path, app.last_call_path, app.last_call_args }) |x| if (x) |b| gpa.free(b);
    }
    app.nav = ide.nav_history.History.init(gpa);
    defer app.nav.deinit();
    defer if (app.rename_scan) |*sc| sc.deinit();
    app.environ = init.environ_map;
    app.base_font_size = ui.theme.font_size;
    app.loaded = try ide.settings.load(gpa, io, &project, init.environ_map);
    defer app.loaded.deinit();
    defer gpa.free(app.default_layout);

    ui.tree.get(ui.tree.root).?.style = .{ .direction = .column };
    ui.tree.get(ui.tree.root).?.visual = .{ .background = zigui.Color.rgb(24, 25, 29) };
    
    
    // Add Menu Bar
    const bar = try zigui.MenuBar.create(&ui, ui.tree.root, .{});
    defer bar.destroy();
    app.menubar = bar;
    
    const dock = try zigui.Dock.create(&ui, ui.tree.root, .{ .style = .{ .grow = 1 } });
    app.dock = dock;
    app.prompt = try ide.prompt.Prompt.create(&ui, ui.tree.root);
    defer app.prompt.destroy();
    app.file_dialog = try zigui.file_dialog.FileDialog.create(&ui, io, ui.tree.root);
    defer app.file_dialog.destroy();
    if (std.process.executablePathAlloc(io, gpa)) |exe| {
        defer gpa.free(exe);
        app.zigui_root = try ide.new_project.findZiguiRoot(gpa, io, exe, init.environ_map);
    } else |_| {}
    defer if (app.zigui_root) |r| gpa.free(r);
    // The bottom bar: the status text, and the Zig version button on its right.
    const status_row = try ui.tree.create(.{ .style = .{ .direction = .row, .align_items = .center, .shrink = 0 } });
    try ui.tree.appendChild(ui.tree.root, status_row);
    app.status = try ui.add(zigui.Label, status_row, .{ .style = .{ .padding = zigui.style.Edges.xy(8, 3), .shrink = 1, .grow = 1 } });

    // Center: a welcome tab that documents open beside.
    const welcome = try dock.addPanel("Welcome");
    app.welcome_panel = welcome;
    ui.tree.get(welcome.content).?.style = .{ .direction = .column, .grow = 1, .padding = zigui.style.Edges.all(16), .gap = zigui.Length.px(8) };
    _ = try ui.add(zigui.Label, welcome.content, .{ .text = project.name, .size = 20 });
    _ = try ui.add(zigui.Label, welcome.content, .{ .text = "Double-click a file to open it; a .ui.zon file opens in the UI designer (File > New UI Document to start one)." });
    for ([_][]const u8{
        "Ctrl+S save   Ctrl+Shift+S save all   Ctrl+W close   Ctrl+F find   Ctrl+H replace   Ctrl+Shift+F find in project",
        "F5 run   Ctrl+B build   Ctrl+Shift+T test   Ctrl+Shift+F5 build and restart   Ctrl+Shift+F6 restart the IDE",
        "F12 go to definition   Ctrl+Space suggestions   Ctrl+` terminal   F2 rename handler",
    }) |line| _ = try ui.add(zigui.Label, welcome.content, .{ .text = line, .font = .mono });
    try dock.dockTab(welcome, null);

    // Suggestions that work with no language server: words in the file, plus
    // Zig names and the standard library read from source (std.zig.Ast).
    // Use the Zig version the project asks for (.zigversion or build.zig.zon), when
    // ZVM has it: this runs before `zig env` below so everything sees the right one.
    const auto = ide.zvm.autoSwitch(gpa, io, init.environ_map, project.dir);
    defer auto.deinit(gpa);
    if (auto.switched) std.log.info("zvm: switched to Zig {s} for this project", .{auto.wanted.?});
    if (auto.failed) std.log.warn("zvm: could not switch to Zig {s}", .{auto.wanted.?});
    const zig_info = ide.zig_complete.locateZig(gpa, io);
    defer if (zig_info) |zi| zi.deinit(gpa);
    const std_dir: ?[]const u8 = if (zig_info) |zi| zi.std_dir else null;
    const zig_version: []const u8 = if (zig_info) |zi| zi.version else "";
    if (zig_info == null) std.log.warn("could not run `zig env`; standard library completion is off", .{});
    const zig_completer = try ide.zig_complete.ZigCompleter.create(gpa, io, std_dir);
    defer zig_completer.destroy();
    const completion = try zigui.completion.Completion.create(&ui);
    defer completion.destroy();
    try completion.addProvider(zig_completer.provider());
    const hover = try zigui.hover.Hover.create(&ui);
    defer hover.destroy();
    try hover.addProvider(zig_completer.hoverProvider());
    const signature = try zigui.hover.SignatureHelp.create(&ui);
    defer signature.destroy();
    try signature.addProvider(zig_completer.signatureProvider());
    // A language server, if one is installed (ZIGUI_ZLS=/path/to/zls, else `zls` on PATH).
    // It adds diagnostics, completions, hover, parameter hints and go to definition
    // to the offline ones; without it everything above still works.
    const lsp = try ide.lsp_assist.Assist.create(&ui, io, project.root);
    defer lsp.destroy();
    app.lsp = lsp;
    lsp.wake = sdl.wake;
    lsp.completion = completion;
    lsp.hover = hover;
    lsp.signature = signature;
    lsp.on_open = ide.output_panel.OpenHook.bind(&app, App.openAt);
    // The language server that goes with this Zig: the setting or ZIGUI_ZLS if given, else the
    // best match found on PATH and in the usual install folders (see zls_locate).
    var zls_arena = std.heap.ArenaAllocator.init(gpa);
    defer zls_arena.deinit();
    const zls_configured = if (app.loaded.settings.language_server.len > 0) app.loaded.settings.language_server else (init.environ_map.get("ZIGUI_ZLS") orelse "");
    if (try ide.zls_locate.find(zls_arena.allocator(), io, init.environ_map, zig_version, zls_configured)) |found| {
        try lsp.addServer(&zigui.syntax.zig, "zig", &.{found.path});
        lsp.setNote(found.note);
    } else lsp.setNote(try ide.zls_locate.missingNote(zls_arena.allocator(), if (zig_version.len > 0) zig_version else "(unknown)", zls_configured));
    try completion.addProvider(lsp.completionProvider());
    try hover.addProvider(lsp.hoverProvider());
    try signature.addProvider(lsp.signatureProvider());
    app.docs = try ide.Documents.create(&ui, dock, &project, io, .{ .anchor = welcome });
    defer app.docs.destroy();
    app.docs.enableCompletion(completion, zig_completer);
    app.docs.enableHints(hover, signature);

    app.docs.enableLsp(lsp);
    app.docs.on_saved = .{ .ctx = &app, .call = App.savedThunk };
    app.applySettings();
    app.designer = try ide.designer.Designer.create(&ui, dock, app.docs, &project, io, .{ .center = welcome });
    defer app.designer.destroy();

    const files_panel = try dock.addPanel("Files");
    app.files_panel = files_panel;
    app.files = try ide.FilesPanel.create(&ui, files_panel.content, &project, .{
        .on_open = ide.files_panel.OpenFileHook.bind(&app, App.openFile),
        .prompt = app.prompt,
        .on_changed = ide.files_panel.ChangeHook.bind(&app, App.fileChanged),
    });
    defer app.files.destroy();
    try dock.dockRoot(files_panel, .left, 280);

    const search_panel = try dock.addPanel("Search");
    app.search_panel = search_panel;
    app.search = try ide.SearchPanel.create(&ui, search_panel.content, &project, .{ .on_open = ide.output_panel.OpenHook.bind(&app, App.openAt), .wake = sdl.wake, .std_dir = std_dir });
    defer app.search.destroy();
    const cache_root: ?[]u8 = ide.settings.cacheDir(gpa, init.environ_map) catch null;
    defer if (cache_root) |d| gpa.free(d);
    const translate_dir: ?[]u8 = if (cache_root) |d| std.fs.path.join(gpa, &.{ d, "translate-c" }) catch null else null;
    defer if (translate_dir) |d| gpa.free(d);
    app.quick = try ide.QuickOpen.create(&ui, ui.tree.root, &project, std_dir, .{
        .on_open = ide.output_panel.OpenHook.bind(&app, App.openAt),
        .on_docs = ide.quick_open.DocsHook.bind(&app, App.docsFor),
        .wake = sdl.wake,
        .modules = if (app.loaded.settings.index_dependencies) .{
            .project_root = project.root,
            .global_cache = if (zig_info) |zi| (if (zi.global_cache_dir.len > 0) zi.global_cache_dir else null) else null,
            .translate_cache = translate_dir,
        } else null,
    });
    defer app.quick.destroy();
    const modules_panel = try dock.addPanel("Modules");
    app.modules_panel = modules_panel;
    app.modules = try ide.ModulesPanel.create(&ui, modules_panel.content, io, std_dir, .{ .on_open = ide.output_panel.OpenHook.bind(&app, App.openAt) });
    defer app.modules.destroy();
    try dock.dockTab(modules_panel, files_panel);
    dock.activatePanel(files_panel);
    const git_panel = try dock.addPanel("Git");
    app.git_panel = git_panel;
    app.gitp = try ide.GitPanel.create(&ui, git_panel.content, io, project.root, .{
        .on_open = ide.output_panel.OpenHook.bind(&app, App.openAt),
        .overlay = ui.tree.root,
        .environ = init.environ_map,
        .wake = sdl.wake,
    });
    defer app.gitp.destroy();
    try dock.dockTab(git_panel, files_panel);
    dock.activatePanel(files_panel);
    app.docsearch = try ide.doc_search.DocSearch.create(&ui, ui.tree.root, app.quick, .{
        .on_open = ide.output_panel.OpenHook.bind(&app, App.openAt),
        .on_web = ide.doc_search.WebHook.bind(&app, App.openWeb),
    });
    defer app.docsearch.destroy();
    try dock.dockTab(search_panel, files_panel);
    dock.activatePanel(files_panel);

    const output_panel = try dock.addPanel("Output");
    app.output = try ide.OutputPanel.create(&ui, output_panel.content, .{ .style = .{ .grow = 1 }, .on_open = ide.output_panel.OpenHook.bind(&app, App.openAt) });
    defer app.output.destroy();
    app.output_panel = output_panel;
    const settings_dir: ?[]u8 = ide.settings.globalDir(gpa, init.environ_map) catch null;
    defer if (settings_dir) |d| gpa.free(d);
    const zvm_install_override: ?[]const u8 = init.environ_map.get("ZIGUI_ZVM_INSTALL");
    app.zv = try ide.zig_versions.Versions.create(&ui, ui.tree.root, io, init.environ_map, .{
        .output = app.output,
        .button_parent = status_row,
        .command = "zig.switch_version",
        .global_dir = settings_dir,
        .wake = sdl.wake,
        .on_restart = ide.zig_versions.VoidHook.bind(&app, App.restartNow),
        .show_output = ide.zig_versions.VoidHook.bind(&app, App.showOutputPanel),
        .install_argv = if (zvm_install_override) |c| &.{ "sh", "-c", c } else null,
    });
    defer app.zv.destroy();
    try dock.dockRoot(output_panel, .bottom, 220);
    // Problems: errors from `zig build --watch` (off until started or enabled in the settings).
    const problems_panel = try dock.addPanel("Problems");
    app.problems_panel = problems_panel;
    app.watch = try ide.WatchPanel.create(&ui, problems_panel.content, &project, app.docs, .{
        .on_open = ide.output_panel.OpenHook.bind(&app, App.openAt),
        .wake = sdl.wake,
        .step = app.loaded.settings.build_watch_step,
        .incremental = app.loaded.settings.build_watch_incremental,
    });
    defer app.watch.destroy();
    app.watch_ready = true;
    try hover.addProvider(app.watch.hoverProvider());
    app.ct_arena = std.heap.ArenaAllocator.init(gpa);
    defer app.comptimeShutdown();
    app.ct_completion = completion;
    app.ct_completer = .{ .gpa = gpa, .docs = app.docs, .project = &project, .service = &app.ct_service, .graph = &app.ct_graph, .mode = &app.loaded.settings.comptime_analysis, .ensure = ide.comptime_complete.EnsureHook.bind(&app, App.ensureComptime) };
    defer app.ct_completer.deinit();
    try completion.addProvider(app.ct_completer.provider());
    app.ct_hover = .{ .gpa = gpa, .docs = app.docs, .project = &project, .service = &app.ct_service, .mode = &app.loaded.settings.comptime_analysis };
    try hover.addProvider(app.ct_hover.provider());
    try dock.dockTab(problems_panel, output_panel);
    const tests_panel = try dock.addPanel("Tests");
    app.tests_panel = tests_panel;
    app.zig_version = zig_version;
    app.zig_lib_dir = if (std_dir) |sd| (std.fs.path.dirname(sd) orelse "") else "";
    app.testp = try ide.TestPanel.create(&ui, tests_panel.content, io, &project, .{
        .on_open = ide.output_panel.OpenHook.bind(&app, App.openAt),
        .wake = sdl.wake,
    });
    defer app.testp.destroy();
    try dock.dockTab(tests_panel, output_panel);
    // The debugger: the adapter, the session, breakpoints from .zigide/debug.zon, the panel and the editor marks.
    app.dbg = try ide.debugger.Debugger.create(gpa, io, &project, init.environ_map, .{ .wake = sdl.wake, .adapter_path = app.loaded.settings.debug_adapter_path });
    defer app.dbg.destroy();
    const debug_panel = try dock.addPanel("Debug");
    app.debug_dock_panel = debug_panel;
    app.dbgp = try ide.DebugPanel.create(&ui, debug_panel.content, app.dbg, .{ .on_open = ide.output_panel.OpenHook.bind(&app, App.openAt) });
    defer app.dbgp.destroy();
    try dock.dockTab(debug_panel, output_panel);
    const types_panel = try dock.addPanel("Types");
    app.types_dock_panel = types_panel;
    app.typesp = try ide.TypesPanel.create(&ui, types_panel.content, app.dbg, .{ .on_open = ide.output_panel.OpenHook.bind(&app, App.openAt) });
    defer app.typesp.destroy();
    try dock.dockTab(types_panel, output_panel);
    app.dbg.session.on_custom = ide.dap_session.CustomHook.bind(app.typesp, ide.TypesPanel.onCustom);
    const stats_panel = try dock.addPanel("Performance");
    app.stats_dock_panel = stats_panel;
    app.statsp = try ide.StatsPanel.create(&ui, stats_panel.content, io, app.docs, .{ .counting = &counting, .frames = &frame_stats, .dock = dock, .panel = stats_panel });
    defer app.statsp.destroy();
    try dock.dockTab(stats_panel, output_panel);
    dock.activatePanel(output_panel);
    app.dbg.on_change = ide.dap_session.ChangeHook.bind(&app, App.debugChanged);
    app.docs.on_gutter = .{ .ctx = &app, .call = App.gutterThunk };
    app.docs.on_run = .{ .ctx = &app, .call = App.runThunk };
    app.debug_ready = true;
    app.debugChanged();
    dock.activatePanel(output_panel);
    if (app.loaded.settings.build_watch) {
        app.prev_build_watch = true;
        app.watch.start();
    }

    // The terminal shares the bottom group with Output.
    const terminal_panel = try dock.addPanel("Terminal");
    app.terminal_panel = terminal_panel;
    app.terminal = try ide.TerminalPanel.create(&ui, terminal_panel.content, .{
        .cwd = project.root,
        .environ = init.environ_map,
        .wake = sdl.wake,
        .argv = if (app.loaded.settings.shell.len > 0) &.{app.loaded.settings.shell} else &.{},
    });
    defer app.terminal.destroy();
    try dock.dockTab(terminal_panel, output_panel);
    dock.activatePanel(output_panel);

    // Commands (menus and shortcuts refer to them by name).
    inline for (.{
        .{ "file.new_project", "New Project..." },
        .{ "file.open_project", "Open Project..." },
        .{ "file.new_ui", "New UI Document..." },
        .{ "file.design", "Design This Document" },
        .{ "file.save", "Save" },
        .{ "file.save_all", "Save All" },
        .{ "file.close", "Close Document" },
        .{ "file.refresh", "Refresh Files" },
        .{ "file.settings", "Settings" },
        .{ "file.keybindings", "Keyboard Shortcuts File" },
        .{ "file.quit", "Quit" },
        .{ "edit.undo", "Undo" },
        .{ "edit.redo", "Redo" },
        .{ "edit.cut", "Cut" },
        .{ "edit.copy", "Copy" },
        .{ "edit.paste", "Paste" },
        .{ "edit.select_all", "Select All" },
        .{ "edit.find", "Find..." },
        .{ "edit.replace", "Replace..." },
        .{ "project.search", "Find in Project..." },
        .{ "project.quick_open", "Go to File, Function or Type..." },
        .{ "project.search_docs", "Search Documentation..." },
        .{ "editor.definition", "Go to Definition" },
        .{ "refactor.rename_handler", "Rename Event Handler..." },
        .{ "refactor.move_handler", "Move Event Handler..." },
        .{ "refactor.regenerate", "Regenerate ui_actions.zig" },
        .{ "view.files", "Files" },
        .{ "view.search", "Search" },
        .{ "view.modules", "Modules" },
        .{ "view.git", "Git" },
        .{ "view.tests", "Tests" },
        .{ "view.output", "Output" },
        .{ "view.terminal", "Terminal" },
        .{ "view.designer", "UI Designer Panels" },
        .{ "view.welcome", "Welcome and Shortcuts" },
        .{ "view.reset_layout", "Reset Panel Layout" },
        .{ "zig.switch_version", "Switch Zig Version..." },
        .{ "zig.install_version", "Install Zig Version..." },
        .{ "zig.install_zls", "Install ZLS for This Zig Version" },
        .{ "zig.install_zvm", "Install ZVM..." },
        .{ "nav.back", "Go Back" },
        .{ "nav.forward", "Go Forward" },
        .{ "build.watch_toggle", "Check Errors Continuously (zig build --watch)" },
        .{ "ide.build", "Build" },
        .{ "ide.run", "Run Without Debugging" },
        .{ "debug.start", "Start Debugging / Continue" },
        .{ "debug.stop", "Stop Debugging" },
        .{ "debug.comptime_here", "Debug Comptime Block at Cursor" },
        .{ "debug.comptime_call", "Run Function at Comptime with Arguments..." },
        .{ "debug.comptime_build", "Debug Comptime Evaluation of the Build" },
        .{ "debug.toggle_compile_log", "Comptime: Stop at @compileLog" },
        .{ "debug.toggle_comptime_std", "Comptime: Step into the Standard Library" },
        .{ "debug.toggle_compile_error", "Comptime: Stop at Compile Errors" },
        .{ "zig.build_zigct", "Build Comptime Debugger (zigct)" },
        .{ "comptime.analyze", "Comptime: Analyze File" },
        .{ "debug.toggle_breakpoint", "Toggle Breakpoint" },
        .{ "debug.breakpoint_condition", "Breakpoint Condition..." },
        .{ "debug.step_over", "Step Over" },
        .{ "debug.step_in", "Step Into" },
        .{ "debug.step_out", "Step Out" },
        .{ "debug.remove_breakpoints", "Remove All Breakpoints" },
        .{ "view.debug", "Debug" },
        .{ "view.types", "Types (comptime debugging)" },
        .{ "view.stats", "Performance (memory and frame times)" },
        .{ "ide.test", "Run Tests" },
        .{ "ide.build_restart", "Build and Restart the IDE" },
        .{ "ide.restart", "Restart the IDE" },
    }) |c| {
        _ = try ui.registerCommand(c[0], .{
            .title = c[1],
            .run = zigui.event.Callback.bind(&app, App.onCommand),
        });
    }

    for (default_bindings) |b| {
        ui.bindShortcut(b[0], b[1], .app, null) catch |err| std.log.warn("cannot bind {s}: {s}", .{ b[0], @errorName(err) });
    }
    app.applyKeymap();

    // The menu bar.
    try bar.addMenu("File", &.{
        .{ .label = "New Project...", .command = "file.new_project" },
        .{ .label = "Open Project...", .command = "file.open_project" },
        .{ .separator = true },
        .{ .label = "New UI Document...", .command = "file.new_ui" },
        .{ .label = "Design This Document", .command = "file.design" },
        .{ .separator = true },
        .{ .label = "Save", .command = "file.save" },
        .{ .label = "Save All", .command = "file.save_all" },
        .{ .label = "Close Document", .command = "file.close" },
        .{ .separator = true },
        .{ .label = "Refresh Files", .command = "file.refresh" },
        .{ .separator = true },
        .{ .label = "Settings", .command = "file.settings" },
        .{ .label = "Keyboard Shortcuts File", .command = "file.keybindings" },
        .{ .separator = true },
        .{ .label = "Check Errors Continuously", .command = "build.watch_toggle" },
        .{ .separator = true },
        .{ .label = "Build and Restart the IDE", .command = "ide.build_restart" },
        .{ .label = "Restart the IDE", .command = "ide.restart" },
        .{ .label = "Quit", .command = "file.quit" },
    }, null);
    try bar.addMenu("Edit", &.{
        .{ .label = "Undo", .command = "edit.undo" },
        .{ .label = "Redo", .command = "edit.redo" },
        .{ .separator = true },
        .{ .label = "Cut", .command = "edit.cut" },
        .{ .label = "Copy", .command = "edit.copy" },
        .{ .label = "Paste", .command = "edit.paste" },
        .{ .label = "Select All", .command = "edit.select_all" },
        .{ .separator = true },
        .{ .label = "Find...", .command = "edit.find" },
        .{ .label = "Replace...", .command = "edit.replace" },
        .{ .label = "Find in Project...", .command = "project.search" },
        .{ .label = "Go to File, Function or Type...", .command = "project.quick_open" },
        .{ .label = "Search Documentation...", .command = "project.search_docs" },
        .{ .separator = true },
        .{ .label = "Go to Definition", .command = "editor.definition" },
        .{ .label = "Go Back", .command = "nav.back" },
        .{ .label = "Go Forward", .command = "nav.forward" },
    }, null);
    try bar.addMenu("Refactor", &.{
        .{ .label = "Rename Event Handler...", .command = "refactor.rename_handler" },
        .{ .label = "Move Event Handler...", .command = "refactor.move_handler" },
        .{ .label = "Regenerate ui_actions.zig", .command = "refactor.regenerate" },
    }, null);
    try bar.addMenu("View", &.{
        .{ .label = "Files", .command = "view.files" },
        .{ .label = "Search", .command = "view.search" },
        .{ .label = "Modules", .command = "view.modules" },
        .{ .label = "Git", .command = "view.git" },
        .{ .label = "Tests", .command = "view.tests" },
        .{ .label = "Output", .command = "view.output" },
        .{ .label = "Terminal", .command = "view.terminal" },
        .{ .label = "Performance", .command = "view.stats" },
        .{ .separator = true },
        .{ .label = "UI Designer Panels", .command = "view.designer" },
        .{ .separator = true },
        .{ .label = "Welcome and Shortcuts", .command = "view.welcome" },
        .{ .separator = true },
        .{ .label = "Reset Panel Layout", .command = "view.reset_layout" },
    }, null);
    try bar.addMenu("Debug", &.{
        .{ .label = "Start Debugging / Continue", .command = "debug.start" },
        .{ .label = "Run Without Debugging", .command = "ide.run" },
        .{ .label = "Stop Debugging", .command = "debug.stop" },
        .{ .label = "Debug Comptime Block at Cursor", .command = "debug.comptime_here" },
        .{ .label = "Run Function at Comptime with Arguments...", .command = "debug.comptime_call" },
        .{ .label = "Debug Comptime Evaluation of the Build", .command = "debug.comptime_build" },
        .{ .label = "Comptime: Stop at Compile Errors", .command = "debug.toggle_compile_error" },
        .{ .label = "Comptime: Stop at @compileLog", .command = "debug.toggle_compile_log" },
        .{ .label = "Comptime: Step into the Standard Library", .command = "debug.toggle_comptime_std" },
        .{ .separator = true },
        .{ .label = "Step Over", .command = "debug.step_over" },
        .{ .label = "Step Into", .command = "debug.step_in" },
        .{ .label = "Step Out", .command = "debug.step_out" },
        .{ .separator = true },
        .{ .label = "Toggle Breakpoint", .command = "debug.toggle_breakpoint" },
        .{ .label = "Breakpoint Condition...", .command = "debug.breakpoint_condition" },
        .{ .label = "Remove All Breakpoints", .command = "debug.remove_breakpoints" },
        .{ .label = "Debug Panel", .command = "view.debug" },
        .{ .label = "Types Panel", .command = "view.types" },
    }, null);
    try bar.addMenu("Zig", &.{
        .{ .label = "Switch Zig Version...", .command = "zig.switch_version" },
        .{ .label = "Install Zig Version...", .command = "zig.install_version" },
        .{ .label = "Install ZLS for This Zig Version", .command = "zig.install_zls" },
        .{ .label = "Comptime: Analyze File", .command = "comptime.analyze" },
        .{ .label = "Build Comptime Debugger (zigct)", .command = "zig.build_zigct" },
        .{ .separator = true },
        .{ .label = "Install ZVM...", .command = "zig.install_zvm" },
    }, null);
    try bar.addMenu("Build", &.{
        .{ .label = "Build", .command = "ide.build" },
        .{ .label = "Run Without Debugging", .command = "ide.run" },
        .{ .label = "Run Tests", .command = "ide.test" },
        .{ .separator = true },
        .{ .label = "Build and Restart the IDE", .command = "ide.build_restart" },
    }, null);

    if (init.environ_map.get("ZIGUI_STATS_LOG")) |v| {
        app.stats_log_ms = std.fmt.parseInt(u64, v, 10) catch 0;
        if (app.stats_log_ms > 0) _ = ui.setTimer(1000, zigui.event.Callback.bind(&app, App.onStatsLog)) catch {};
    }
    app.syncMenuChecks();
    app.default_layout = try dock.saveLayout(gpa);
    var restored = false;
    if (app.session_enabled and app.loaded.settings.restore_session and reopen.len == 0) {
        if (ide.session.load(gpa, &project)) |loaded_session| {
            var sess = loaded_session;
            defer sess.deinit();
            sess.restore(app.docs, dock, app.designer);
            restored = true;
        }
    }
    if (!restored) {
        for (reopen) |rel| _ = app.docs.open(rel, 0, 0) catch {};
    }

    // ZVM questions (install ZVM; install the project's Zig version) wait until the window exists.
    app.zv.startup(auto.wanted, auto.missing);

    const commands = try gpa.alloc(zigui.draw_list.Command, 32768);
    defer gpa.free(commands);
    const glyphs = try gpa.alloc(zigui.draw_list.Glyph, 65536);
    defer gpa.free(glyphs);
    var list = zigui.DrawList.init(commands, glyphs);
    var prewarmed_scale: f32 = 0;
    var presenter: WindowPresenter = .{ .window = &window };
    var renderer = try zigui.software_backend.SoftwareBackend.init(gpa, presenter.presenter());
    defer renderer.deinit();
    const backend = renderer.backend();

    var force = true;
    var last_frame_ms: u64 = 0;
    const screenshot = init.environ_map.get("ZIGUI_SCREENSHOT");
    var script = std.mem.tokenizeScalar(u8, init.environ_map.get("ZIGUI_SCRIPT") orelse "", ';');
    var text_input_on = false;
    var running = true;
    defer app.saveSession();
    while (running and !app.quit) {
        const frame_t0 = sdl.ticksNs();
        _ = ui.tick(sdl.ticks());
        app.poll();
        app.statsp.poll();
        ui.update();
        app.driftBreakpoints(); // the editors have moved their markers now
        if (force or ui.isDirty()) {
            const px = window.pixelSize();
            const scale = window.scale();
            if (scale != prewarmed_scale) {
                prewarmed_scale = scale;
                for (0..ui.text.fonts.items.len) |f| {
                    ui.text.prewarmAscii(@intCast(f), ui.theme.font_size * scale);
                    ui.text.prewarmAscii(@intCast(f), 15 * scale);
                }
            }
            try ui.renderFrame(backend, &list, .{ .pixel_w = px.w, .pixel_h = px.h, .scale = scale, .clear = zigui.Color.black });
            force = false;
            last_frame_ms = sdl.ticks();
            frame_stats.record(sdl.ticksNs() - frame_t0);
        }
        ui.endFrame();

        if (screenshot != null) {
            if (script.next()) |cmd| {
                runCommand(&app, &ui, cmd);
                continue;
            }
            const img = try backend.readback(gpa);
            defer img.deinit(gpa);
            const png = try zigui.png.encodeRgba(gpa, img.rgba, img.width, img.height);
            defer gpa.free(png);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = screenshot.?, .data = png });
            std.log.info("wrote {s}: {d}x{d}", .{ screenshot.?, img.width, img.height });
            return;
        }

        if (ui.textInputRect()) |r| {
            if (!text_input_on) sdl.startTextInput(&window);
            text_input_on = true;
            sdl.setTextInputArea(&window, r.x, r.y, r.w, r.h);
        } else if (text_input_on) {
            sdl.stopTextInput(&window);
            text_input_on = false;
        }

        sdl.setUiCursor(ui.cursor());
        const timeout: i32 = if (ui.nextWakeMs()) |ms| @intCast(ms) else -1;
        var ev = sdl.waitEvent(timeout);
        _ = ui.tick(sdl.ticks());
        while (ev) |e| : (ev = sdl.pollEvent()) {
            switch (e.data) {
                .quit, .close_requested => running = false,
                .resized => force = true,
                .expose => if (sdl.ticks() -% last_frame_ms > 100) {
                    force = true;
                },
                .mouse_move => |m| ui.pointerMove(m.x, m.y),
                .mouse_button => |m| switch (m.button) {
                    // The side buttons: Back and Forward through the places jumped from.
                    .x1, .x2 => if (m.down) app.navigate(m.button == .x2),
                    else => ui.pointerButtonEx(m.x, m.y, @backingInt(m.button), m.down, m.clicks),
                },
                .mouse_wheel => |m| ui.wheel(m.px, m.py, m.x, m.y),
                .pointer_left => ui.pointerLeft(),
                .focus_lost => ui.pointerCancel(),
                .text_input => |t| ui.textInput(t.bytes[0..t.len]),
                .text_editing => |t| ui.textEditing(t.bytes[0..t.len], t.cursor),
                .key => |k| {
                    const used = ui.keyHandled(k.key, k.mods, k.down, k.repeat);
                    if (k.down and k.key == .escape and !used) {
                        if (ui.focused() != null) ui.setFocus(null) else running = false;
                    }
                },
            }
        }
    }
}
