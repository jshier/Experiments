# Unwrap design system

How Unwrap's windows look and behave, so every screen agrees. The tokens and components are code in
`Unwrap/Design/`; this file holds the decisions and their reasons. Research behind it:
`Writeups/Unwrap-Inspector-Research-2026-12-19.md`. Started 2026-12-19.

## Principles

1. **A system utility first.** Unwrap replaces Archive Utility: it looks like macOS, takes the user's accent color,
   and uses system controls, materials, and text styles. It adds its own look only where macOS has nothing to say:
   the inspector's drawing.
2. **Quiet until asked.** Nothing appears for quick work (the progress window waits 500 ms); nothing animates for
   decoration; windows open where the person left them.
3. **Numbers are exact somewhere.** Every drawn size or share has its exact value one step away: beside it, in the
   inspector pane, or in a help tag.
4. **Color never works alone.** Status colors come with a symbol; data colors come with a legend, a name on hover,
   and a list.
5. **Smooth at display rate.** Nothing on the main thread costs more than a frame's share (8.3 ms at 120 Hz, aiming
   at under 5 ms): data is polled, drawn in batches, and laid out off the main actor.

## Brand

The app icon carries the brand (indigo tile, orange flame, silver disk; `Icon/make-icon.swift`). The UI doesn't:
`AccentColor` stays empty so controls take the user's accent, and no window uses the icon's colors. The launch
window shows the icon itself, which is enough identity for a utility.

## Tokens (`Design/Tokens.swift`)

### Spacing

| Token | pt | Use |
|---|---|---|
| `Spacing.text` | 4 | Lines of one text group (a title and its counts) |
| `Spacing.related` | 6 | Controls of one group; above and below a list of rows |
| `Spacing.compact` | 8 | Small items in a bar or legend |
| `Spacing.rowVertical` | 10 | A row's top and bottom inset |
| `Spacing.standard` | 12 | A row's items; sections of a pane |
| `Spacing.inset` | 16 | A row's or pane's leading and trailing inset |
| `Spacing.window` | 20 | Window content the system doesn't inset |
| `Spacing.section` | 24 | Unrelated groups |

Forms (`Form` with `.formStyle(.grouped)`), toolbars, sidebars, and inspectors keep the system's own spacing: the
tokens are for Unwrap's own layouts.

### Text roles

Text styles only, never point sizes (they follow the text-size setting and each script's line height).

| Role | Style | Use |
|---|---|---|
| `.title` | `.title2`, semibold | A window's or panel's title, where the content shows one |
| `.heading` | `.headline` | A group's heading |
| `.body` | `.body` | Most text, a progress row's title |
| `.secondary` | `.caption`, secondary | Notes, explanations, form footers, a row's second line |
| `.numeric` | `.caption`, secondary, monospaced digits | Counts and sizes that change while shown |
| `.code` | `.body`, monospaced | Commands, stored names shown as stored |

One secondary size (`.caption`): the Settings footer's `.footnote` became `.secondary`.

### Radii

`Radius.small` 3 (bars, swatches, drawn rectangles large enough to show corners), `Radius.medium` 8 (cards, drop
targets), `Radius.large` 12 (the launch window's drop area). System controls keep their own.

### Motion

| Token | Animation | Use |
|---|---|---|
| `Motion.standard` | `.smooth(duration: 0.3)` | Moving or resizing: a zoom, a re-scale, a panel |
| `Motion.quick` | `.snappy(duration: 0.15)` | Feedback: hover, selection, a button's state |

Every animation goes through `.animation(_ motion:, value:)`, which turns movement into a 0.1 s crossfade under
Reduce Motion. Nothing animates for decoration; rows appearing in the progress window don't animate (they come in
bursts).

## Color

- **Text**: `.primary`, `.secondary`, `.tertiary` only. Text never takes a data or status color.
- **Status** (`Status`): critical (red, `xmark.octagon.fill`), warning (orange, `exclamationmark.triangle.fill`),
  success (green, `checkmark.circle.fill`), info (secondary, `info.circle.fill`). The symbol takes the color; the
  text stays in `.secondary`. Shown through `StatusNote`; no bare `.foregroundStyle(.red)` anywhere.
- **Surfaces**: system backgrounds (`windowBackgroundColor` for windows, `controlBackgroundColor` behind the
  inspector's drawing), materials only where the system uses them (sidebars, toolbars, popovers).

### Data colors (`Design/DataPalette.swift`, the asset catalog's `Data Colors`)

The inspector colors entries by **type family**, from the name's extension (bytes, case-folded, looked up packed
in an integer: no strings per entry). Seven families take the categorical slots in a fixed order, so a family's
color never depends on which others are present:

| Slot | Family | Light | Dark |
|---|---|---|---|
| 1 | Code | `#1E88FF` | `#3A93FF` |
| 2 | Images | `#FF6A1F` | `#FA6818` |
| 3 | Audio & Video | `#00C9A0` | `#00B894` |
| 4 | Documents | `#F4A500` | `#CC9000` |
| 5 | Archives | `#FF5CA8` | `#FF4A94` |
| 6 | Programs & Libraries | `#13A92C` | `#10B42C` |
| 7 | Data | `#7A50FF` | `#9A82FF` |
| — | Other | `#B4B7BE` | `#5C5F66` |

Stepped brighter and more saturated on 2026-12-19, each slot as light and as chromatic as its mode's lightness band
allows. Validated with the dataviz skill's `validate_palette.js` on macOS's content backgrounds (white; `#1E1E1E`):
every slot inside the band, adjacent pairs pass color-vision separation (worst ΔE 12.5 light, 9.6 dark) and the
normal-vision floor (23.5, 20.3); in light mode four slots sit under 3:1 against white, which requires visible
labels or a table (the inspector has both). The palette's eighth hue (red) is left out so no family reads as an
error.

**Cells**: every rectangle has slightly rounded corners (3 pt, a quarter of its short side when smaller) and an
opaque 1 pt border in its color around an interior at 70% (82% in dark mode, where 70% went muddy). Cells under
5 pt are drawn solid. A fill is three paths per palette entry (`MapCells`: interiors, then borders filled even-odd,
and whole shapes for veils and hatching), never a shape per rectangle; drawing cost the same as the flat fills
(Draw p50 0.91 ms, max 1.36 ms on Xcode's `.aea`; `RESULTS.md`).

**HDR** (Settings › General, off by default, `MapUsesHDRColors`): the seven hues and the compression scale's
colored steps go one exposure stop brighter (`Color.exposureAdjust`, the compression steps in proportion to their
distance from the neutral midpoint), drawn by canvases in `.extendedLinear` under `.allowedDynamicRange(.high)`. Every
data color goes through `enableHDRIfNecessary(stops:)` (`Design/HDRColor.swift`), which resolves against the inspector
window's `usesHDRColors` environment value, so the legend's swatches and the outline's icons match the map. The color
sets stay SDR: one can't follow an app setting.
Neutrals (Other, folders, aggregates, the midpoint) stay as they are. On a display without headroom the hues are
tone-mapped back to about their SDR selves.

**Zoom** (re-rooting a folder in the whole view moved every item at each step, so a person aiming for one lost it):
the map is one picture that's magnified, never laid out again for a folder, so nothing moves while zooming and an
item can be followed down to its bytes. Every item's place is fixed by its bytes (the top levels' large folders keep
their header bands, which grow with the picture); gaps, insets, borders, corners, and labels are screen points at
every zoom. A folder's or a "smaller items" rectangle's insides appear where it is once its short side is about 26 pt
on screen; a run opens when its largest member can stand alone. Labels and folder chips stay in the visible part of
their rectangle.
- **The geometry** (`MapLayout.swift`): the *world* is the map at zoom 1, the view's size; `MapTransform` (scale ≥ 1,
  origin) puts a world point at (point − origin) × scale, Doubles (at the deepest zoom a world point is 1e-5 of the
  view), scale clamped to [1, `maximumScale` 10⁵] and the origin so the world covers the view. A world rectangle is
  its byte area alone: no gaps or insets in world units except the header bands of folders that have one at zoom 1
  (depth ≤ 3, larger than 92 × 72 pt), which keep the band and their 2 pt insets in proportion. Each container has a
  detail scale k: a folder's is max(k(parent), 26 / its shorter side) (`opensAt`, `minimumFolderSide` 24 + 2), an
  aggregate's max(k(container), 26 / its shorter side, 12 / √(its largest member's area)) × 1.001, so at that scale
  its largest member stands alone and runs never nest into identical aggregates; its insides are drawn when the
  scale reaches k, laid out once in its world rectangle with merging (`minimumSide` 12 pt) at its own k. Snapshots
  hold screen rectangles (Float32) for the transform they were made at; world rectangles live only in the worker.
  Runs of small items are cached by both ends and found by walking siblings from the first (`ArchiveTree`); keyed by
  parent and first member, a run whose first members merged again found its own layout and recursed without end.
- Rejected: sticky folder chips clamped to the visible part of their ancestors (the breadcrumb names the focus); open
  folders without a band get a chip at their corner when large, skipped where it would cover an ancestor's.
- Scroll (a wheel's notch 15%, a trackpad's or Magic Mouse's swipe smoothly, its factor capped at 0.8–1.25 an event,
  momentum included) and pinch (each event's magnification applied to the current scale, about where the pinch
  started) zoom at the pointer; a scroll with ⌘ held moves the map (a wheel's line 20 pt). Settings swap the two (a
  plain scroll moves, the key zooms) and choose the key (⌘, ⌥, ⌃, or ⇧; pinching always zooms, dragging always
  moves): `MapScrolling`, read per event. A press that comes up within 4 pt of where it went down is a click
  (selects); one that moves further pans, following the pointer from its first move (a closed hand while dragging);
  ⌥, ⌘, or ⇧ held as it starts moving draws the marquee instead (⌘ and ⇧ adding to the selection). Clicks, drags,
  and double-clicks are one SwiftUI gesture, and scroll and pinch come from AppKit events: a `MagnifyGesture` beside the drag held every step back until mouse-up.
- Double-clicking a folder or a run of small items, the breadcrumb, Show on Map, a search's matches, and the back
  button animate to fit (the scale's logarithm evenly, the point it's about fixed; Reduce Motion jumps).
- The folder the map settles on (spanning nearly the whole view at its centre) is the focus: the breadcrumb, legend,
  and outline follow it; it changes when a scroll, pinch, or pan ends, never during one, and keeps the selection.
- While entries stream in or the window resizes, the item at the view's centre keeps its place and size on screen.

**In an area layout every pair of families can touch**, and no palette of more than three hues separates every
pair. So hue never identifies alone:
- fills are separated by a gap of the surface color (1 pt at the smallest sizes, 2 pt where rectangles are large);
- the legend names each family with its share, and clicking a family dims every other to the neutral (facets by
  interaction);
- hovering names the item; the companion list names everything.

Other data colors:
- **Aggregate** (`DataPalette.aggregate`): a region standing for items too small to draw, labelled with a count.
- **Folder** (`DataPalette.folder`): folders' own bands where a layout draws them.
- **Unknown size**: the neutral, hatched at 45°.
- **Compression** (`DataPalette.compression(ratio:)`): diverging, stored ÷ original (poles `#0A6CF0`/`#F03A3A`
  light, `#4FA0FF`/`#FF5A5A` dark); 1.0 a neutral gray (`#C9CBD0`/`#55575D`, a step off the folders' bands, or a
  translucent stored file vanished into the band behind it), smaller
  toward blue (compressed), larger toward red (grew); mixed in a perceptual space. Formats with solid blocks have no
  per-entry ratio: those entries take the neutral and the legend says why.
- **Selection**: an outline in the primary ink with a ring of the surface inside it, which shows on any fill (never a
  hue change). **Keyboard focus**: the system's focus-ring color.

## Components (`Design/Components.swift`)

| Component | What | Replaces |
|---|---|---|
| `StatusNote(status, text)` | A one-line note with its status symbol | Red `.caption` text in the credential prompt and Settings |
| `ReservedLine { … }` | A line that keeps its height while empty | `Text(verbatim: " ")` placeholders |
| `.buttonStyle(.icon)` | A borderless symbol button, secondary until hovered | The stop button's `.plain` + `.font(.title2)` |
| `SizeBar(fraction:tint:)` | A 4 pt capsule bar for a share | — (lists, legend) |
| `ArchiveIcon(archive:size:)` | The Finder icon at 16, 32, or 64 pt | The progress row's private icon |
| `.textRole(_:)` | A text role's font and style | Ad hoc `.font`/`.foregroundStyle` pairs |

A component goes here once a second screen needs it; until then it stays private to its screen.

## Windows

- **SwiftUI content in AppKit-hosted windows**: the launch window (one instance), each inspector (one per archive,
  or per RAR volume set), and the progress window are `NSWindow`s with an `NSHostingView`, made and closed by the app
  delegate as the store's state says, so windows follow TCA state (the app is background-only until it shows one,
  and the progress window must appear without activating the app, which a scene can't do). Settings stays a SwiftUI
  `Settings` scene. Window restoration is out of scope for now: an inspector isn't reopened at the next launch.
- **Several archives, together or one after another**: inspectors are tabs of one window (AppKit's window tabs,
  tabbing identifier `Inspector`): those opened together in their order, those opened later at the end of the frontmost
  inspector window's tabs, the first new one selected; reads that walk a stream (Apple formats, tar, StuffIt) go one at
  a time, so a later one doesn't slow the first. Expansions share the progress window, a row each, each with its own
  Stop; one opened later starts as admission allows (a small ZIP, 7z, or RAR beside a large expansion at once, in the
  file system slots it leaves; another large one after the first's writing). The window grows with its rows up to 400 pt, then scrolls. A row whose
  expansion waits for its turn (NativeArchives' `ExpansionAdmission`: the machine's memory, the destination volume's
  file system) says "Waiting to expand “name”…", and its Stop cancels it before anything is staged.
- Resizable windows set a default and a minimum size (the window's content size and `contentMinSize`):
  the inspector 1,100 × 720, at least 720 × 460. The inspector window keeps its frame under the autosave
  name `Inspector`; new inspectors are its tabs. Fixed-size windows (progress 440 pt wide, Settings 500) keep their
  widths and size their height to the content.
- Failures stay `NSAlert`s from the app delegate (one at a time, naming the archive) until a window owns the
  failure: an inspector shows its own failures inside it.

## The inspector: data, extraction, outline, search

Decided 2026-12-19 after an adversarial review of the inspector's plan; open items are in `RESULTS.md`, "Open items".

- **Opening.** Settings › General "Opening an archive: Expands it / Opens it in the inspector" (`OpenAction`, default
  Expands, as Archive Utility) applies to Finder double-clicks, `open`, the Dock, and Open With; the launch window's
  Expand… and Inspect… ignore it, and the CLI is unaffected. Opening an inspector calls `comeForward()` (the app
  launches background-only); Reopen with no windows shows the launch window. An archive already inspected brings its
  inspector forward (found by its volume set and file identity: `ArchiveVolumeSet.identities(of:)`). Asking that waits for
  the disk, off the main actor, so what's asked for waits in `Archiver.State.openRequests`: only new archives are asked
  about, each answer is opened in one change of the state, against what's open then (an archive opened twice at once is
  still one), and requests keep their order, but one whose server hasn't answered lets the next go ahead after 250 ms.
  Opened while quitting, an archive is expanded first (`QuitSequence`). `Archiver.State.isIdle` is false while a request waits, or
  while any inspector, its walk or extraction, or the launch window exists; quitting after a launch's archives are done
  happens only with no inspectors, and cancels their walks and extractions and waits for removals, as for expansions.
- **Bulk data never enters TCA state** (diffing 170 K entries per change, and `DebugSnapshot` dumping them): the
  feature holds intent and lifecycle (phase, focus folder, selection, coloring, extraction); the tree, layouts,
  outline rows, and search live in an `InspectorDocument` per inspector, reached through the `archiveInspector`
  dependency keyed by the inspector's id. Tasks handle every error, `CancellationError` after a window closes included.
- **Entries as they're recorded** (NativeArchives' `CatalogFeed`): the walk's `ArchiveCatalog.append` (through
  `ContentOptions.feed`, so every format feeds it) publishes `CatalogBatch`es, structs of arrays sharing one arena
  reference (one retain a batch, no `ArchiveItem` per row), every 1,024 entries and in a `defer` on return, throw, or
  cancellation; the feed records how the walk ended (`.completed`, `.failed`, `.cancelled`), and `options.archiveID` is
  set first so fed items equal the finished catalog's. The inspector polls it; nothing is pushed per entry. Size for
  the map's scale while reading: `.aea` states its decoded total (`expectedSize`), a plain `.aar` its file size;
  otherwise the map scales to what's read and re-scales, animated, as it grows (entries and bytes don't arrive
  together: at 40% of Xcode's entries, 19% of its bytes). Cost: `NativeArchives/RESULTS.md`, 2026-12-19.
- **The tree shows what expanding would write** (`ArchiveTree`, built on `PathClaims`: nodes are claim records plus
  links and totals, ~28 bytes a node, 12–15 MB at 170 K, one arena reference, never `ArchiveItem`s). As
  `extractionChoice` decides: entries shadowed beneath a file or link and later duplicates are counted aside, never
  in totals; a named fork's bytes go to its file; AppleDouble `._X` and `__MACOSX/…` merge into their target and draw no
  area; a hard link's bytes count once; symbolic links have no area. Case-insensitive volumes may merge `Foo` and
  `foo` on extraction: documented, not modelled.
- **Selections are by entry, not by path**: `ArchiveTree.selection(for:)` builds literal exact selectors from the
  claimant entries' stored names at and under the nodes, so `..`-bearing and mixed-normalization names are never
  re-spelled and stream walks can stop early; the root gives `nil`, everything. ⌘A selects every child of the focus
  folder (what's drawn and listed); extraction resolves the selection off the main actor.
- **Extraction is Finder-like**: one selected item comes out beside the archive as itself (`a/b/c/file.txt` →
  `file.txt`); several come out in a folder named for the archive, re-rooted at their deepest common parent (`a/b/x`
  and `a/b/y/z` give `Archive/x` and `Archive/y/z`), through Disk's `ExtractionSettings.strippedComponents` (as `tar
  --strip-components`: paths and hard-link targets lose that many components, entries with none left are skipped,
  top-level names counted after stripping). It goes through the app's expander, so it shares the progress window,
  sweep journal, App Nap opt-out, priority, and the compression and quarantine settings; the walk runs at
  `.userInitiated` too, and the inspector keeps the credentials it opened with. Extraction waits for the walk's end
  (a second walk otherwise; the button's help says so).
- **Layout per batch, in full**: each batch (≤ 30 a second) lays out what's visible off the main actor (a few
  thousand rectangles after merging, budget 4 ms), not incrementally; the strip layout's aspect loop is linear
  (benchmarked with a folder of 50 K similar children). The base canvas is an `Equatable` view keyed by the
  snapshot's version, outside any `TimelineView` (one runs only while a re-scale animates).
- **Smallest items**: an item under 12 pt a side merges into its run's aggregate; a folder shows its insides from 24
  pt. Hovering an aggregate lists its largest members (up to 8: the layout keeps their ids as it merges, a flat array
  in the snapshot; the tag fetches only their names, on the document's queue) and "and N more".
- **The outline** (⌘L, leading side): the archive from its top, folders expandable; expansion is the document's
  view state (the focus folder and its ancestors expanded while it's the focus, plus what the person expanded, minus
  what they collapsed on that path, cleared at the next zoom). Rows are one flat array built off the main actor, at
  most 1,000 children a folder followed by an "N more items" row (id `-1 - folder`, not selectable; clicking it zooms
  the map there) and 5,000 in all, taken by a generation number (no names compared on the main actor). Rebuilt when
  its key changes (expansion, focus, coloring, search, the read's end) and otherwise at most every 250 ms while
  reading (`List` reads every row's id when its rows change: `ListLaziness`).
- **Search** (⌘F): 150 ms after typing stops (`.run(id:)` keyed by the query, sleeping on the feature's clock, so a
  newer query cancels the wait), the document scans on its queue in slices of 20,000 nodes, each taking the content
  lock alone, with a generation so a newer query stops an older one; nodes arriving later are matched as they're
  ingested; a restarted read keeps the query and rebuilds its matches. A name matches when it contains the query,
  case-insensitively and by canonical equivalence (Foundation's `.caseInsensitive`), with a byte scan when both are
  ASCII; names only (building every path is the cost). The count is published with every layout; when the search
  finishes the map zooms once to the deepest folder holding every match (fading the new layout in when that folder
  wasn't drawn), veils the rest, and outlines matches; the outline shows matches and their folders (at most 2,000
  rows). The zoom before a search is remembered when the query goes from empty to non-empty and restored on clearing
  only if the map is still at the search's; the selection is kept. Return selects the top-most matches.
- **The toolbar** is AppKit's (`InspectorToolbar`, an `NSToolbar`): every item has an SF Symbol and a name, and the person
  chooses icons, icons and text, or text, and adds, removes, and moves items (View › Customize Toolbar…). AppKit saves that
  for all inspector windows. SwiftUI's `toolbar(id:)` forgets the arrangement beside a split view or a search field
  (`LESSONS.md`, 2026-12-31). Extract's label stays the same whatever is selected; its help tag and VoiceOver label say what it
  extracts. The items follow the store through one `Observations` loop a window.
- **Every command is in the menu bar too** (`InspectorCommands`: File › Extract ⌘E, Edit › Find ⌘F, View › Show Outline ⌘L,
  Enclosing Folder ⌘↑, Color By), and the shortcuts belong to the menus: a button that was taken out of the toolbar has
  none. They act on the main window's inspector (`MainInspector`, told by `HostedWindow`). Find puts the search field back if
  it was taken out.
- **Types take the mode**: an extensionless regular file with an execute bit is Programs & Libraries (Mach-O
  binaries, 42% of Xcode's bytes, were otherwise Other). A single gzip file of unknown size is one rectangle labelled
  "size unknown"; empty and link-only archives get an empty state; encrypted ZIPs (and 7z with encrypted headers) ask
  for the password at open.

### Quick Look and dragging out

Both are rows in `Archiver.expansions` with an `ExpansionDestination` other than beside the archive, so progress,
cancelling, passwords, failures, and quitting are what they are for any expansion. What they extract stays staged
(`ArchiveExpansion.stage`) until the expander is told to discard it.

- **Quick Look** (Space in the outline or on the map, or the context menus): the selection's files, at most 1,000;
  folders and links have no contents to show and are skipped (only folders: nothing opens). The panel is AppKit's
  `QLPreviewPanel` (`PreviewPanelController`), because SwiftUI's `quickLookPreview(_:in:)` takes files that exist: here
  each file is extracted when the panel comes to it, and a file asked for later cancels the one before. What was
  extracted stays until the panel closes. The panel follows the selection behind it.
- **It asks first** when more than 500 MB have to be decoded for the file (`Inspector.Preview.unaskedByteCount`): its
  own size, and in a solid archive everything before it (NativeArchives' `Archive.decodingGroups`; a 7z archive with
  fewer folders than files counts as one stream, which can ask too soon, never too late).
- **Previews are staged in `$TMPDIR/Unwrap Previews`**, in the sweep journal while they're there, so the launch after a
  crash removes them as it does an expansion's leftovers.
- **Dragging rows** (not the map's tiles, whose drag pans) promises files: `NSFilePromiseProvider`s from an
  `NSDraggingSource` behind the list, which watches a press until it's a click (given back to the list) or a drag.
  SwiftUI's `dragContainer` with `FileRepresentation` was left: nothing in its interface says that the Finder takes
  several files or folders from it.
- **One extraction for one drag** (`ItemDrag`): the first promise the Finder asks for starts it, for every dragged
  item, staged in the folder of the drop (so on its volume, and quarantined as an expansion); each item is then renamed
  to where the Finder says, never over anything. Items not asked for within 60 s of the last are given up. A failure is
  one alert, and an error to the Finder for each item; a cancelled one is `userCancelled`.
- **A path from the archive never leaves the staging folder**: `..` and links on the way are refused by Disk's
  `publishItem(at:as:)`, which moves each item (atomically, with its locks and ACL as they were). Of two dragged items whose
  names differ only in case, a Mac's volume keeps the first; the other's promise fails, rather than giving the first's contents.
- **A drag given up while items move** closes its staging folder after the last of those moves, not under them.

## Archives together (1.3)

Opening several archives runs them together where that can beat running them in turn, judged for the whole process
from the machine as it runs, not by each expansion taking the machine. Measurements: `RESULTS.md`, 2026-12-19 ("many
archives at once" and after).

- **What limits many-file archives is file creation inside APFS**, below anything the process sees: one Xcode archive
  keeps ~13 of 32 cores busy and its lanes' queue near empty, yet two at once take what two in turn take, and four,
  each with its own lanes, took 1.5–2.5× as long (64.3 s against 38.9 s). Archives whose cost is CPU (a few large
  files) scale: eight 400 MB `.xz` together in 2.47 s against 2.17 s for one.
- **Shared file system slots** (Disk's `VolumeSlots`, `Disk/ARCHITECTURE.md` §5): one pool per APFS container (two
  volumes of one container share it; other file systems per `fsid`), `max(fileSystemWidth + 1, passWidth)` wide, so a
  lone extraction runs as before and a small one beside an Xcode one still gets a slot (an M1 or M2 Ultra's pool was
  exactly one extraction's lanes wide). Older extractions are served first; after 64 jobs a lane hands its slot to an
  older waiter only.
- **Admission** (NativeArchives' `ExpansionAdmission`, after `Archive.open`, so credentials are asked before any wait,
  and before staging, so a waiting expansion has staged nothing; its row says "Waiting to expand"). Per container: the
  first always starts; behind one of many entries (over 1,024, or not known) the next starts once it's past writing,
  so its passes overlap the next one's start; one archive known to have few entries (`Archive.knownEntryCount`: ZIP,
  7z, RAR, 1 for a compressed or encoded file) at a time starts beside it at once; behind one of few entries, more
  start after it has run 100 ms with the container's backlog under half that time, doubling (1, 2, 4, …), and only
  waiters known to be small join such a batch. Memory: FIFO against half of `hw.memsize`, the first always admitted,
  each estimate capped at that share (AEA/AA/xip `max(1 GiB, cores × 64 MiB)`, 7z/RAR 2,816 MiB, others 256 MiB, plus
  8 MiB a writer). Evaluated on every admit and release and every 100 ms while anything waits. A waiter cancelled
  returns before anything is staged; a `.needsCredential` re-run goes to the back.
- **A saturation signal alone failed**: admitting while the container's lanes weren't backlogged let all four Xcode
  archives in (a lone one never backlogs while its decoders ramp up). Each iteration's numbers are in `RESULTS.md`.
- **Inspectors**: catalogs that walk a stream (Apple formats, tar, StuffIt) are read one at a time (`AsyncLimiter(1)`
  in `LiveArchiveInspector`), header catalogs (ZIP, 7z, RAR) at once.
- **The command-line tool does the same**: `unwrap A B C` expands through `ExpansionAdmission.shared` (one archive
  skips it), each printing its note as it finishes, password prompts one at a time; the app's row model is
  NativeArchives' `ExpansionProgress`, drawn by `ArchiveCommandLine`'s `ProgressBoard` as two lines per archive at the
  bottom of standard error every 250 ms, on a terminal only (`--progress`/`--no-progress`), lines cut to the
  terminal's width by character widths (emoji, VS16, marks; control characters drawn as `?`). The password is read
  with the tool's own terminal loop on macOS as on Linux, so a Ctrl-C at a prompt cancels the other archives' work
  cleanly (`readpassphrase`'s `read` isn't interrupted by a Ctrl-C another thread takes).
- **`unwrap extract -d DIR A B …` together**: every archive writes into one directory, where order decides what an
  existing item means, so archives that may make one path run in the command line's order and the rest at once
  (`ExtractionTurns`), giving the in-turn result for every `--existing`. Footprints (`ExtractionFootprint`) come from
  the catalog where opening reads it (ZIP, 7z, RAR, StuffIt, XAR, one compressed file, Mac encodings), cleaned as
  extraction cleans names and folded to `CaseFolding`'s caseless form (on a case-sensitive volume that finds more
  meetings than exist: parallelism lost, never results). Two meet on a shared item, a file against a folder, or a
  folder entry against anything written inside it (its times are set when its archive ends); shared folders without
  entries don't. Stream formats (`.aea`, `.aar`, `.xip`, tar, cpio), a Mac encoding with `--archive-utility`, and an
  unreadable directory meet everything. Meetings are found once per archive through a path index
  (`ExtractionFootprintIndex`); re-checking every waiter at every event cost 200 small ZIPs a third more CPU.

## Localization

- `Localizable.xcstrings` holds every string. Xcode's editor fills it when it builds; `xcodebuild` (`mise run
  build`) only extracts, so after a command-line build run `xcrun xcstringstool sync Unwrap/Localizable.xcstrings
  --stringsdata .build/DerivedData-Debug/Build/Intermediates.noindex/Unwrap.build/Debug/Unwrap.build/Objects-normal/arm64/*.stringsdata`.
- UI text is a literal (`Text("…", comment:)`) or a `LocalizedStringResource` with a comment; never a `Text` built
  from a `String` made in code, never sentences glued from pieces. Strings that interpolate say what each variable
  is, by position.
- Numbers through format styles: sizes `.byteCount(style: .file)`, counts `.number`, shares `.percent`, dates
  `.dateTime`. Stored names are shown as stored (`Text(verbatim:)`), decoded leniently from their bytes.
- `.leading`/`.trailing`, never `.left`/`.right`; no fixed widths for text.

## Accessibility

- Every interactive element has a label; icon-only buttons take their title as the label and a help tag.
- Groups that read as one thing are one element (a progress row: title, value, `.updatesFrequently`).
- Drawn content (the inspector's canvas) gives VoiceOver the current level's largest items as synthetic children,
  the rest as one "N smaller items" element, each with name, size, share, selection state, and an Extract action;
  the companion list is the complete accessible form.
- Keyboard: everything selectable is reachable with arrows (the map: ←/→ siblings in archive order, ↑ the folder,
  ↓ its first item, the map panning to show it); Return opens (zooms to a folder, extracts a file), ⌘↑ goes back to
  where the map opened, Edit › Select All (⌘A) selects the focus folder's items, Escape clears, Space opens and
  closes Quick Look on the selection.
- Reduce Motion through `Motion`; Increase Contrast through the gaps between fills and system colors.

## Performance rules for UI

- No view reads state that changes faster than it must redraw; polled values are read by the smallest view that
  shows them (`ExpansionProgressView`'s rule).
- Collections that grow while shown never feed `List`/`ForEach` directly with a value that changes every poll
  (`ListLaziness/RESULTS.md`: `List` reads every element and id on each change).
- Large drawings are one `Canvas` drawing batched fills (one path per color) from an immutable snapshot laid out
  off the main actor; hover and selection draw in a second canvas above it. The base canvas stays in the hierarchy
  during a transition, which draws over it (swapping the canvas for the transition's cost a 6.9 ms first draw).
- A zoom or pan draws the last snapshot under the affine map to the view's transform (only the canvases read it, from
  an `@Observable` viewport); a new snapshot is laid out when the scale leaves [0.8, 1.25] of the last's, the view
  leaves its 25% overscan, or the gesture settles. Snapshots hold what's in view and the overscan, from a per-tree
  cache of each container's layout, one layout per turn of the document's queue.
- The main actor never waits behind a layout: what a window sets (size, zoom, coloring) has a lock of its own, the
  tree another that only the document's queue and the reader's `@concurrent` calls take. A feature's task runs on the
  main actor, so anything it awaits that opens an archive or walks the tree is `@concurrent`.
- No file system call on the main actor, however small: a folder on a server that doesn't answer stops the app there.
  Reducers ask through a dependency whose live methods are `@concurrent`, NativeArchives gives apps only async entry points
  (`Archive.open(at:)`), and icons are looked up and rendered elsewhere (`ArchiveIcon`; an `NSImage` opens its cached
  image as it's first drawn). Debug builds check: Disk's calls and those marked `MainThreadCalls.note(_:)` are reported on
  the main thread, as a runtime warning in the app and a failure in a test (`MainActorTests`). What's left there is
  AppKit's own: the open panel, a window's `representedURL` (set once the archive's file has answered), localized strings.
- Work on a queue of the document's own, not the cooperative pool: a walk's parallel decoding fills the pool, and a
  pump there ran every 300 ms instead of every 33.
- Per pointer move, only the hover: what depends on the snapshot and the selection (the selected rectangles,
  VoiceOver's items) is computed when they change.
- Verify with `Tools/frames` (AppKit's update timing, or the frame probe's signposts with `-FrameProbe YES`) and the
  map's own signposts (`Layout`, `Draw`, `Apply`, `Transition*`, category `inspection`) on an awake, unlocked 120 Hz
  display: no hitches while entries stream in or while zooming (Unwrap/RESULTS.md, 2026-12-19, "The inspector"). A zoom
  is measured with `-MapZoomProbe YES` (scripted steps into the view's centre once the archive is read, signposted
  `ZoomProbe`; "Continuous zoom").
