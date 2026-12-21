# Inspector window: four designs, 2026-12-19

Prototypes for the archive inspector, for review before anything goes into the app. Each design is SwiftUI built on
`Unwrap/Design/` (tokens, `TypeFamily` colors, `StatusNote`, `SizeBar`), rendered from real listings by `render.sh`
(`unwrap list -j` over Xcode 27.3 RC's `.aea` (167,552 entries, 10.43 GB) and archive-coverage's `tree-ditto.zip`). The
constraints come from `Writeups/Unwrap-Inspector-Research-2026-12-19.md` (Parts 2 and 3) and `Unwrap/DESIGN.md`.

```sh
Designs/Inspector/render.sh [map|layers|stream|browser …]   # → Images/<design>-<state>-<light|dark>.png
```

States: `full` (complete catalog), `streaming` (the first 40% of entries, as a stream format delivers them),
`selected` (three items selected, swift-frontend, LLDB.framework, and CoreTypes.pkg, with clang hovered and the
inspector pane open). Extras: `map-zip-*` (a directory format), `map-isolated-light` (the legend's Code clicked).

**Prototype structure**: `Prototypes/Model.swift` (a `Listing` struct of arrays, `ArchiveTree` with parents, children
in archive order, folder totals and dominant family, built from any prefix), `Layouts.swift` (pure nonisolated layouts
to a `RectSnapshot`: Float32 rects, fill index, node or aggregate index; aggregation of runs too small to draw),
`Chrome.swift` (one batched `Canvas` per layer, the selection overlay `Canvas`, legend, pane, hover tag, mocked
toolbar), `Designs.swift` (the four views), `Render/main.swift`. The window chrome is drawn with shapes because
`ImageRenderer` can't draw NSToolbar or AppKit-backed controls; in the app they're a real toolbar, `.searchable`, a
`Picker`, and `.inspector`.

**Two findings from the data, whichever design wins:**
- **Entries and bytes don't arrive together.** At 40% of Xcode's entries only **19% of its bytes** have arrived (the
  platforms' SDK headers come first; the toolchain's large binaries come later). A view scaled to the entries so far
  would grow its largest items 5×. Every design below scales against the archive's whole size, estimated from bytes
  read (`progress`), and draws the unread rest as a hatched region.
- **The type classifier needs the mode.** By extension alone, 42% of Xcode's bytes are Other: Mach-O binaries have
  no extension (`swift-frontend`, `LLDB`, every framework's binary). The prototypes treat an extensionless file with an
  execute bit as Programs & Libraries, which brings Other to 6%. Proposal: `TypeFamily(name:mode:)` in
  `DataPalette.swift` (not changed here).

Shared behavior (all four): click selects, ⌘-click toggles, ⇧-click extends a range in archive order (Map, Layers,
Stream; the Browser in its sort order), selecting a folder means its subtree (`EntrySelection` `.subtrees`); the
toolbar's Extract button reads "Extract All" until something is selected, then "Extract N Items"; the context menu
offers Extract…, Quick Look (Space), Show in List, Zoom In; ⌘A, Escape, ⌘↑ (up a level), Return (zoom or open); the
hover tag gives name, size, and share only, the pane the exact bytes; the legend isolates a family on click; Reduce
Motion turns zooms into crossfades (`Motion`).

## 1. Map (strip treemap)

Images: `map-full-*`, `map-streaming-*`, `map-selected-*` (zoomed into the toolchain's `usr`), `map-zip-*`,
`map-isolated-light`.

- **Concept**: the user's idea made stable: every file a rectangle with area by size, nested by folder, in an
  *ordered* strip treemap (Bederson et al. 2002), so siblings keep archive order and appending entries changes only
  the last strip. Opens at the first folder with more than one child (`Xcode.app › Contents`).
- **Layout**: breadcrumb above; the map; a status line (totals, "N smaller items grouped"); the legend with shares.
  Large folders near the zoom root get a header band with their name (at most 3 levels down, ≥ 90 × 70 pt), others a
  2 pt inset; files ≥ 70 × 30 pt get their name on a surface pill; runs of consecutive siblings under 5 × 5 pt merge
  into "N smaller items" (the aggregate fill, a neutral hairline, a count where it fits). Gaps of the surface color:
  2 pt between large fills, 1 pt between small.
- **Interactions**: click selects (a folder's header selects the folder), double-click or Return zooms into a folder
  (animated rect interpolation of old and new snapshots, `Motion.standard`), breadcrumb or ⌘↑ goes back; marquee drag
  selects every item it touches; arrows move in archive order (←/→ siblings, ↑/↓ parent/first child); clicking an
  aggregate zooms to its folder and selects the run.
- **Streaming**: scale fixed to the estimated total; the unread part is one hatched region at the end of the root's
  strips. Folders still filling (the one being read) re-lay out inside their own rectangle; everything before them is
  final. Cost: a re-layout per poll of the open folder only (O(its descendants)).
- **Accessibility**: `accessibilityChildren` with the current level's largest items (≤ 30) plus one "N smaller items"
  element, each with name, size, share, selection, and Extract; the companion list (the Browser's outline as a
  toggleable bottom pane or ⌘L) is the full form.
- **Scale**: at Xcode's root, 92,827 of 167,552 entries are in aggregates, and the drawing is 11 batched fills a
  frame whatever the count. Frame risk: the layout itself (stripRects is O(k²) per strip in the worst case; run off the main actor, one
  per poll at most) and label resolution (cache resolved text per snapshot).
- **Pros**: answers "where is the bulk" at a glance for any tree, the most visually striking, familiar from disk
  analyzers, stays put while streaming. **Cons**: area comparisons are imprecise; deep trees spend space on nesting
  insets; folders still being read move.

## 2. Layers (icicle)

Images: `layers-full-*`, `layers-streaming-*`, `layers-selected-*` (zoomed into `Contents`).

- **Concept**: depth as rows, size as width, siblings in archive order (icicle plot; Instruments' flame graph).
  Lengths, which people compare best, on one axis; the whole hierarchy visible at once.
- **Layout**: rows sized to the subtree's depth (22–40 pt); folder cells in the folder fill with a 3 pt underline in
  their dominant family (so the upper rows say where each kind lives); files in their family; children narrower than
  3 pt merge into an aggregate cell and aren't descended into. Names where a cell is ≥ 44 pt wide.
- **Interactions**: click selects, double-click zooms a cell to full width (the profiler gesture), ⌘↑ zooms out;
  ↑/↓ move by depth, ←/→ by sibling; ⇧-click extends along a row; marquee selects across rows (a folder and its
  descendants count once).
- **Streaming**: the root row is scaled to the estimated total; the unread width is hatched on the right across all
  rows; new entries append on the right of each row, nothing to their left moves.
- **Accessibility**: rows map naturally to a VoiceOver tree (row = level, synthetic children per row's visible cells).
- **Scale**: O(nodes) layout, hit test = row index plus a binary search. Lowest frame risk of the drawn designs.
- **Pros**: most precise reading of sizes, simplest to make fast, keyboard model is obvious. **Cons**: the area under
  shallow branches is empty (Xcode's tree leaves the lower third of the canvas mostly blank), little room for file names past row 6,
  less striking than the Map; with most entries in deep, thin branches, 165 K entries are in aggregates at the root.

## 3. Stream (archive order as cost)

Images: `stream-full-*`, `stream-streaming-*`, `stream-selected-*`.

- **Concept**: the archive's decoded bytes laid out in order, folded into rows like text (each row a fixed number of
  bytes: 869 MB for Xcode), with each entry a run along it and a band under each row naming the folders (two levels
  below the root, alternating shades). Unique to archives: it shows what reading a selection costs. The selected
  state washes out what reading skips and outlines (accent) what it decodes: for `.aea`, the selection's segments
  (independently decodable); the pane gives the total ("Decodes 723.5 MB in 3 runs of segments: 6.9%") and what a
  non-seekable format (`.tar.gz`) would decode to reach the last item (9.41 GB). For 7z, the same overlay would show
  solid folders from their start; for ZIP, only the entries themselves.
- **Interactions**: click selects, ⇧-click selects the byte range between (a contiguous read), marquee across rows
  selects a stretch of the stream; hover over a band names the folder; a "Color by: Compression" mode is natural here
  (stored ÷ size per entry, per block where the format is solid).
- **Streaming**: the stream fills like text being typed: what's read is final, the rest hatched. The only design where
  streaming moves nothing at all.
- **Accessibility**: the rows read as a sequence ("row 5, 3.47 GB to 4.34 GB: swift-frontend, …"); the companion list
  is the full form.
- **Scale**: O(entries) layout, runs under 2.5 pt merged; zero risk of re-layout jumps.
- **Library needs beyond the others**: real positions. Until `ArchiveItem.Location` (or a public per-entry block or
  segment index) is public, offsets are cumulative decoded sizes, which is exact for `.aea`/tar order but not for
  stored offsets or 7z folder boundaries.
- **Pros**: tells the user something no other tool does (why extracting one file from a `.tar.gz` takes as long as
  all of them, which selections are cheap); perfectly stable while streaming. **Cons**: says nothing about hierarchy
  beyond the bands; most entries are slivers (over 120 K aggregated); a secondary view, not a home screen.

## 4. Browser (outline with size bars)

Images: `browser-full-*`, `browser-streaming-*`, `browser-selected-*`.

- **Concept**: the conservative option: a native outline (in the app a `Table` with disclosure, sorted by size) with a
  `SizeBar` per row (share of its parent, tinted by family), size, item count, and kind; a sidebar with a small
  overview Map of the current folder (selection outlined) and every family's share as a `SizeBar`.
- **Interactions**: everything native: arrows, ⇧/⌘-click, type-select, Space for Quick Look, drag out with file
  promises, column sorting; double-click a folder makes it the current folder (breadcrumb, ⌘↑ back); clicking the
  overview zooms to that folder.
- **Streaming**: rows in archive order until reading finishes (no jumping), then by size; folder sizes still growing
  carry an ellipsis. The data source must not hand `Table` a 170 K collection that changes every poll
  (`ListLaziness/RESULTS.md`): rows are children of the current folder, published with stored ids, throttled to 4 Hz.
- **Accessibility**: native; this is also every other design's companion list.
- **Scale**: per expanded folder, not per entry; zero drawing risk; the overview is a small Map.
- **Pros**: most precise, most accessible, least work, fits Archive Utility's replacement role. **Cons**: one path at a
  time, the overview is too small to explore in, the bulk is visible only by sorting.

## What the chosen design needs from NativeArchives

All four need the same three additions (the research's list); the Stream design adds the fourth.

1. **A streaming catalog prefix**: during a stream format's walk, a published count of valid entries over storage a
   reader on another thread can share (chunked arrays, since the catalog's arrays reallocate as they grow), plus
   bytes read ÷ archive size for the scale estimate. Polled by the view at frame rate, paused when complete.
2. **Public extraction with a selection**: `Archive.extract(into:options:)` (or a public wrapper) taking
   `ArchiveOptions.selection` built from the selected nodes' paths with `.subtrees` scope.
3. **`ArchiveTree`** (phase 2): parent index, children in archive order, folder totals (bytes and entry counts),
   synthesized folders for archives without directory entries, buildable incrementally from a prefix.
   `Prototypes/Model.swift` is the shape the prototypes needed (plus the dominant family per folder, which the app can
   compute from `TypeFamily`).
4. (Stream only) **A public per-entry position**: block, segment, or folder index and offset, so the cost overlay is
   exact rather than cumulative decoded size.

## Recommendation

1. **Map, with the Browser's outline as its companion pane** (a toggleable bottom or side list sharing the
   selection). It's the user's idea, the strongest overview, and the ordered strip layout keeps it stable while
   streaming. It carries the most risk of the four: label placement, layout cost per poll, and the nesting insets. Build it
   first, with the signposted renderer and Hitches gates from the research.
2. **Layers** as a second mode of the same window ("View as: Map | Layers"): same snapshot pipeline, cheapest to
   draw, best for comparing sizes. It's the fallback if the Map misses the frame budget at 170 K.
3. **Stream** as a later mode once positions are public: the feature no other archive tool has, but it doesn't stand
   alone as the inspector.
4. **Browser** alone is the safe minimum. Its outline should ship regardless, as the companion list and the
   accessible form, so it's less an alternative than a part of design 1.
