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

Still to do: (b) stock ZIR without the dbg flag, (c) type facts and canonical id scheme,
(d) dependency logging, (e) where the compiler reads files, (f) memoized calls.
