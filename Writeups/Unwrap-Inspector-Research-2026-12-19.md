# Unwrap's archive inspector: research, 2026-12-19

Research only: nothing was built, run, or measured for this note. It covers four things: what the app looks like today
and its TCA26 pin (Part 1), ways to visualize archive and disk contents (Part 2), how to draw many rectangles in SwiftUI
at display rate and how to check that it does (Part 3), and what all of this means for the design system and the
inspector (the last section). There are no designs here yet. Machine: Mac15,14 (M3 Ultra); main display a Studio
Display XDR, whose refresh rate `system_profiler` doesn't report (check it at run time, Part 3).

## The data the inspector has

From `NativeArchives/Sources/NativeArchives/Contents.swift` and `NativeArchives/ARCHITECTURE.md` ("Reading contents"):

- **`ArchiveCatalog`** (public, `RandomAccessCollection` of `ArchiveItem`): the entries as the archive stores them,
  in archive order. `index` is final as soon as an entry is recorded. The catalog is a struct of arrays (kinds, sizes,
  stored sizes, times, modes, encryption, link targets) with names in a `NameArena` of 64 KiB chunks that never move.
  `isComplete` is false for a prefix left by a walk that stopped early. An item has `path`
  (`ArchivePath`, raw bytes, with `parent`), `kind` (`file`, `directory`, `symbolicLink`, `hardLink`, `other`),
  `size?`, `storedSize?`, `modificationTime?`, `mode?`, `linkTarget?`, `isEncrypted`, and `index`. It is `Identifiable`
  by index and hashed by archive and index.
- **`EntrySelection`** (selectors as exact paths or globs; scope `.entries` or `.subtrees`) and **`ContentRequest`**
  (`.selection(…)` or `.items([Int], of: catalog)`, with an optional range and `followsLinks`). `read(_:into:)` delivers
  entries through a synchronous `ContentSink`. Each format reads a set of entries in one pass per 7z folder or solid
  stream. `contents(of:range:limit:)` returns bytes, enough for a preview.
- **Extraction with a selection**: `ArchiveOptions.selection` is public. NativeArchives closes the selection over what
  it needs (hard-link data, file-copy sources, `._` attachments), and every format honors the result as an
  `ExtractionSubset`.

Gaps that matter for a streaming inspector (facts for the plan, not designs):

1. **`catalog()` only returns once it is complete.** Directory formats (ZIP's central directory, 7z's header, RAR,
   XAR's TOC) have their catalog in milliseconds. The stream formats (`.aea`, `.xip`, `.aar`, tar, cpio) build it during
   a walk: about 1.6–2 s for Xcode's 170 K entries. To show entries as they stream in, the app needs entries delivered
   during that walk. The catalog grows only at its end and its indices never change, so publishing "the first N entries
   are valid" is enough. Today, though, the arrays reallocate as they grow ×2 (only the name arena stays put), so a
   reader on another thread needs chunked arrays, a lock, or copies. "Add only what's absolutely required" points to the
   smallest of these: a prefix count the walk publishes, which the UI polls. That matches the rule that progress is
   polled atomic counters.
2. **`Archive.extract(into:options:)` and `extract(to:…)` are `package`.** The Xcode app sees only public API, so
   extracting a selection from the app needs them public, or something public that wraps them.
3. **Where an entry lies in the archive isn't public**: `ArchiveItem.Location` is `package` and opaque, and so are the
   hard-link clusters. An "offset" or "cost to read" view can approximate position with `index` plus the running sum of
   `storedSize`. Exact solid-block and folder boundaries would need a small public summary (block index per entry).
4. **There is no tree.** The catalog has no parent indices and makes up no missing directories: a ZIP without
   directory entries has none. Every hierarchical visualization needs folder totals, which means a derived tree. The
   plan has `ArchiveTree` and `children(of:)` as phase 2 work in NativeArchives. Building the tree in the app instead
   means a second copy of logic that NativeArchives is meant to own.
5. **Sizes can be unknown.** `size` is nil for a gzip member's contents. `storedSize` is nil wherever the format
   doesn't say: inside solid 7z folders, solid RAR streams, and pbzx blocks there is no per-entry stored size, only a
   per-block one.

## Part 1: the app as it is

### Screens and surfaces

| Surface | Where | What |
|---|---|---|
| No main window | `UnwrapApp.swift` | `App` with only a `Settings` scene, plus `CommandGroup(replacing: .newItem)` holding "Expand Archive…" ⌘O. Archives arrive through `AppDelegate` (Finder, `open -a`, the Dock). A plain launch or reopen with no windows shows an `NSOpenPanel` (`AppDelegate.chooseArchives`). |
| Progress window | `ProgressWindow.swift` | An AppKit `NSWindow` (titled, miniaturizable, not closable) hosting SwiftUI `ExpansionsView` through `NSHostingController` with `.preferredContentSize`. It is 440 pt wide, its frame is autosaved, and it is ordered front without activating the app. It appears only after a delay (`Archiver.showWindowAfterDelay`). One row per archive: a 32 pt Finder icon, then either `ExpansionProgressView` (middle-truncated title, linear `ProgressView`, a `.caption` `.secondary` `.monospacedDigit` counts line, and a plain-style stop button using `xmark.circle.fill` at `.title2`) or an inline `CredentialPrompt` (a `SecureField`, or a `TextField` for a public key; Cancel and Expand as the cancel and default actions; a red note when retrying). |
| Failure alerts | `AppDelegate.present` | `NSAlert`, warning style, one at a time from a queue in `Archiver.State.alerts`. |
| Settings | `SettingsView.swift` | A `TabView` of three `Tab`s (General `gearshape`, Compression `archivebox`, Command Line `terminal`), 500 pt wide. Each tab is a private `SettingsForm`: `.formStyle(.grouped)`, `.scrollDisabled`, sized to its content. Controls: `Toggle`s with a two-`Text` label (title plus description), a `Picker` with a `Divider`, `LabeledContent` with install and uninstall buttons, monospaced selectable command examples, and a footnote footer. |
| Menus | `UnwrapApp.swift` | Only the replaced New item. Everything else is the system default. |
| Icons | `Icon/make-icon.swift` (`mise run icons`) | Drawn with CoreGraphics and CoreText, no assets: a 1024 PNG with an 824 tile, corner radius 185, and a soft shadow. A deep indigo tile gradient (`#3A2A4E` → `#232846` → `#141A30`) with an orange glow; three flame layers (`#FF6A00`/`#FF3B1F`/`#E8261C`, `#FFD23A`/`#FFA412`/`#FF7A0A`, `#FFF7C2`/`#FFE566`/`#FFC62E`); a silver disk (`#A9ACB6` → `#F4F5F7`, band `#8C909C`/`#B1B4BE`); an amber light (`#FF9A2E`, glow `#FF8A1E`); a dark exclamation mark (`#3A3D46`/`#5A5E69`). Debug builds add a construction-tape sash (`#F2A900`–`#FFE066`, text `#1A1A1A`, heavy system font, "DEBUG"). There is one single-size PNG per appiconset, with no dark, clear, or tinted variants. |

The TCA features are `Archiver` (the app: alerts, expansions, window visibility, a 250 ms poll) and `Expansion` (one
row: `@StoreTaskID expansion`, `@Trigger cancel`, a credential prompt). Progress is polled from atomic counters four
times a second. Only `ExpansionProgressView` reads the polled state, so a tick re-evaluates that one view.

### The visual language today

| Aspect | What's there |
|---|---|
| Color | System semantic styles only: `.secondary`, `.red` for errors, the default window background. `AccentColor.colorset` is empty, so the app takes the user's accent color. No custom colors in the UI; the brand palette exists only in the icon. |
| Typography | Default body text, `.caption` (progress counts, credential note), `.footnote` (Settings footer), `.title2` (to size the stop glyph), `.monospaced()` (commands), `.monospacedDigit()` (counts). No custom fonts. macOS has no Dynamic Type, but text styles still scale with the macOS 14+ text-size setting where it applies (Accessibility, Display, Text size, per app), so use text styles and never fixed point sizes. |
| Spacing | Row padding 16 horizontal and 10 vertical, `HStack` spacing 12, `VStack` spacing 4 and 6, 6 vertical around the list. Window widths fixed at 440 and 500. There is no spacing scale; each value is local. |
| Materials | None: plain window backgrounds. The Settings tabs and grouped forms get the system's macOS 26 look for free. |
| SF Symbols | `gearshape`, `archivebox`, `terminal`, `xmark.circle.fill`. Default rendering mode; no hierarchical or palette rendering, no symbol effects. |
| Components | `Form`/`Section`/`Toggle`/`Picker`/`LabeledContent`, linear `ProgressView`, rounded-border text fields, plain-style icon buttons. |
| Animation | None, explicit or implicit. Rows appear and disappear without transitions. |
| Accessibility | Each progress row is one combined element (label: the title; value: percent and counts; `.updatesFrequently`). The icon is `accessibilityHidden`. The stop button has a localized help tag that also serves as its label. Default focus goes to the credential field. Keyboard shortcuts for the default and cancel actions. Nothing checks Reduce Motion yet, because nothing animates. |
| Dark mode | Automatic through semantic styles. The icon has no dark or tinted appearance. macOS 26 icon styles want an Icon Composer `.icon` file or appearance variants; the single PNG is shown on a generated plate for tinted and clear styles. |
| Style helpers | `SettingsForm` (private) is the only shared view helper. There are no tokens, no `ViewModifier`s, no `ButtonStyle`s. |

### Inconsistencies

- **Localization is half set up.** `ProgressWindow.swift` uses `LocalizedStringResource` and `Text(…, comment:)`.
  `SettingsView.swift` builds a `String` for `status`, the Picker labels (`Text(Self.label(mode))`, a verbatim
  `Text(String)`), and failure messages, so none of those are localizable. There is a commented `.help` in one place and
  a plain `.help("Link to this copy…")` in another. No `.xcstrings` catalog exists in the project, so nothing is
  extracted yet.
- **Two secondary text sizes**: `.caption` in the progress window and `.footnote` in the Settings footer.
- **Errors** are drawn by two separate `.foregroundStyle(.red)` uses (an `AnyShapeStyle(.red)` switch in one) and
  never have a symbol. There is no shared "critical" or "warning" style.
- **A blank `Text(verbatim: " ")` reserves a line's height** in two places: a component waiting to be written.
- **The stop glyph is sized with `.font(.title2)`** on a plain-style button. It has no hover or pressed feedback other
  than the system's.
- **Windows come from two systems**: the progress window is an AppKit `NSWindow` driven from `AppDelegate`, while
  Settings is a SwiftUI scene. The inspector has to pick one deliberately (a SwiftUI `WindowGroup(for:)` can't do the
  "appear only after a delay, without activating" trick the progress window does, and an inspector doesn't need it).
- **The brand palette isn't in the app.** The icon is indigo and orange; the UI is plain system colors with the user's
  accent. That is fine for an Archive Utility replacement, but whether the inspector gets a brand tint is a design
  system decision to make once.
- **Fixed widths** (440, 500) and no minimum or ideal sizes: fine for these small windows, wrong for a resizable
  inspector.

### TCA26: the pin and the latest

- **Pinned**: `git@github.com:pointfreeco/TCA26.git`, branch `main`, revision `1131b240de` ("Allow
  `StoreTaskID.taskError = nil` (#363)", 2026-12-14), in
  `Unwrap.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`. The project refers to the package as
  `TCA26` (products `ComposableArchitecture`, `ComposableArchitectureTestSupport`). Related pins: `swift-case-paths` on
  branch `protocol-case-paths`, `swift-clocks` on branch `clocks-2`.
- **Latest**: the repository is private ("ComposableArchitecture 2.0"). It has no tags or releases; `main` is the
  line. `main` is at `47007a07cb` ("Support easier migration from the 'Child().reduce' pattern (#371)", 2026-12-18),
  **21 commits ahead, 0 behind**. The repository was pushed at 2026-12-19 07:07Z, so check again when updating.
- **Changes in the core module** since the pin:
  - **#367: an unread task error now reports an issue.** If a store task's error is overwritten or discarded before
    anyone reads `taskError`, `reportIssue` fires at the task's source location. `Expansion` runs
    `store.addTask(id: state.expansion) { … try store.send(…) }` and never reads `store.expansion.taskError`. After the
    update, a thrown `send` would surface as an issue in tests and debug builds. Clearing with `taskError = nil` now
    recurses through child tasks.
  - **#368: `store.dependencies`** (under the `Dependencies` trait) exposes a store's `DependencyValues`.
  - **Dismissal effects through `ForEach` and `IfLet`** (`withDismissEffect` around element updates and actions).
    That is the path `store.scope(\.expansions)`'s `ForEach` takes.
  - **#369/#370: shims** for `Effect.publisher` and TCA1-style cancellation. **#371**: migration support for
    `Child().reduce`: a new `ReducerMacro.swift`, and changes to `FeatureStore`, `Core`, and feature environment
    rewriting. Also an "Optimize" commit to `StoreTaskID`, and runtime enum-metadata changes.
  - **ComposableArchitecture1 compatibility work** (#373–#384: `TestStore` send, receive, and finish, `@Shared`
    testing, dismissal, `BindingAction: Sendable`, `nonisolated(nonsending)` effects). The app doesn't use the TCA1
    module.
  - `Package.resolved` and `Package.swift` changed slightly (a `DependenciesTests` target; dependency revisions). Update
    case-paths and clocks along with TCA26.
- Consult the `pfw-composable-architecture-2` skill when doing the update; its guidance may be newer than this pin.

## Part 2: visualizing archive and disk contents

### What makes this data hard

- **Count against pixels.** A 1,200 × 800 pt view has 0.96 M pt². With 170 K entries that averages under 6 pt² each,
  and sizes span about 9 orders of magnitude (0 B entries up to multi-GB files), so most entries get far less than a
  pixel. **Any layout that maps size to area must aggregate.** Below a few points per side, draw a folder's "N smaller
  items" as one region (with a texture or a count) and let zooming reveal them. This decides more than the choice of
  algorithm does.
- **Many zero-byte entries** (directories, links, empty files) have no area at all. They need a non-area form: a row
  in a list, a tick, or a minimum size with a separate style.
- **Archive order is meaningful.** Most archivers write depth-first in sorted order. For stream formats, order is also
  cost: reading a late entry means decoding everything before it (except where there is random access: ZIP, non-solid
  7z, XAR, and pbzx or xz with block indexes).
- **Streaming.** Entries arrive in archive order over 1–2 s for stream formats. A layout that re-sorts by size makes
  rectangles jump on every update.
- **Perception.** People judge length and position more accurately than area or angle (Cleveland & McGill 1984).
  Treemaps answer "where is the bulk", not "which of these two is bigger". Kong, Heer & Agrawala (2010) found that
  extreme aspect ratios hurt area comparisons, while perfect squares aren't required.

### The techniques

**Slice-and-dice treemap** (Johnson & Shneiderman 1991; Shneiderman 1992). Each level divides its rectangle along
alternating axes, in input order.
- Small items: thin slivers at depth, and labels can't fit.
- Streaming: it preserves order and is easy to grow, but every new sibling resizes the others.
- Cost: O(n) layout.
- Verdict: only useful as a baseline.

**Squarified treemap** (Bruls, Huizing & van Wijk 2000). Siblings sorted by size are laid out in rows chosen to keep
rectangles near square.
- Small items: the best aspect ratios, and labels fit where any can.
- Streaming: it sorts by size, so order is lost and the layout jumps as sizes change or items arrive. Bederson et al.
  (2002) measured that instability.
- Selection: click on a rectangle. Shift-range selection means nothing, because there is no order.
- Cost: O(n log n) per level, cheap. Hit testing needs a spatial index.

**Ordered treemaps**:
- **Pivot** layouts (Shneiderman & Wattenberg 2001).
- **Strip** (Bederson, Shneiderman & Wattenberg 2002): rows of rectangles in input order, with good aspect ratios and
  a natural reading order (left to right, top to bottom). Items appended at the end only change the last strip,
  although the overall scale still moves as the total grows.
- **Split** (Engdahl 2005), **spiral** (Tu & Shen 2007), and **Hilbert/Moore** (Tak & Cockburn 2013): more spatial
  stability as data changes.
- Recent work on stability: local moves (Sondag, Speckmann & Verbeek 2018), with a quantitative comparison of
  time-dependent treemaps in Vernier et al. (2020).
- Fit here: keeping archive order means shift-selecting a range of rectangles selects a range of the archive, and the
  keyboard can step through entries in archive order.
- Streaming: scale against the final total wherever it's known up front. A directory format's `ExpectedWork` total is
  known; for a stream format, size progress is known. Re-scale rarely and animate when it happens.

**Cushion treemaps** (van Wijk & van de Wetering 1999). Ridged shading shows nesting without borders or padding.
- Small items: very dense, with no space spent on borders, but the result has no labels and reads as dated next to
  flat macOS styling.
- Cost: a per-pixel shading pass, which in SwiftUI is a Metal shader (`layerEffect`/`colorEffect`). The alternative is
  nesting with padding and headers (Bederson 2002), which costs space at every level.

**Sunburst, radial** (Stasko & Zhang 2000; survey: Draper, Livnat & Riesenfeld 2009). Rings by depth, angle by size.
- Small items: depth is explicit, but the outer rings fill with sub-pixel arcs. Angle judgments are poor, labels on arcs
  are hard, and a lot of space goes unused.
- Streaming: every angle shifts.
- Selection: hit testing by angle and radius.
- Swift Charts' `SectorMark` handles only one level.

**Icicle plot** (Kruskal & Landwehr 1983); **flame graph** (Gregg 2016). Depth on one axis, size on the other, siblings
in order.
- Perception: size is read as length, which people judge best.
- Small items: horizontal labels fit wherever a rectangle is wide enough, and small items merge naturally.
- Streaming: layout is O(n) and order-preserving, and appending grows the plot at its end.
- Selection and keyboard: hit testing is one row lookup plus a binary search. Up and down move by depth, left and right
  by sibling, and clicking zooms a node to full width (a familiar pattern from profilers, including Instruments' own
  flame graph).
- Space: deep, narrow trees waste the area to the right of shallow branches. That can be bounded by showing a few
  levels from the current zoom.

**Voronoi treemaps** (Balzer & Deussen 2005). Organic polygonal cells from iterative centroidal Voronoi relaxation.
- Cost: expensive, iterative, and not deterministic without care. Unsuitable for 170 K entries or for streaming.
  Listed for completeness.

**Lists and outlines with inline size bars** (sorted table rows, a bar per row scaled to the parent, or a log scale).
- Small items: exact values, sortable and searchable. Native keyboard, selection, VoiceOver, and drag come for free.
- Streaming: this repository's `ListLaziness/RESULTS.md` found that **SwiftUI's `List` on macOS reads every element and
  id of its collection** whenever the collection value changes. Feeding a growing 170 K-entry collection into it 60
  times a second means about 340 K reads per update. Instead, throttle updates, give it a collection whose ids are
  stored, or use the experiment's `LazyRows`.

**Column (Miller) browser with size bars.** Finder's column view, one level per column.
- Fits macOS conventions (HIG: Column views). Lazy by level, natural keyboard and VoiceOver.
- Shows one path at a time, so there is no overview.

**Timeline or offset view** ("where in the archive"). Entries along archive order, with x the running total of stored
(or decoded) bytes: a 1-D strip, or a 2-D Hilbert-curve layout of the archive's bytes, which keeps neighbours together
in the way byte-level file visualizers do.
- Unique to archives: it shows what reading a selection costs, because the decode plan (which 7z folders or solid
  streams, how far into an `.aea`) can be overlaid on the selected entries.
- Position: until positions are public, approximate with `index` and cumulative `storedSize`.
- Charts: Swift Charts' `RectanglePlot` (vectorized) suits the 1-D form.

**Compression-ratio view** (stored ÷ size).
- Best as a color mode on any of the above: a diverging scale centred on 1.0 = stored. Or a scatter of log size
  against ratio with `PointPlot` (vectorized; WWDC24 10155).
- Caveat: solid folders, solid streams, and pbzx blocks have no per-entry stored size. Show their ratio per block, and
  say so.

### What existing tools do, in general

- **Disk analyzers**: a flat or cushion treemap, sunburst rings, or a size-sorted list with bars. A scan fills the
  view progressively. Color by file-type family or by depth. Hover shows path and size; clicking zooms into a folder,
  with a breadcrumb back. Selection leads to reveal, delete, or "collect" actions, often by dragging to a bin.
  Terminal analyzers are keyboard-only sorted lists with text bars.
- **Archive managers**: a Finder-like table or outline (name, size, packed size, ratio, date, method, CRC,
  encryption), a filter field, Quick Look on an entry, and extracting the selection from a toolbar button or by
  dragging out to Finder (file promises). Almost none visualize anything.
- Common ground: color by type family (image, video, audio, code, executable, archive, document, other); size encoded
  as area or as bar length; click to zoom; a details pane or tooltip for the exact numbers; selection in the
  visualization kept in sync with a list. The gap Unwrap can fill is a visualization tied to the extraction plan (cost,
  order, solid groups), not only to sizes.

### Interaction patterns that apply

- **Selection**: click to select, ⌘-click to toggle, ⇧-click for a range (meaningful only in ordered layouts and
  lists), and marquee drag. Selecting a folder means its subtree (`EntrySelection` `.subtrees`). Space for Quick Look
  (extract to a temporary file). Return or double-click to open; the user's setting decides between opening the archive
  and expanding it.
- **Extraction**: a toolbar button and a context menu, plus drag-out with file promises (`NSFilePromiseProvider`, or
  SwiftUI `.draggable` with a promised `Transferable`), extracting when the item is dropped.
- **Zoom and navigation**: click to zoom into a folder, a breadcrumb or path control, ⌘↑ to go up (Finder's key).
- **Detail**: an inspector pane (`.inspector`) for the selected item's attributes, a hover tooltip only for
  name and size.

## Part 3: rendering many rectangles in SwiftUI at 120 Hz

### Choosing the primitive

- **A View per rectangle** (`ForEach` of shapes, or a custom `Layout`): every subview has identity, layout, and
  accessibility costs. A few hundred is fine; thousands start to cost; 170 K is impossible. Reserve views for the
  labelled, interactive layer: breadcrumbs, a few hundred labels, and the selection outline.
- **`Canvas`**: immediate mode, one view, with the renderer called whenever SwiftUI needs a redraw. Apple's docs say
  it "doesn't offer interactivity or accessibility for individual elements" but "might provide better performance for a
  complex drawing that involves dynamic data" (SwiftUI `Canvas`; WWDC21 10021). Techniques:
  - Batch fills: one `Path` per color containing every rectangle of that color, so a frame costs as many fills as
    there are colors, not as there are rectangles.
  - Pass `opaque: true` when the view draws its own background.
  - Resolve text with `context.resolve(Text)` only for labels that fit, and cache it while the layout is unchanged.
  - Use `symbols:` with `resolveSymbol(id:)` for SF Symbol glyphs.
  - `rendersAsynchronously:` lets the canvas present asynchronously; measure it rather than assume.
- **`drawingGroup()`** flattens a view subtree into one offscreen Metal-backed render. It helps for many composited
  views and is largely redundant over a single `Canvas`. Hosted AppKit views inside don't render.
- **Metal**: SwiftUI shaders (`colorEffect`/`layerEffect`/`distortionEffect`, WWDC24 "Create custom visual effects
  with SwiftUI") can add cushion shading or a selection glow in one pass. A full `MTKView` in an
  `NSViewRepresentable` only pays off if aggregated drawing still misses the budget, which is unlikely, because pixels
  cap what is worth drawing at a few tens of thousands of rectangles.
- **Swift Charts vectorized plots** (`RectanglePlot`, `PointPlot`; WWDC24 10155: one plot per collection, group data
  by style to reduce style switches). They bring scales, axes, `chartOverlay` plus `ChartProxy` for hover, and
  Charts' accessibility. They suit the timeline and ratio views. The treemap or icicle geometry would still be computed
  by us.

### Layout off the main actor, and incremental

- Compute geometry in a `nonisolated` (or `@concurrent`) function from a catalog prefix and the derived folder totals.
  Store it as a struct of arrays (`Float32` x, y, width, height; a color index; the entry or aggregate index) and
  publish it as an immutable `Sendable` snapshot. The view only reads snapshots.
- **Ordered and icicle layouts extend**: new entries append rectangles, and only the scale and the last row or strip
  change. A squarified layout must be recomputed per level whenever a level's sizes change.
- Folder totals change on every entry, at every ancestor. The catalog has no parent index, so finding a parent means
  hashing `ArchivePath.parent` per entry, but archive order mostly keeps a folder's entries together. The tree belongs in
  NativeArchives (`ArchiveTree`, phase 2), built during the walk.
- Hit testing: icicle and strip layouts need a row lookup plus a binary search. Squarified needs a uniform grid or a
  quadtree built with the snapshot, off the main actor.

### Streaming without re-laying out everything

- **Pull, don't push.** The walk adds about 100 K entries a second. Publishing each one through Observation or TCA
  actions would flood the main actor. The app already polls atomic counters (`Archiver.pollInterval`, 250 ms); the
  inspector can do the same at frame rate. The producer publishes "N entries valid, layout version V" with
  `Synchronization`'s `Atomic` or `Mutex`, and a `TimelineView(.animation(minimumInterval:paused:))` reads it, paused
  once the catalog is complete.
- Rebuild the layout at most once per frame, and usually less: 30–60 Hz growth looks smooth. 120 Hz matters for motion
  (zoom, transitions, hover), not for data arriving.
- **Observation granularity**:
  - Keep the snapshot in one property whose identity is cheap to compare (a final class, or a version number), not as
    TCA state diffed element by element.
  - Keep hover and selection in separate properties drawn by a second, overlay `Canvas`, so moving the pointer redraws
    only the overlay and never the base layer.
  - The existing pattern of a view reading only what changes often carries over (`ExpansionRow` versus
    `ExpansionProgressView`).
- **Animation**: a `Canvas` doesn't interpolate. To animate a re-layout, keep the old and new snapshots and interpolate
  in the renderer under a `TimelineView`. Index-aligned arrays make that a vector lerp. Or use a custom `Animatable`
  parameter, such as a progress value read by the renderer. When `\.accessibilityReduceMotion` is on, cut or crossfade
  instead of moving.

### Input on a Canvas

- `onContinuousHover` for the hovered item, which also drives a tooltip.
- `onTapGesture(count:coordinateSpace:perform:)` with the location, or `SpatialTapGesture`, mapped through the hit
  index. Modifier keys come from `EventModifiers` on the gesture or the current event.
- `DragGesture` for marquee selection.
- `.contextMenu` on the whole canvas, built from the item under the pointer when it opens.
- Keyboard: `.focusable()`, `.onKeyPress` and `.onMoveCommand` for arrows, space, and return; `.focusEffectDisabled()`
  plus a drawn focus ring for the focused item.

### Accessibility for drawn content

- `accessibilityChildren { … }` replaces the canvas's children with synthetic elements built from views (Apple's
  example is a bar chart drawn in a `Canvas`). Generating 170 K elements is impractical. Expose the current zoom
  level's visible children (largest first, with the rest as one "N smaller items" element), each with a label (name),
  a value (size, share), `.isSelected` when selected, and named actions (`accessibilityAction(named: "Extract")`).
- `accessibilityRepresentation` (WWDC21 10119) can stand in a `List` or `Table` of the same data as the accessible
  form.
- `accessibilityRotor` for "Largest items" and "Selected items". `accessibilityChartDescriptor` (an
  `AXChartDescriptorRepresentable`) gives VoiceOver users Audio Graphs for any view, not only Charts.
- A companion list or table with the same selection model is the most robust accessible path, and is useful to
  everyone anyway.

### Checking 120 fps with no hitches

- **Budget**: 8.33 ms per frame at 120 Hz. Apple: "If the work that your app needs to perform on the main thread to
  update the screen is less than 5 ms, the update is usually ready in time", and the render server's work counts too
  (Xcode: Improving app responsiveness; Understanding hitches in your app).
- **Instruments available here** (`xcrun xctrace list templates|instruments`): templates **SwiftUI**, **Animation
  Hitches**, **Time Profiler**; instruments Hitches, Core Animation Commits, Frame Lifetimes, Display, Hangs, SwiftUI.
  - The SwiftUI instrument (Instruments 26+, WWDC25 306) shows long view body updates, update groups, and a cause and
    effect graph.
  - Animation Hitches shows commits, renders, frame lifetimes, and vsync. It is documented mostly for iOS; confirm it
    records a Mac app before relying on it.
- **Repository tooling**: `Tools/profile --hangs` covers hangs (Time Profiler plus `xctrace triage`). Per
  `Tools/README.md`, xctrace 27.3's `show` supports Time Profiler, System Call Trace, Swift Tasks, Hangs, and a few
  other details. It doesn't list Hitches or SwiftUI (untested, not known unsupported), so plan on `xctrace export
  --toc` and `--xpath` for those tables, generalized into a Tool (for example, a hitches mode of `Tools/profile`)
  rather than an Unwrap script.
- **Protocol**:
  1. Launch a debuggable copy (`Tools/debuggable`) with `--args -RevealsExpandedItems NO`.
  2. Open a synthetic 200 K-entry archive from a `Tools/test-data` generator; Xcode's `.aea` only as an opt-in local
     run.
  3. Record SwiftUI plus Hitches for the streaming phase, then a scripted zoom and hover phase.
  4. Gates: zero hitches; frame lifetimes within one refresh; no view body update over about 1 ms on the main thread;
     renderer time per frame from an `os_signpost` interval in the `Canvas` renderer (Points of Interest); update group
     counts that don't grow with the entry count.
- **The display**: the main display is a Studio Display XDR. `system_profiler` doesn't print its refresh rate, so read
  `NSScreen.maximumFramesPerSecond` at run time or the Display instrument's track. Variable refresh lowers the rate
  when nothing changes. A `TimelineView(.animation)`, or an `NSView`/`NSScreen` `displayLink` with a
  `CAFrameRateRange` preferring 120, asks for the full rate while something animates. Measure on the 120 Hz display,
  not a 60 Hz one.

## Implications for the design system and the inspector

- **Tokens first, from what exists**:
  - Semantic text roles mapped to system text styles: title, body, secondary (pick `.caption` or `.footnote` once),
    numeric (`.monospacedDigit`), code (`.monospaced`).
  - A spacing scale that covers today's 4, 6, 10, 12, 16.
  - Semantic status styles (critical, warning, success) with symbols, replacing the bare `.red`s.
  - One decision on brand tint: the system accent, or the icon's orange and indigo.
- **Components to extract**: the reserved-height secondary line, the icon button (stop, cancel), a status note, a
  size or ratio bar, the archive icon, the two-line toggle label. One window-hosting approach, and default sizes for
  resizable windows.
- **Localization**: add an `.xcstrings` catalog. Every user string as `LocalizedStringResource` with a comment. Don't
  build `Text` from `String` for UI text. Sizes through `ByteCountFormatStyle`, counts through number formats.
- **A data visualization palette as part of the design system**:
  - Categorical colors for at most about 8 type families (from `UTType` conformance of the name's extension; names are
    bytes until shown), checked for colour-blind safety and in light, dark, and Increase Contrast.
  - A diverging ratio scale.
  - Neutral fills for aggregates ("N smaller items") and for unknown sizes.
  - A selection and focus style that works on any fill (outline plus a darkened inset, not a hue change).
- **Motion**: an animation token pair (standard and quick) and one rule: every transition has a Reduce Motion
  fallback.
- **Inspector architecture constraints, from Parts 2 and 3**:
  - An order-preserving layout (strip treemap or icicle) is the stable choice while entries stream in. Squarified
    only once the catalog is complete, if at all.
  - Aggregate below a few points per side; never one shape per entry at 170 K.
  - One base `Canvas` drawing batched fills from an off-main snapshot, an overlay `Canvas` for hover and selection,
    and real views only for labels, chrome, and the breadcrumb.
  - Polled snapshots at frame rate, not per-entry Observation or TCA actions. Big arrays stay out of diffed TCA state.
  - A companion list or table sharing the selection: for precision, accessibility, keyboard, and drag-out. Its data
    source must not make `List` re-read 170 K ids per update (`ListLaziness`).
  - Selecting a folder means its subtree. Extraction goes through `ArchiveOptions.selection`; previews through
    `contents(of:range:limit:)`.
- **Library additions the inspector needs (only these)**:
  - Progressive catalog delivery for stream formats (a published prefix count over storage a reader can share).
  - Public extraction with a selection.
  - Possibly a public per-entry block or folder index for the cost and ratio views.
  - The phase-2 `ArchiveTree` and `children(of:)` with folder totals, so the tree isn't built twice.
- **TCA26**: update to `main`, read #367's taskError rule against `Expansion`'s task, and model the inspector as a
  feature whose state holds identifiers, selection, zoom path, and settings, while the catalog and layout live in a
  reference the view polls.
- **Verification is part of the work**: SwiftUI plus Hitches recordings on the 120 Hz display, a signposted renderer
  interval, zero-hitch gates, and an xctrace export path made into a Tool.

## Sources

Papers:
- Johnson & Shneiderman, "Tree-maps: a space-filling approach to the visualization of hierarchical information
  structures", IEEE Visualization 1991. Shneiderman, "Tree visualization with tree-maps: 2-d space-filling approach",
  ACM TOG 11(1), 1992.
- Bruls, Huizing & van Wijk, "Squarified Treemaps", Data Visualization 2000 (Eurographics/IEEE TCVG).
- Shneiderman & Wattenberg, "Ordered treemap layouts", InfoVis 2001. Bederson, Shneiderman & Wattenberg, "Ordered and
  quantum treemaps: Making effective use of 2D space to display hierarchies", ACM TOG 21(4):833–854, 2002,
  doi:10.1145/571647.571649.
- Engdahl, "Ordered and unordered treemap algorithms and their applications on handheld devices", MSc thesis, KTH,
  2005. Tu & Shen, "Visualizing changes of hierarchical data using treemaps", IEEE TVCG 13(6), 2007. Tak & Cockburn,
  "Enhanced spatial stability with Hilbert and Moore treemaps", IEEE TVCG 19(1), 2013.
- Sondag, Speckmann & Verbeek, "Stable Treemaps via Local Moves", IEEE TVCG 24(1):729–738, 2018,
  doi:10.1109/TVCG.2017.2745140. Vernier, Sondag, Comba, Speckmann, Telea & Verbeek, "Quantitative comparison of
  time-dependent treemaps", Computer Graphics Forum 39(3), EuroVis 2020 (arXiv:1906.06014).
- van Wijk & van de Wetering, "Cushion treemaps: visualization of hierarchical information", InfoVis 1999.
- Balzer & Deussen, "Voronoi treemaps", InfoVis 2005.
- Stasko & Zhang, "Focus+context display and navigation techniques for enhancing radial, space-filling hierarchy
  visualizations", InfoVis 2000. Draper, Livnat & Riesenfeld, "A survey of radial methods for information
  visualization", IEEE TVCG 15(5), 2009.
- Kruskal & Landwehr, "Icicle plots: better displays for hierarchical clustering", The American Statistician 37(2),
  1983. Gregg, "The flame graph", CACM 59(6), 2016.
- Cleveland & McGill, "Graphical perception", JASA 79(387), 1984. Kong, Heer & Agrawala, "Perceptual guidelines for
  creating rectangular treemaps", IEEE TVCG 16(6), 2010.
- Survey and catalogue: Schulz, Hadlak & Schumann, "The design space of implicit hierarchy visualization: a survey",
  IEEE TVCG 17(4), 2011; treevis.net.

Apple documentation (developer.apple.com, read through Xcode's documentation search):
- SwiftUI: `Canvas`, `GraphicsContext`, `accessibilityChildren(children:)`, `accessibilityRepresentation`,
  Accessibility fundamentals, Performance analysis.
- Charts: `RectanglePlot`; "Creating a data visualization dashboard with Swift Charts".
- Xcode: "Understanding and improving SwiftUI performance", "Improving app responsiveness", "Understanding hitches in
  your app", "Understanding hangs in your app".
- Human Interface Guidelines: Charts and Charting data, Color, Dark Mode, Typography, Accessibility, Motion, Materials,
  SF Symbols, Column views, Outline views, Lists and tables, Split views, Drag and drop.

WWDC and tech talks (developer.apple.com/videos):
- WWDC21 10021 "Add rich graphics to your SwiftUI app" (Canvas, TimelineView).
- WWDC21 10119 "SwiftUI Accessibility: Beyond the basics".
- WWDC22 10056 "Compose custom layouts with SwiftUI".
- WWDC23 10160 "Demystify SwiftUI performance"; WWDC23 10149 "Discover Observation in SwiftUI".
- WWDC24 10155 "Swift Charts: Vectorized and function plots"; WWDC24 "Create custom visual effects with SwiftUI".
- WWDC25 306 "Optimize SwiftUI performance with Instruments".
- WWDC23 10248 "Analyze hangs with Instruments".
- Tech talks 10855–10857 (the render loop, commit-phase hitches, render-phase hitches).

In this repository:
- `NativeArchives/ARCHITECTURE.md`
- `NativeArchives/Sources/NativeArchives/Contents.swift`, `Archive.swift`
- `ListLaziness/RESULTS.md`
- `Tools/README.md` (xctrace 27.3)
- Unwrap's sources and `Icon/make-icon.swift`
- TCA26 through `gh api` (read-only: commits, compare, branches)
