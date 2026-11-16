# Comptime analysis: decisions and QA-0 spike results

Plan: zigct as an analysis engine for the editor (hover, "show generated type", completion on
generated types). The plan text lives with Spencer; this file records decisions and measurements.

## Decisions (Spencer, 2026-11-16)

- `comptime.analysis = live | on_demand | off`. **Default `on_demand` for now.** Measure first,
  then decide about making `live` the default.
- **"Trust this project" gate**: zigct's module graph runs `build.zig` (arbitrary code), so no
  analysis starts for a project until the user trusts it. The choice is remembered per project.
- Resource limits (wall clock, memory) are set large during development and tuned from numbers.
- Settings never change themselves. Std cache has its own budget. Virtual documents are fine.
  Cache persisted per project. ReleaseSafe zigct out of scope.
- Review changes accepted: coarse invalidation first (hash of module-graph files + environment),
  per-declaration deps only if measurements demand; thin hover slice before the persistent cache;
  warm-process question answered in QA-0; decide the canonical type id scheme in QA-0(c);
  per-probe error isolation tested.

## QA-0(a) batch cost (Debug zigct, `build-obj -fno-emit-bin -j1`, file imports std)

File: `const L_i = std.ArrayList(u<i+1>); comptime { _ = @sizeOf(L_i); }` repeated n times.
Needs `--zig-lib-dir <zig 0.17.0 lib>` (zigct has no lib dir next to it).

| probes | wall | peak RSS |
|---|---|---|
| 0 (just `@import("std")`) | 0.44 s | 95 MB |
| 1 | 0.51 s | 98 MB |
| 10 | 0.55 s | 99 MB |
| 50 | 0.65 s | 100 MB |

- Fixed cost about 0.45 s, marginal about 4 ms per probe. **Batching is the whole win**;
  one run per file or per module graph is cheap.
- Cold and warm (same `--cache-dir`) are identical: with `-fno-emit-bin` the compiler redoes
  Sema every run, so the compiler's own cache gives nothing. Any caching is ours.
- This is far below the 9 s from the earlier spike (that figure probably included the debug
  hooks, a bigger module graph, or std paths that these probes do not touch). Re-measure on the
  real IDE project (module graph from `zigct build`) before trusting it for live mode.
- Implication: `live` may be viable after all; decide after measuring on a real project.

### Same measurement on the real IDE module graph (`-fno-emit-bin -j1`, Debug zigct)

Module args taken from the compile command that `zigct build ide` runs (`ps` while it builds;
`ZCT_DRYRUN=1` did not stop the real compile in this run, and `zigct build` needs
`ZIG_LIB_DIR` set). Probe roots import the `zigui` module plus `build_options`.

| probe root | wall | RSS |
|---|---|---|
| `@sizeOf(zigui.Rect)` | 0.63 s | 112 MB |
| `@sizeOf(std.ArrayList(u32))` | 0.60 s | 114 MB |
| `@sizeOf(zigui.Ui)` (pulls in layout of most of the toolkit) | 9.9 s | 143 MB |
| whole `examples/ide.zig` (everything reachable from main) | about 50 s | 230 MB |

- Cost follows **how much project code a probe forces Sema to resolve**, not the probe count and
  not std. std generics are cheap (0.6 s); a big project type is not.
- Work shared inside a run is paid once, so probes that touch the same big types amortize.
  Per-probe cost is therefore unpredictable: record `elapsed_ms` per fact and let the UI show it.
- For caching: a std-rooted fact (`std.ArrayList(u32)`) can be answered in about 0.6 s alone, so
  a cold std miss is acceptable on demand. Project-type facts can be 10 s: they need the cache
  and stale-while-revalidate, and `live` over a large project stays off by default.

## QA-0 (b) stock ZIR (read from the patched tree, `~/.cache/zigui-ide/zigct/src/zig-0.17.0`)

- The only thing that changes the ZIR is the global `std.zig.AstGen.zct_emit_comptime_dbg`, set in
  `src/main.zig` only for the DAP and trace modes (lines 289 and 365). A query mode simply does
  not set it, so its ZIR is the stock compiler's.
- The ZIR cache key (`Zcu.PerThread.updateFile`) is file path + compiler version string + backend;
  it does **not** include the flag. So debugger runs and query runs must never share a
  `--cache-dir`: a debugger run would poison a query run's ZIR with the extra `dbg_stmt`s, and
  the other way round the debugger would find no dbg ZIR. Keep the rule "own cache dir per mode".
  Sharing the user's real `.zig-cache` with query runs is possible in principle but not worth it
  (and a zigct build reports the stock version string, so it would not even be distinguishable).
  Since the cache does not speed up `-fno-emit-bin` runs anyway (QA-0 a), use a private dir.

## QA-0 (e) where the compiler reads source

- Exactly one site reads `.zig`/`.zon` source: `Zcu.PerThread.updateFile` (src/Zcu/PerThread.zig,
  opens at ~477, reads into `source` at ~638). It already has the debugger's injection hook
  (`zct_hook.injectionFor`, text appended to one file). An **overlay** (path -> unsaved contents)
  is a small change there: if the path is in the overlay, use that buffer instead of the file,
  and skip the stat-based ZIR cache validation for it (the cache is keyed on mtime/size/inode).
- `@embedFile` is read separately (`PerThread.zig` ~2946, `newEmbedFile`); translate-c outputs go
  through the cache manifest. An overlay for embed files is optional.
- So QA-5 (unsaved edits) needs no shadow tree: pass `path -> contents` in the handshake.

## QA-0 (d) dependency recording: the compiler already tracks it

- Per-declaration source hashes exist in ZIR: `Zir.getAssociatedSrcHash(inst)` (lib/std/zig/Zir.zig
  ~4887), the same hash the incremental compiler uses to decide whether a declaration changed
  (`Zcu.zig` `.src_hash` dependee, ~4598).
- The incremental dependency graph (`Zcu.markDependeeOutdated`, dependee kinds `.src_hash`,
  `.nav_val`, `.nav_ty`, `.interned`, `.embed_file`, `.source_file`, ...) records, per analysis
  unit, what it read. A probe's dependency list can be read out of that graph after the probe's
  unit has been analyzed, instead of instrumenting every resolution point. This is much smaller
  than the "log each resolution" patch in the plan. To verify in QA-1: make a probe unit, finish
  analysis, enumerate its dependees, map `.src_hash` to (file, decl name, hash).
- Therefore per-declaration invalidation may be cheap enough to do from the start. The coarse
  fallback (hash of all module files + environment) stays as the first, simplest key.

## QA-0 (c) type facts and the canonical id

- The data already exists: `zct_hook.onType` / `typeInfo` give name, kind, field names and field
  types, `abiSize`, `abiAlignment` after layout is resolved. Missing for facts: field offsets,
  defaults, decls, tag type, layout kind (auto/extern/packed), `is_pub`. All are reachable from
  `Type` (`structFieldOffset`, `structFieldDefaultValue`, namespace decls); call
  `resolveStructLayout` / `resolveUnionLayout` first (only `onType`'s `.layout` phase does today).
- Type ids are `InternPool.Index` values: **valid only within one run**. The cache key must be
  textual. Proposal: `canonical = <declaring file, relative to its module root or `std`> + ":" +
  <the compiler's type name, which includes the generic arguments, e.g. Aligned(u32,null)>`, plus
  the declaration's line to separate two same-named types in one file. Types mentioned inside the
  name keep their own fmt names, which can collide across files, so `type_refs` carry
  (file, name) pairs rather than bare names. Anonymous/tuple types: use the structural text.
- Decide when QA-1 prints real facts; the transcript will show how names look.

## QA-0 (f) memoized comptime calls

- Memoization only affects re-observing a call (`want_memoize` in Sema.zig ~7246;
  `zct_hook.skipMemo` turns it off for the debugger). A declaration probe reads the declaration's
  resolved value/type, which is always available, so memoization does not hide it.
  Confirm with a golden in QA-1 (two identical calls, probe both declarations).

## Gate result

All six QA-0 questions have an answer without building anything big:
1. Batching wins on the fixed cost, but cost follows project code, not probe count. (a)
2. Query runs use the stock ZIR and a private cache dir. (b)
3. Overlay for unsaved edits is a small patch at one read site. (e)
4. Dependencies can come from the compiler's incremental graph. (d)
5. Type ids are run-local; the cache key is textual. (c)
6. Memoization is not an issue for declaration probes. (f)

Next: QA-1 (`zigct query`, probe consumer, facts, goldens). First thing to prove there: enumerate a
probe unit's dependees and print offsets/defaults, on `std.ArrayList(u32)` and a user generic.

## QA-1 progress

Built and committed (zigct patch level 2, goldens `test/ct/query*`):

- `launch {query: true}` + injected probe functions give `zigct/fact` events (types: kind, size,
  align, layout, fields with offset/default, pub decl names, 1-based declaration line; values:
  type and text; failures: `kind: "error"` with the compile error's message).
- Per-probe error isolation works: a failing probe reports its error and the others are still
  answered. A probe that fails in AstGen (`Missing`, an undeclared identifier) gets **no fact**;
  the client treats a probe with no answer at `terminated` as failed (its text is in stderr).
- `zigct/deps` event per probe: what its evaluation read (see below).
- Deviation from the plan: query mode rides on the existing DAP handshake instead of a new
  `zigct query` subcommand. The patch is much smaller and the IDE already has the client.
- Found on the way, fixed: injected text was not part of the ZIR cache key (a second run with
  other probes in the same cache dir reused the first run's ZIR), and `File.getSource` re-read the
  file without the injected text when reporting errors from a cached ZIR (compiler crash).

### (d) answered: dependency lists per probe

The compiler's own graph cannot be read per unit (entries do not say which dependee they belong
to), and `Sema.declareDependency` returns early unless the compile is incremental. So query mode
taps `declareDependency` (one line) and keeps depender -> dependee edges itself; at the end of
a probe it follows units (nav_val, nav_ty, type_layout, struct_defaults, func) from the probe's
comptime unit and reports the leaves: declarations (`src_hash`, with name, line and source hash),
namespaces, `namespace_name` (a name looked up in a container), files, embedded files.
The probes' own scaffolding is filtered out (the client sends `inject.firstLine`).

Measured on a small file, per probe (project file entries; `std` entries are many more):

| probe | project-file dependencies |
|---|---|
| `Unrelated` (a plain struct) | `Unrelated` |
| `K = other()` | `K`, `other` |
| `P = Pair(u32)` | `P`, `Pair` |
| `L = std.ArrayList(u8)` | `L`, `std`, plus about 240 entries in std (array_list, debug, math, lang, ...) |

So per-declaration invalidation works: editing `Unrelated` leaves the others valid. The `std`
leaves carry source hashes, so a std cache can be keyed on the hashes of what it read (or simply on the std version).

### Still open for QA-1
- `type_refs` (facts linking to other types by canonical id).
- The IDE side: fact store, trust gate, settings, hover provider.
- Enum values/tag type, union offsets, declaration kinds and signatures in facts.
- The unsaved-edit overlay (QA-5).
