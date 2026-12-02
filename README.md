# zigui

A lightweight, retained-mode, cross-platform UI toolkit for Zig 0.17, built for
IDEs, editors, and paint programs. Design doc: `Zig UI Toolkit Design Document.md`.

The API is plain, idiomatic Zig. C interop will be a separate facade over it,
built after the core is done (see "Zig first" below). Notes for contributors are
in `NOTES/`: `CLAUDE.md` (rules), `zig-first-refactor.md` (the plan this tree just
went through), and `spec-drift-notes.md` (where the code differs from the design
doc, and what to do next).


![IDE Screenshot](IDEScreenshot.png)

## Status

Working and tested: node tree, flex layout, events and focus, text (shaping,
atlas, fields), commands and scoped shortcuts, a piece-table editor core with
undo/redo and multi-cursor, a code editor widget with incremental syntax
highlighting, a software renderer, an SDL3 platform shim, a runtime widget
schema and registry, generated forms and wizards, ZON UI documents, and a visual
builder. About 505 tests.

Not built yet (largest first): a renderer backend interface and GPU path, canvas
and frame scheduling, damage tracking, list/tree widgets and a model interface,
docking and multi-window, accessibility. See "Next steps".

## Documentation

Guides, a tutorial, and a page per widget are in `docs/` (open `docs/index.html`).
They are a living document: a feature or widget is not finished until its docs
are updated (`docs/maintaining.html` has the checklist).

## Commands

```
zig build test                 # all tests (the core needs no SDL; the backend tests do)
zig build check-boundary       # also part of `test`: no C-convention code in the core
zig build demo                 # IDE-style demo window (needs SDL3; see "Platforms")
zig build dedit                # a minimal demo editor window
zig build paint                # paint program on a canvas with an offscreen surface
zig build shaders              # recompile GLSL to SPIR-V (needs glslc; the .spv files are committed)
zig build builder              # the UI builder, editing ./ui.zon (or zig-out/bin/builder FILE)
zig build ide                  # the IDE on the current folder (or zig-out/bin/ide DIR)
```

`zig build test` prints `ui_check` warnings and a "failed command" line from the
shadow-checker tests on purpose, while exiting 0.

Headless demo runs (no window needed):

```
SDL_VIDEODRIVER=dummy ZIGUI_SCREENSHOT=out.png ./zig-out/bin/demo
SDL_VIDEODRIVER=dummy ZIGUI_SCRIPT="click 700 22;type lay;key enter" ZIGUI_SCREENSHOT=out.png ./zig-out/bin/demo
# script verbs: move X Y | click X Y | press X Y | type TEXT | key [ctrl+][shift+]NAME | wait MS
```

### Platforms

Linux and Windows build from the same sources. Linux and macOS use the system's
SDL3 (`pkg-config sdl3`); Windows targets download the official SDL3 development
zip as a lazy dependency and install `SDL3.dll` beside the programs.
`-Dsdl_include` / `-Dsdl_lib` override either. Details:
`docs/getting-started.html`.

Fonts come from system paths; override with `ZIGUI_FONT=/path/ui.ttf` and
`ZIGUI_MONO_FONT=/path/mono.ttf`. The demo never writes files.

## Using it

```zig
var ui = try Ui.init(gpa);          // DO NOT MOVE the Ui after adding widgets
defer ui.deinit();
_ = try ui.addFont(font_backend);

const save = try ui.add(Button, ui.tree.root, .{
    .style = .{ .width = .px(120), .padding = Edges.xy(14, 0) },
    .text = "Save",
    .on_click = .bind(&app, App.save),      // fn (*App, *Event) void
});
try ui.registerCommand("file.save", .{ .title = "Save", .run = .bind(&app, App.save) });
try ui.bindShortcut("mod+s", "file.save", .app, null);

// Each frame: feed input, then
ui.update();
if (ui.isDirty()) {
    try ui.layoutAndPaint(size, &draw_list);
    software.render(&framebuffer, &draw_list, .{ .glyphs = ui.glyphProvider() });
}
ui.endFrame();
```

`examples/demo.zig` is a complete application built this way.

## Layout

```
build.zig              test, check-boundary, demo, dedit; options -Dui_checks, -Dui_strict
tools/check_boundary.zig   build-time scan for C-convention code in the core
src/root.zig           public exports; pulls in every module's tests
src/core/
  handle.zig           generational Handle (extern value type)
  pool.zig             chunked pool: stable addresses, free list, generations
  geometry.zig         Vec2, Size, Rect, Color (extern value types)
  length.zig           Length tagged union; resolve then clamp (min wins)
  flex.zig             flex main-axis solver (grow/shrink, freeze-and-redistribute)
  dirty.zig            DirtyFlags category bitset (one byte)
  shadow.zig           comptime shadow-copy checker (void when checks are off)
  tree.zig             node tree on the pool: hierarchy, dirty propagation, layout seeding
  style.zig            Style: size, flex, padding, margin, align; Visual (stopgap look)
  layout.zig           flex layout pass: measure (bottom-up) then place (top-down)
  draw_list.zig        fixed-capacity draw commands (tagged union), no allocation
  paint_ctx.zig        PaintCtx: what a painter draws into (list, rect, text-color overrides)
  paint.zig            paint pass: Visual, then painter, then text, then children
  keys.zig             Key, Mods, Chord; parse/format ("ctrl+shift+p")
  event.zig            Event, Callback, Listener: capture/target/bubble
  dispatch.zig         immediate dispatch; destroys deferred until it finishes
  input.zig            pointer state machine; keyboard focus, key/text routing
  commands.zig         command registry: named actions
  shortcuts.zig        scoped bindings, multi-key chords, keymap text loader
  clipboard.zig        Clipboard interface supplied by the platform
  ui.zig               Ui: owns tree, layout, input, theme, widgets; frame protocol
src/widgets/
  widget.zig           the comptime widget interface check
  button.zig label.zig text_field.zig code_editor.zig   the widgets
  common.zig           shared widget types (Text)
  theme.zig            Theme: colors, metrics, swappable button painter
src/editor/
  piece_table.zig      treap with cached byte/newline counts (line index)
  document.zig         Document: one edit path (Op/Command), change records, lines, columns
  selection.zig        sorted, merged (anchor, head) ranges; one cursor = list of one
  editor.zig           Editor: motion, edits, transactions, undo/redo, multi-cursor
  syntax.zig           line lexer + languages as data (Zig, C/C++, JSON, Markdown, plain)
  highlighter.zig      incremental per-line lexer state, driven by Document.changes
src/text/
  font.zig             font backend interface + synthetic TestFont
  gap_buffer.zig line_editor.zig   single-line field storage and editing model
  atlas.zig            glyph atlas: shelf-packed 1024px pages, LRU page eviction
  system.zig           TextSystem: font registry, shaping, caret stops, monospace fast path
  block.zig            TextBlock: a shaped line owned by a node
  stb.zig              stb_truetype backend (own module `zigui_stb`, needs C)
src/render/
  software.zig         software rasterizer: DrawList to RGBA8 (SDF-based AA)
  png.zig              tiny PNG encoder for screenshots
src/platform/sdl.zig   SDL3 shim: windows, events, text input, clipboard, cursors
third_party/stb/       stb_truetype.h v1.26 (public domain), vendored unmodified
examples/              demo.zig (IDE-style demo), dedit.zig (minimal editor)
```

## Zig first, C as a facade

- The core API is slices, optionals, tagged unions, error unions,
  `std.mem.Allocator`, and methods. Callbacks are `event.Callback` (a function and
  a typed context: `.bind(&app, App.onClick)`). No `callconv(.c)`, `export`, or
  `?*anyopaque` user-data pairs.
- Only `Handle`, `Rect`, `Vec2`, `Size`, `Color` are `extern`, so a facade can pass
  them by value. `zig build check-boundary` fails the build if C-convention code
  appears in the core (exempt: `src/platform/`, `src/text/stb*`, a future
  `src/capi/`).
- The C facade (opaque handles, setters/getters, status codes, `(ptr, len)`
  strings) comes after the core Zig library is done. Raw `props`/`out` access is a
  Zig-only feature.
- **Do not move a `Ui` after adding widgets.** Widgets keep a pointer back to it.
  Put it on the stack or the heap, never return it, copy it, or store it in a
  growing container. Debug builds panic if it moves (`Ui.isPinned`).

## Decisions encoded so far

- Runtime schema (`core/schema.zig`): `typeOf(T)` reflects a struct at compile
  time into a constant `Type` tree (kinds, nested fields, enum names, dirty
  category from `dirty_map`, optional `pub const ui` metadata) with compiler
  generated typed get/set functions, so reads and writes through the schema are
  type-checked, not raw memory. Paths like `colors.normal` or `syntax[3]` reach
  nested values. Callbacks, painters, and slice strings are listed but not
  editable. Text writes go through the owner's `replace_text` hook so the toolkit
  keeps ownership.
- Forms (`forms/form.zig`): `Form(T)` generates a non-blocking dialog body from
  `T`'s schema (toggle, enum cycle button, text fields with parsing for numbers,
  colors, lengths; optionals get a Set toggle and rebuild; structs and arrays
  nest). `pub fn validate(*const T, *Report)` adds cross-field errors; parse and
  validation errors show under the field and disable Submit. Typed strings are
  form-owned; `take(allocator)` returns a deep copy (`freeOwned` frees it). The
  blocking `prompt` belongs to the platform loop and is not built yet.
- Wizards (`forms/wizard.zig`): `Wizard(T)` is a page list over one result
  struct with Back/Next/Finish/Cancel chrome and a step indicator. Pages are
  generated (named fields, or a `ui` `.group`; `generatedPages(T)` makes one per
  group) or custom (a build callback). `can_next` conditions and page-scoped
  validation gate Next; edits persist across pages.
- UI documents (`uidoc/`): `zon.zig` reads and writes a dynamic ZON `Value` tree
  (line/column errors); `doc.zig` is the document model (nodes with type, id,
  sparse `style` and `props` records, `on` event-to-action bindings, children),
  the same model the builder edits; `load.zig` instantiates it, applying style
  and props through the runtime schema and binding events to an app-supplied
  `Actions` table. Anything the document gets wrong is a `Problem` with a path
  (`props.variant: unknown value 'huge' ...`), and the rest still builds.
  Widgets whose text is content (text fields, code editors) take `.text` in
  `.props` through the registry's `set_text`. `@embedFile` text loads the same way
  at startup; comptime validation and declarative wizards are not built.
- Builder (`builder/builder.zig`, run with `zig build builder`): palette, outline,
  live preview, and a generated inspector, all in the toolkit, over the undoable
  document editor in `uidoc/edit.zig` (edits made in one gesture, like a resize
  drag, merge into one step; batches group multi-part edits such as wrap).
  - *Design surface:* the preview is not running; clicks select the node under the
    pointer (empty frame space selects the root), hover and selection are drawn
    as overlays with resize handles, and the frame can be set to a device size.
  - *Moving things:* drag in the preview or the outline to reorder and reparent
    (over a box's middle: inside; over a widget or a box's edge: beside, with an
    insertion marker; never into the node's own subtree); drag a palette entry
    to create it where you drop it. The geometry lives in `builder/interact.zig`
    and is unit tested.
  - *Resizing:* right, bottom, and corner handles set pixel width and height.
  - *Inspector* (scrolls): Props and Style are generated from the schema; Layout
    is a hand-made panel (direction, gap, padding, align, justify, width and
    height modes, grow, shrink, margin, align self); Events binds actions.
  - *Structure:* duplicate, wrap in a box, unwrap, indent, outdent, move up/down,
    delete, copy, cut, paste (ZON text through the system clipboard), each with a
    toolbar button and a shortcut scoped to the builder's panel.
  - *Hosting:* `command_prefix` lets several builders coexist, `modified()` /
    `markSaved()` / `on_change` track the document, and `loadDocument` swaps it,
    which is what an IDE embedding it needs.
  Inspector edits write to the live widget and are diffed back into the document,
  so typing focus survives; structural changes, undo, and redo rebuild the views.
  Limits: no multi-selection, no zoom, no drag from the preview onto the
  inspector, no live text editing on the canvas; enums are cycle buttons.
- Scroll containers (`widgets/scroll_view.zig`): `Node.scroll_x/y` offsets what
  its children draw, hit, and report (`absoluteRect`, hit testing, paint, and
  damage all follow it); `ScrollView` is a clipped viewport onto a content node
  with wheel scrolling, shift-wheel for horizontal, a draggable thumb,
  `scrollTo`/`scrollIntoView`, and an `overlay` slot; `Node.overlay_hook` paints
  after children. `Tree.nodeAt` picks the deepest node at a point, interactive or
  not.
- Event system audit (this is what an audit of the input path found and fixed):
  the SDL loops delivered wheel events at (0, 0) instead of at the pointer, so
  wheel scrolling went to whatever was in the window's top-left corner (the shim
  now reports the pointer position with the wheel); a button release that
  happened outside the window was lost, leaving the old press "held" so the next
  click was misrouted (a press while the same button is still held now ends the
  old press, SDL captures the mouse while a button is down, and
  `Ui.pointerCancel` handles a lost focus); hover stayed lit after the pointer
  left the window (`Ui.pointerLeft`); and runs of mouse motion were each
  hit-tested and dispatched (the shim merges them). A randomized stress test
  (`core/input_fuzz.zig`: pointer, keys, focus scopes, and listeners that stop
  propagation, destroy, reparent, hide, and change focusability mid-dispatch)
  checks tree consistency, closed dispatches, and live-only input state after
  every step.
- Rendering cost: the software rasterizer fills the interior of rectangles and
  rounded boxes and skips the empty middle of borders instead of evaluating
  every pixel (about 5x faster on large panels), the builder repaints only the
  edges and handles of its overlays, and the example programs build as
  ReleaseSafe by default (`-Dexample_optimize=debug` for Debug); a Debug build
  of software rendering is an order of magnitude slower and not a fair
  judge of responsiveness.
- Widget registry (`widgets/registry.zig`): one list of widget types gives each a
  name, `Props`/`Out` schemas, and create-by-name. `Ui.add` tags the node
  (`Node.widget`, `Node.widget_type`) so a node maps back to its descriptor.
  `setProp`/`setStyle` write by path and mark the node with the prop's declared
  dirty categories. `Text` declares `is_text` to be recognized.
- Handles are index + generation; generation 0 is never issued. Anything that can
  be destroyed is referenced by a handle. Pool chunks never move, so a `*T` stays
  valid until that object is destroyed.
- Single-threaded UI core. No allocation on the frame path: `DrawList` storage is
  allocated once and has fixed capacity (it keeps slots free so a full frame can
  still close its clips).
- `ui_checks` defaults on for Debug and ReleaseSafe, off otherwise. With it off
  the shadow type is `void` and `verify` compiles to nothing. `-Dui_strict=true`
  makes the checker panic instead of warning. `Callback` fields are skipped by it.
- Layout dirtiness stops at `relayout_boundary` nodes (which must have a
  content-independent size); paint markers stop at the first ancestor already
  marked. Boundaries needing layout go on an intrusive stack (links in `Node`, so
  no allocation) that a layout pass drains with `Tree.popLayoutRoot()`.
- Layout (`layout.zig`): border-box sizing; margins join the main-axis solve;
  percent is of the parent content box and falls back to auto (counted in
  `Layout.circular_percent`) under a `fit` parent; children are descended into
  only if their size changed or they are dirty. Two phases (measure, place); text
  size comes from `Node.intrinsic` (single line, no width-constrained measure yet).
- `Length` is `.px(10)`, `.pct(20)`, `.auto`, `.fill`, `.fit`; the union tags are
  `.pixels`/`.percent`. Draw commands and paints are tagged unions with one named
  payload per kind.
- Events: DOM-style capture, target, bubble. Listeners live on the node in a lazily
  allocated table; a pointer listener sets `interactive` (hit-testable). Dispatch is
  immediate; `Tree.destroySubtree` during dispatch is deferred to the end of the
  outermost dispatch, other structural changes apply immediately and dispatch
  re-validates handles each step.
- Pointer input: a press captures the pointer; `click` fires if the release is
  still inside the pressed node's subtree. Enter/leave do not bubble.
- Widgets: one struct per widget (props, out, node, a `ui` back-pointer, internal
  state) in a pool, created with `ui.add(Widget, parent, .{ options })` and checked
  against the comptime widget interface. Setters are methods that mark dirty; raw
  `props` writes are caught by the shadow checker in `Ui.update`. A widget's state
  is reclaimed in `update` once its node is destroyed. Polling flags are
  frame-scoped (`out.clicked`) with a monotonic counter (`out.click_count`), and
  callbacks and flags come from the same event path.
- Painters and themes: a painter is `fn (*PaintCtx, *const Widget) Error!void` that
  emits the widget's draw commands from its state (and may set the text color,
  selection color, and caret color on the context). `Theme` holds one painter per
  widget type (`button_painter`, `label_painter`, `field_painter`, `editor_painter`)
  plus the color tables; a widget can override its colors (`props.colors`) or its
  painter (`setPainter`). State changes that painters read (hover, press, focus)
  mark the node paint-dirty where they happen. `Ui.setTheme` swaps the whole theme
  and repaints everything; fonts and sizes that changed reshape on the next `update`.
  The paint pass runs, per node: `Visual` (plain containers), painter, text, children.
- Frame protocol (see `ui.zig`): input, app logic, `Ui.update` (settle focus, verify
  props, resolve looks), layout and paint if `isDirty`, then `endFrame`.
- Text: `font.Backend` is the swappable layer (stb_truetype today). The text system
  shapes UTF-8 lines (cmap, advances, pair kerning; no ligatures, bidi, or complex
  scripts yet) into glyph ids plus positions, and the draw list carries those, not
  strings. Monospace fonts get an ASCII fast path. Glyphs rasterize on demand into
  the atlas at the exact device size with 4 subpixel buckets (proportional text) or
  whole pixels (monospace); atlas pages are only evicted when not used this frame.
- Text ownership: widget text is copied by the setters into toolkit-owned storage
  (the `Text` wrapper keeps a literal from being mistaken for owned memory); a
  node's shaped `TextBlock` is owned by the node. `Ui.update` reshapes when text,
  font, or size changed, including raw prop writes.
- Focus: one focused node per tree. A press that nothing handles focuses the
  nearest focusable ancestor-or-self (or clears focus); Tab/Shift+Tab walk focusable
  nodes in tree order, wrapping, skipping hidden or disabled ones. Destroying or
  hiding the focused node moves focus to the nearest focusable ancestor.
  `Input.keyboard` records the last modality so focus rings show after keyboard use.
- Keys vs text: key events carry a `Key` plus `Mods`; committed text arrives
  separately as `text_input` and goes only to the focused node. Key order: focused
  node (capture, target, bubble), then shortcuts, then Tab focus movement.
- Text fields: gap buffer + `LineEditor` (UTF-8 safe, word movement, selection).
  Caret stops come from the same shaping loop as the glyphs, so caret, selection,
  and click hit-testing always match what is drawn. Edits fire `on_change`;
  `setText` does not. Caret blink runs from `Ui.tick(now_ms)` and `Ui.nextWakeMs()`
  is the event-wait timeout; `Ui.textInputRect()` is where the IME popup goes;
  `Ui.cursor()` picks the I-beam; clipboard access comes from the platform.
- Commands and shortcuts: a command is a named action with a title, enabled flag,
  repeat flag, and an optional `Callback` that receives a `command` event whose
  text is the name. Shortcuts bind chord sequences in four scopes (app, window,
  panel = focus inside a subtree, widget = that node has focus); the most specific
  scope wins, the deeper panel beats the shallower, ties go to the latest binding,
  and a disabled command is skipped. Plain typing never reaches shortcuts while a
  text widget is focused. Chords wait 1.5 s (time comes from `Ui.tick`, so tick with
  the current time before delivering input); a focus change or click cancels them;
  a dead chord swallows its last key; within a scope a sequence may not be a prefix
  of another. Keymaps are text (`ctrl+k ctrl+c = edit.comment`, `= none` to unbind)
  and later lines override. `Button.setCommand` links a button to a command.
- Editor core: a piece table (original file borrowed and never modified, plus an
  append-only add buffer) in a treap that caches subtree byte and newline counts, so
  line lookups never scan text. Every change goes through `Document.apply` as an
  `Op`, reversible by construction; history stores `Command`s that own their text.
  Selections are a sorted, merged list (a cursor is a list of one); edits are
  replace-ranges applied back to front inside one undo step. Steps group typing /
  backspace / delete-forward until a pause, a cursor move, a change of kind, or a
  save, and record selections before and after. Cursor movement is not undoable.
  Columns count code points; "\r\n" is one character.
- Syntax highlighting: a `Language` is data; `lexLine` colors one line and returns
  the state the next line starts in (only block-comment depth and Markdown fences
  cross lines). The `Highlighter` keeps per-line end states, splices them from
  `Document.changes`, and relexes dirty lines until a line ends in the state it had
  before (editing one line of 2000 relexes one line). Spans are computed on demand
  for visible lines. The lexer is approximate, like a TextMate grammar.
- Code editor widget: only visible lines are built and drawn (tabs expanded, shaped
  through the text system), so cost does not grow with document size. It paints
  through `Node.paint_hook`. Scroll follows the primary caret; the wheel scrolls
  independently.
- Layout modes: `Style.position = .absolute` with `inset` places a child
  relative to its parent outside the flex flow; `Style.wrap` wraps flex rows.
  Wrap does not yet grow a fit-sized container. `SplitView` is a two-pane
  container with a draggable divider and resize cursors; child hosts are
  addressed through `content_at` in the registry. The builder edits all of this
  (Layout tab, drag to move absolute children).
- Grid layout: `Style.grid_columns > 0` makes a container a grid of equal-width
  columns (rows as tall as their tallest cell, `gap` both ways, `grid_span` for
  children, `align_items`/`align_self` inside a cell); the builder's palette is
  one and its Layout tab edits both fields.
- TreeView (`widgets/tree_view.zig`): items added from code with stable ids,
  one row node per visible item in an inner `ScrollView`, rebuilt by
  `Ui.update` before widget sweeps (the rows create and destroy Labels);
  keyboard and mouse navigation; `rowRect`/`itemAt` for drag and drop. The
  builder's outline is a TreeView and keeps expansion across rebuilds. Not in
  the registry (items are data, not props), not virtualized.
- Popups (`widgets/menu.zig`, `select.zig`, `menu_bar.zig`): `Ui.openMenu` puts
  an absolute panel as the last child of the root (so it draws above
  everything), pushes a non-modal focus scope, and closes on pick, Escape, or a
  press outside (`Ui.pointerButtonEx` checks before dispatch; a press on the
  opener sets `menu_suppress` so its click toggles instead of reopening).
  Closed menus are freed at the next `Ui.update`, so a pick callback can still
  read them. Items with a `command` follow the command's enabled state and show
  its shortcut. `Select` is a widget over it (options kept as one
  newline-separated `Text` so the registry and documents can edit them);
  forms use it for enums. Right-click menus are just a `pointer_down` listener
  on button 3. Submenus nest (a child `Menu` with its own focus scope; Right,
  Left, Escape, hover), and long menus scroll in an inner `ScrollView`. Widgets
  can declare `pub const actions` (bool-prop toggles) which the builder shows
  in a per-widget submenu of its right-click menu. `MenuBar` titles are
  painted as plain text on a strip, not as buttons.
- Keyboard focus by Tab selects a text field's whole text (`input.keyboard`
  tells the field how focus arrived). `SplitView.anchor_second` anchors the
  second pane's size; `TreeView.activate_toggles` lets hosts use double-click
  for something else (the builder renames).
- Builder: its regions are nested `SplitView`s, new area widgets start
  `fill`/`fill`, the Layout tab uses `Select`s, a menu bar and context menus run
  its commands (whose enabled state tracks the selection), double-click or F2
  renames an id in place, and dragging a split view's divider in the preview
  records `first_size`.
- Multi-select: `TreeView.multi_select` (Ctrl toggles, Shift ranges, a primary
  item plus a `picked` flag per item). The builder keeps `selected` (primary)
  plus `extra`; Layout-tab edits loop over the selection, delete and duplicate
  are batches over its top-most nodes, and single-node commands are disabled
  while several nodes are selected.
- TabPanel and Dock (`widgets/tab_panel.zig`, `dock.zig`): titles are one
  newline-separated `Text` (documents and the builder edit them), pages are
  nodes created on demand, tabs are rebuilt by `Ui.update` before widget
  sweeps like `TreeView` rows, and a `DragHook` reports tab drags. The dock
  keeps a model of groups, splits and floats and regenerates `TabPanel` /
  `SplitView` widgets from it, detaching and re-adopting each panel's content
  so state survives. Floats are in-window for now (an OS window per float needs
  multi-root rendering and per-window input in the platform layer).
  Destruction is deferred during dispatch, so code that tears nodes down from
  an event handler must walk children once instead of waiting for them to go.
- Registry widgets that wrap code-only things: `TreeView.items` (indented
  text), `MenuBar.menus` (indented text, `= command`, `-`), `Dock.titles` with
  children as panels. Each does its widget creation/destruction in
  `rebuildIfDirty`, called from `Ui.update` before the sweeps (docks first, so
  the tab panels they build are themselves rebuilt that frame).
- The builder's regions are dock panels (its own dock, or one passed in with
  `Options.dock`); the workbench adds the document text as a fifth panel, so
  every region can be tabbed, split, floated and closed (View menu).
- Grid children can span rows as well as columns (`grid_row_span`): placement
  is row-major over an occupancy counter per column, row heights come from
  single-row cells and a taller child only grows the last row it covers. `Spacer`
  is a widget so documents and the builder can place flexible or fixed space.
- Editor features (plan step 1): Backspace in leading spaces erases to the
  previous tab stop (`Editor.softTabStart`); `editor/search.zig` is a UI-free
  literal matcher; `CodeEditor` decorations (8 owner slots of sorted byte ranges,
  remapped through the document's change records) draw find highlights and
  squiggles; `FindBar` drives them and replace-all is one `replaceRanges` edit;
  indentation folding keeps a sorted list of hidden line ranges and everything
  that assumed one line per row (paint, scroll extent, hit testing, caret
  rect, Up/Down) goes through `rowOfLine`/`lineAtRow`.
- Background work (plan step 2): `core/worker.zig` is a spin-locked queue with a
  wake callback; `platform/process.zig` runs a child with reader threads per
  stream and a reaper thread, delivering chunk/exit events through the queue;
  `src/ide/` (exported as `zigui.ide`) holds IDE-level code: the Zig diagnostic
  parser and the Output panel (a read-only `CodeEditor` that follows the end,
  line tints as decorations, double-click to open a diagnostic). The workbench
  docks it and binds F5 / Ctrl+Shift+T. The panel echoes the command (`$ zig build run`) first and a result line (`[Finished: ... (exit 0, 1.2 s)]`) last, so a build that succeeds silently still shows something. The IDE app's F5 is `zig build run`, Ctrl+B is `zig build`.
- Projects (plan step 3): `ide.Project` (root directory, excluded folders,
  sorted listings, file IO), `ide.search_project.Searcher` (worker-thread walk,
  skips binaries and files over 4 MiB, 5000-hit cap, cancelable), `FilesPanel`
  (lazy `TreeView`), `SearchPanel` (results grouped by file), and `Documents`
  (one `CodeEditor` + `FindBar` dock panel per file; files up to 16 MiB are read
  into memory and editable, bigger ones are mapped read-only because writing a
  mapped file back would fault). The dock gained `close_hook`/`requestClose`
  (the host may refuse or defer a close), `setTitle`, and `dockTab` falls back to
  a hidden panel's last group. `CodeEditor.goTo(line, col)` centers off-screen
  carets and waits for the first layout. `examples/ide.zig` ties it together.
- Search beyond the project: `Searcher.startIn` and the Search panel's `Std`
  toggle also walk the Zig standard library (absolute paths; `Documents` opens
  absolute paths read-only). `widgets/quick_pick.zig` is a generic ranked
  "go to anything" box; `ide.SymbolIndex` (worker thread, `std.zig.Ast`) lists
  files and declarations of the project and the library, and `ide.QuickOpen`
  joins them behind Ctrl+, (`project.quick_open`). The library is indexed once
  at startup, the project each time the box opens.
- Module explorer (`ide/modules_panel.zig`): a lazy tree of the standard library,
  dependencies, outside modules and translated headers (the roots the module
  scan found, kept by `SymbolIndex.roots()`).
- Ctrl+, prefixes and dependencies (`ide/quick_open.zig`, `ide/build_modules.zig`,
  `ide/translate_cache.zig`): `m: t: f: c: v:` choose kinds, `p: s: x:` places,
  `d:` hands over to the documentation search. `build.zig.zon` packages (path or
  fetched, found in the global cache), modules from outside the project and
  `addTranslateC` headers (translated with `zig translate-c`, cached by the IDE
  on its own) join the index as `dep/`, `module/`, `c/`. Read as text, not by
  running the build.
- Documentation search (`ide/doc_search.zig`): word-based ranking over names,
  `///` comments and file paths of the Ctrl+, index (which now keeps doc, signature
  and a lowercase haystack per declaration), shown in a `QuickPick` in its new
  external-ranking mode; the last row opens a Google search in the browser
  (`sdl.openUrl`). Lexical only: no synonyms.
- Tests panel (`ide/test_scan.zig`, `ide/test_panel.zig`): tests are found by
  parsing the files (`test_decl` nodes); runs are `zig build test`, or with a
  `-Dtest-filter` build option / `zig test FILE` for one file or test. A
  `Parser` reads both report styles (live per-test lines from `zig test`; failure
  blocks and a summary from `zig build test`) and tests are matched by name
  (`FILE.test.NAME`).
- Git panel (`ide/git.zig`, `ide/git_panel.zig`): runs `git` on a worker thread
  (one job at a time, prompts off); `parseStatus` reads `status --porcelain=v1 -z
  --branch`; the panel lists staged/changes/untracked, shows the diff with
  `added_line` tints, and stages, unstages, discards (confirmed), commits,
  stashes and pushes. Refreshes after actions, saves and every 5 s.
- Debugger (`ide/dap/{client,session,adapters}.zig`, `ide/debugger.zig`,
  `ide/debug_marks.zig`, `ide/debug_panel.zig`): a DAP client over the LSP
  framing (`Content-Length`), a `Session` state machine (frames, lazy variables,
  breakpoints, stop events; tested against a fake adapter), `lldb-dap` first and
  `gdb --interpreter=dap` as fallback, breakpoints in `.zigide/debug.zon`.
  Editor gutter marks plus an `exec_line` decoration; invisible `tracker`
  decorations keep breakpoints on their code lines. F5 debugs, Ctrl+F5 runs.
  Zig's self-hosted backend has no locals under lldb: build with `use_llvm`.
- Leak hunting: `ZIGUI_LEAK_TRACE=1` swaps in a `SafeAllocator` with 24 recorded frames per allocation
  (the default report has none in most builds); `ZIGUI_STATS_LOG=MS` logs heap/resident memory from the
  real loop; scripts have `stats LABEL`. `SymbolIndex.run` freed everything but the planner's roots list
  (168 bytes per index run); a planner test with the leak-checking allocator now guards it.
- Comptime analysis (in progress; `NOTES/comptime-analysis-spike.md`): zigct's query mode answers
  declarations with facts (layout, fields with offsets, public declarations, values, errors) and the
  dependencies each answer read; `ide/comptime_facts.zig` caches them (fresh while the files the
  answer came from keep their content hash, stale entries still returned, LRU byte cap) and
  `ide/comptime_trust.zig` remembers per project, in the user's config dir (never in the project),
  that its `build.zig` may be run. `comptime_analysis` defaults to `on_demand`; `live` waits for
  measurements. `ide/comptime_query.zig` runs one zigct process per batch of probes (blocking, for a
  worker thread; timeout and cancel; per-probe answers), `ide/comptime_probes.zig` finds the
  file-level constants worth asking about, and `ide/comptime_service.zig` ties them together behind
  the mode and trust gate (one background job, latest request wins). Zig > Comptime: Analyze File
  asks (trust prompt once per project) and hover then shows layout, fields and values of the file's
  constants. After `value.` where the offline index cannot follow the type, `ide/comptime_complete.zig`
  asks zigct (Ctrl+Space in on_demand mode) and lists the type's fields and public declarations.
- Performance panel (`ide/stats.zig`, `ide/stats_panel.zig`): the IDE's `main` allocates through a
  `CountingAllocator` (live/peak/allocations, atomic, all threads), draws record their cost in
  `FrameStats` (last 120 frames: average, p95, max), and per-buffer heap is an estimate from
  capacities (`Editor.heapBytes`: text, indexes, change log, undo history); resident memory is
  `/proc/self/statm` (Linux; procfs needs a positional read, whole-file reads see size 0). The
  panel refreshes on a timer only while its tab is showing (`Dock.isShowing`).
- Comptime debugger (`tools/zigct`, `ide/dap/zigct.zig`): `zigct` is the Zig 0.17.0
  compiler built from the official tarball plus a patch (`build.sh` downloads, verifies
  the sha256, patches, builds; nothing is vendored). The compiler thread serves DAP
  itself while it is paused inside Sema (no threads), with hooks at statement
  boundaries, local declarations, body entry/exit (frames) and errors; AstGen is
  patched to emit `dbg_stmt`/`dbg_var` in comptime scopes, so zigct always uses its
  own cache. Golden transcripts in `test/ct/` (skipped when zigct is not built).
  IDE side (CT-2): `comptime_scan.zig` finds the `comptime` block under the caret with
  `std.zig.Ast` and writes a two-line synthetic root (`.zigct-root.zig` in the project
  folder, so the project is one module; removed at the end); `Debugger.startComptime`
  spawns zigct and starts a `Session` with raw launch arguments; the panels are shared.
  The build script and patch are embedded in the IDE (anonymous imports) and written out
  by Zig > Build Comptime Debugger. Ctrl+F7.
  Module graph: `ZCT_DRYRUN=1 zigct build --verbose` (compile steps wait for their stdin to close,
  so every artifact prints its command) is parsed by `comptime_graph.zig`; the artifact's root
  module gets a wrapper root and a new `zct_target` module copies the settings/imports of the
  module holding the block (wrappers are written in module folders and removed afterwards).
  Blocks inside `test` declarations: launch `testMode` makes zigct run `zig test --test-no-exec`
  (the root wrapper imports the file so its tests are analyzed; only for the artifact's own module).
  Gutter run arrows (`MarkKind.run`, run column + `on_run`, targets from `comptime_scan.runTargets`) and
  conditional breakpoints (Shift+F9 prompt; zigct evaluates `x == 3 and p.y > 1` over the frame's locals itself).
  Run a function with chosen arguments: the call is appended to the file's text as the compiler
  reads it (`PerThread.updateFile` hook, own ZIR cache per call); `Debug Comptime Evaluation of the
  Build` runs the artifact's real args (no wrapper, no target). Memoization is switched off while
  debugging; reified types report like declared ones; `zigct_optimize` picks the build mode.
  Std stepping: launch `includeStd`/`stdRoot` widen the in-scope path test (`pathInScope`); the
  `zigct/setScope` request flips it live and re-evaluates the frames on the stack.
  CT-3: the hook keeps a handle table per stop so `variables` expands struct, array, slice,
  optional, union, pointer and `type` values lazily (readers only touch keys they have
  checked: Value accessors assert); `@compileLog` and errors become output events and
  optional stops; type creation/layout/defaults hooks emit `zigct/typeEvent` and answer
  `zigct/typeInfo` (only for ids already reported); `Session.on_custom` carries them to
  `ide/types_panel.zig`.
- Move lines: `Editor.moveLines(delta, now)` swaps the lines of a single selection with
  its neighbour (Alt+Up/Down, also Ctrl+Alt); adding a cursor moved to
  Ctrl+Alt+Shift+Up/Down. Handles a last line without a terminator and CRLF.
- Back/Forward (`ide/nav_history.zig`): every `openAt` jump records the place left;
  the mouse side buttons (SDL buttons 4/5) and Alt+Left/Right walk the list.
- Continuous error checking (`ide/build_watch.zig`, `ide/watch_panel.zig`): the
  optional `zig build --watch -fincremental` runs in the background; a
  `Collector` splits its output at each `Build Summary:` line into located
  diagnostics (underline length from the `^~~~` line); the Problems panel lists
  them, editors show squiggles (decoration owner 2) and hover text. Settings
  `build_watch`, `build_watch_step`, `build_watch_incremental`. Ctrl+click
  (Cmd+click) goes to definition through the language server.
- ZVM integration (`ide/zvm.zig`, `ide/zig_versions.zig`): detects ZVM at startup
  and offers to install it (official script, run in the Output panel, with a
  "don't ask again" marker); a status-bar version button and pickers
  (`widgets/quick_pick.zig`, `widgets/message_box.zig`) switch (`zvm use`) and
  install (`zvm install [--zls]`) versions and restart the IDE; a project's
  `.zigversion` or `minimum_zig_version` is applied at open (`autoSwitch`, no
  process unless a change is needed) and New Project records the chosen
  version. Installed/current are read from `~/.zvm` without running ZVM.
- ZLS discovery (`ide/zls_locate.zig`): the zls matching `zig env`'s version is
  chosen (PATH, XDG/zvm/local dirs); an older one is used with a visible note,
  and a missing one produces a message listing where it looked.
- Popup and completion (plan step 4): `widgets/popup.zig` is a focus-less overlay
  (`Ui.showPopup/showTip/popupMove/popupPick/hidePopup`, one at a time; lists
  close on an outside press, tooltips ignore the pointer). `widgets/completion.zig`
  watches attached `CodeEditor`s through the new `on_key`/`on_edit` hooks, asks
  `Provider`s for candidates (a built-in buffer-words source works for every
  language), ranks them (prefix, case-insensitive prefix, subsequence) and inserts
  with `CodeEditor.replaceRange`. `ide/zig_index.zig` + `ide/zig_complete.zig`
  answer for Zig from `std.zig.Ast` alone (std found via `zig env`), no language
  server; types of values are not inferred, which is where an LSP will add to it. With nothing
  typed after a `.` the list shows fields, then functions, then the rest, alphabetically (keywords
  dropped after a dot); typing a letter switches to match ranking.
  The test rig moved to `core/test_rig.zig` so framework tests can share it.
- File tree editing: right-click New File/New Folder/Rename/Delete/Copy Path and
  drag-to-move in `FilesPanel` (names asked through `Prompt`, folder under the
  pointer outlined via the scroll view's overlay hook, `refresh` keeps open
  folders open), `Project` entry operations, and `ChangeHook` so
  `Documents.pathChanged/closeUnder` and `Handlers.pathChanged` keep editors,
  tab titles, the language server, the manifest and `ui_actions.zig` in step.
  Deletes are permanent (no undo).
- Projects: `widgets/file_dialog.zig` (a toolkit-drawn modal chooser for folders,
  files, save names and new-folder names; tested on temp directories),
  `ide/new_project.zig` (templates: `zig init`'s output, a zigui app with a UI
  document and a registered handler, an empty folder; the zigui app depends on
  the zigui checkout by relative path, found from the IDE's executable or
  `ZIGUI_ROOT`), and File > Open/New Project, which start a new IDE instance on
  the folder (one window, one project). The repo gained a `build.zig.zon` so it
  can be used as a path dependency; a generated app was built and run to check.
- Layout, session, settings, keymaps (plan step 8): `Dock.saveLayout/loadLayout`
  (ZON by panel title; unknown names skipped, new panels stay visible; also fixes
  a leak of float groups at `deinit`), `ide/session.zig` (`.zigide/session.zon`:
  files with carets, active tab, designed document, layout; scripted runs skip it
  unless `ZIGUI_SESSION=1`), `ide/settings.zig` (global then project
  `settings.zon`, tolerant of typos; applied live on save through
  `Documents.on_saved`), keymap files through `Ui.loadKeymap`, and View > Reset
  Panel Layout.
- UI designer in the IDE and event wiring (plan step 7): `Builder` gained
  `Options.embedded` (panels live in the host's dock, toolbar as a "Designer"
  panel, shortcuts bound per panel, `arrangeIn`, `setPanelsVisible`) and
  `Options.handlers` (a `HandlerProvider`: list/choose/create/reveal) which adds
  "..." and "Go" to each Events row. `ide/handlers.zig` (UI-free, tested on temp
  projects) discovers handlers with `std.zig.Ast`, keeps `.zigide/actions.zon`,
  generates `ui_actions.zig` (`Contexts` + `register`), plans creation, `pub`-ing
  and renames as lists of file edits, and applies them through open editor
  buffers when there are any. `ide/designer.zig` syncs a `.ui.zon` text tab and
  the builder both ways; `ide/prompt.zig` is the one-line question bar (two-step
  rename confirmation). Moving a handler (`planMove`/`Handlers.move`, Refactor menu) carries the doc comment, retypes the receiver, makes it `pub`, creates a missing struct/file, updates the manifest and rewrites `Old.fn` where the new struct is in scope; it refuses bodies that use `self`, and reports the uses it cannot fix. The Events menu groups handlers into a submenu per file
  (`HandlerChoice.group`), offers "New handler in <companion>.zig" (`ui/main.ui.zon`
  -> `ui/main.zig` with `Main`, created with the document) and "New handler in..."
  (`HandlerTarget`s); `planCreate` takes an optional `Target` and creates a missing
  file or appends a missing struct. Rename finds references by name (declaration, member
  accesses in its file, `Container.name` elsewhere), not by type; moving a
  handler is not done yet. The IDE app got a full menu bar of commands.
- Restart (`ide/relaunch.zig`; `resolveExe` prefers `zig-out/bin/<name>` over a copy run from `.zig-cache/o/...`, which a rebuild leaves stale, Ctrl+Shift+F6 / Ctrl+Shift+F5 in the IDE app): spawn
  a detached copy of the executable (path with the " (deleted)" marker stripped)
  with the folder and `--open` files, then leave the loop. Scripted runs only log
  the command, since the child would inherit the script and restart forever.
- Painting skips nodes outside the innermost clipping ancestor (never absolute
  ones, and never across a repaint-boundary recording), and `Ui` turns a full
  draw list into a partial frame plus `draw_overflow` and one warning instead of
  an error (a 5000-hit project search crashed the app with `GlyphBufferFull`).
  `Ui.textInputRect` includes a focused `Terminal` (without it SDL never delivered
  typed characters to the terminal).
- Terminal (plan step 6): `terminal/vt.zig` (UI-free emulator: UTF-8 and wide
  characters, CSI/SGR, scroll regions, alternate screen, scrollback ring, queries
  answered), `widgets/terminal.zig` (draws a Screen, encodes keys, selection,
  history, mouse reports; talks to its host only through `on_write`/`on_resize`
  hooks), `platform/pty.zig` (raw-syscall pty: `/dev/ptmx`, own session,
  controlling terminal; stdout and stderr merge as on any terminal; backends: Linux raw syscalls, macOS/BSD libc `pty_posix.zig`, Windows ConPTY `pty_windows.zig` -- the last two cross-compile but are untested on real machines)
  and `ide/terminal_panel.zig` (a shell in the project folder, restart on key).
  Alt+letter sends ESC-prefixed bytes and drops the text event that may follow.
- Language servers (plan step 5): `ide/lsp/jsonrpc.zig` (framing), `lsp/client.zig`
  (transport-agnostic client: handshake, request ids and cancel, server requests,
  full-text sync, UTF-8/UTF-16 positions), `lsp/results.zig` (tolerant readers),
  `ide/lsp_assist.zig` (process + editors: squiggles, late completions via
  `Completion.offer`, `Hover.offer`, `SignatureHelp.offer`, go to definition on
  F12). Offline answers always come first and stay; a missing or crashed server
  only changes the status line. Tested with a scripted wire and, by hand, with
  zls 0.16. Gotcha found: `.{}` serializes as `[]` with `std.json`, so empty JSON
  objects need a field.
- Editor fixes: the wheel no longer snaps back to the caret (an IME's empty
  composition report, sent whenever the text-input area moves, was counted as an
  edit that scrolls to the caret); the scrollbar thumb drags. The Zig index
  resolves parameters, locals and call results to their types, so `b.` in
  `build.zig` completes from `std.Build`.
- Hover and signature help: `Ui.setTimer/cancelTimer` (one-shot timers folded into
  `tick`/`nextWakeMs`); a second popup slot `Ui.tip` so a suggestion list and a
  hint coexist; `CodeEditor` key/edit hook *lists* (`addKeyHook`, `addEditHook`,
  `removeHooks`; replaces the single `on_key`/`on_edit` props so completion,
  signature help and others can all attach), `rectOfOffset`, `wordAtPoint`.
  `widgets/hover.zig` has `Hover` (rest on a word) and `SignatureHelp`
  (`enclosingCall` scans back for the unmatched `(`, counts commas); the Zig
  providers answer from the AST index (`Index.lookup`, doc comments).
- Workbench (`zig build workbench`): a code editor on the ZON text beside the
  builder, synced both ways; parse errors go to the status line. Examples build
  ReleaseSafe by default (`-Dexample_optimize`) because the software rasterizer
  is too slow in Debug.
- Buttons and text fields get inner spacing from the theme (`button_padding`,
  `field_padding`) when their style has no padding, so rounded corners stay
  clear of the text. The preview root grows to fill its frame (builder only), so
  `fill` heights work in a document root.

- Platforms are decided in one place per concern: `build.zig` finds SDL3 by
  target, `pty.zig` picks a terminal backend, `process.zig` stops a Windows child
  through a job object, `stb.zig` lists fonts per system. Project-relative paths
  use `/` everywhere. Two standard-library quirks on Windows shaped the code
  (seen under wine): `Dir.access` misses nested files under a folder handle (use
  `statFile`), and listing one folder handle twice can miss renames (open a fresh
  handle).
- Window icons come from RGBA pixels (`sdl.Window.setIcon`), with a small PNG
  decoder in `render/png.zig` so no image library is needed. `sdl.setAppId`
  covers desktops that take the icon from a `.desktop` file instead.
- Tooltips belong to the `Ui`, not to widgets: `setTooltip(node, text)` works on
  any node, one place handles delay and dismissal, and they reuse the `tip`
  popup that editor hovers use (whichever is already showing wins).
- Icons are node data, not a widget: the `Ui` keeps the bitmaps, uploads them as
  textures to whichever backend renders, and the paint pass draws one before a
  node's text, so any leaf node can have one.

## Next steps

Ordered by the spec-drift notes (`NOTES/spec-drift-notes.md`); the notes are the
authority for rationale, and a few items are recommendations, not requirements.

1. The C facade (`src/capi/`), once the core Zig library is done.

Smaller gaps: theme metrics (padding, min sizes) and a painter measure override; layout follow-ups (width-constrained text measure, grid tracks and explicit
placement, calc `Length`, wrap growing a fit-sized container); draw commands for
transforms, image quads, shadows, paths; a model interface for lists and trees;
more languages, bracket matching, find/replace, soft wrap, and folding in the
editor; undo/redo and password mode in text fields; HarfBuzz/FreeType backend
(ligatures, bidi, GPOS kerning); a bundled default font. `ui.zig` still imports
every widget (the notes suggest moving it out of `core/`).
