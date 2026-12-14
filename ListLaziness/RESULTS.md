# ListLaziness: what SwiftUI's List reads from its collection, and when

2026-12-13, Xcode 27.3 (27C47), macOS 27.2 on an M3 Ultra (Mac15,14), iOS 27.3 simulator (iPhone 18 Pro). Debug build.

## Setup

`ListLaziness.xcodeproj` (JSON `project.xcproj`, made with Xcode's `xcodeproj` and `xcprojformatter`), one
multiplatform app target. `LoggingItems` is a `RandomAccessCollection` of 10,000 `Item`s that makes each element on
demand and counts four things separately:

- **elements**: calls to the collection's `subscript`
- **ids**: reads of `Item.id` (a computed property)
- **rows made**: calls to the `List`/`ForEach` content closure (`{ Row(item: $0) }`)
- **bodies**: evaluations of `Row.body`

A run-loop observer ordered after SwiftUI's update prints what changed each time the main run loop goes idle. The app
then runs scripted steps a second apart: change unrelated state, rebuild the collection with the same contents as a
different value, (since 2026-12-14) change every element's contents, append one item, `scrollTo` the middle, `scrollTo`
the end. The data lived in `@State` on 2026-12-13 and in an `@Observable` store since; both gave the same counts.

```sh
./run.sh [MODE…]                    # macOS
./run.sh --ios [MODE…]              # a booted iPhone simulator
./run.sh --lazy indices|ids [MODE…] # the same through LazyRows (below)
./run.sh --capturing [MODE…]        # row closures that capture
./run.sh [--ios] --checks           # LazyRows' value semantics and Observation checks
# by hand: ListLaziness.app/Contents/MacOS/ListLaziness -Mode forEach -Interactive YES   (scroll and watch stdout)
```

| Mode | Code |
|---|---|
| `list` | `List(items) { Row }` |
| `forEach` | `List { ForEach(items) { Row } }` |
| `forEachKeyPath` | `List { ForEach(items, id: \.index) { Row } }` (stored id, `Item.id` never read) |
| `forEachMixed` | `List { Text("Static row"); ForEach(items) { Row } }` |
| `lazyVStack` | `ScrollView { LazyVStack { ForEach(items) { Row } } }`, for comparison |

## Results

Distinct elements touched per step (calls in parentheses where they differ). `list`, `forEach`, and `forEachKeyPath` gave
the same counts on each platform except that `forEachKeyPath` reads no ids; `forEachMixed` differs only by the one row
the static `Text` takes.

### macOS (NSTableView-backed)

| Step | elements | ids | rows made | bodies |
|---|---|---|---|---|
| launch | 10,000 (10,650) | 10,000 (10,326) | 301 (324), 0…9999 | 23 (visible) |
| unrelated state change | 0 | 0 | 0 | 0 |
| same items, new value | 10,000 (~20,350) | 10,000 (20,326) | 23 | 0 |
| append one | 10,001 (~20,350) | 10,001 (20,329) | 24 | 0 |
| scroll to 5,000 | 4,900 (9,846), 200…5099 | 4,900 | 4,900 | 23 |
| scroll to end | 4,822 (9,644), 5100…10000 | 4,822 | 4,822 | 23 |

### iOS (UICollectionView-backed)

| Step | elements | ids | rows made | bodies |
|---|---|---|---|---|
| launch | 10,000 (10,181) | 10,000 (10,150) | 16 (31) | 15 (visible) |
| unrelated state change | 0 | 0 | 0 | 0 |
| same items, new value | 10,000 (10,051) | 10,000 (10,036) | 15 | 0 |
| append one | 10,001 (10,096) | 10,001 (10,081) | 15 | 0 |
| scroll to 5,000 | 5,017, 0…5016 | 5,017 | 18 | 16 |
| scroll to end | 10,001, 0…10000 | 10,001 | 16 | 15 |

### LazyVStack (both platforms)

Launch reads only the ~35 visible elements; a new collection value or an append re-reads only those; `scrollTo` reads
every element (and id) from 0 up to the target, then makes and evaluates only the ~35 rows it lands on.

## Conclusions

- **List reads the whole collection eagerly; it builds rows lazily.** On both platforms, `List(items)` and
  `List { ForEach(items) }` subscript every element and read every id when the list first appears, and again whenever the
  collection's value changes (macOS twice per element, iOS once). Only visible rows' `body`s run. The direct initializer,
  `ForEach` inside the list, a key-path id, and a static sibling row all behave the same: none of them makes the
  collection lazy.
- **A key-path id skips `Identifiable.id`, not the subscript**: `ForEach(items, id: \.index)` still subscripts all
  10,000 elements; it only avoids the `id` getter. The elements themselves are the cost.
- **The collection is re-read only when its value changes**: an unrelated state change that re-ran the parent's body,
  rebuilding an identical `LoggingItems`, read nothing; the same contents as a different value (here a version field;
  in practice a fresh array, `filter`, or `map` per body) re-read everything. Keep derived collections out of `body`
  when they're large.
- **Row closures vs. bodies differ by platform.** iOS calls the content closure only for rows it shows (each twice).
  macOS calls it for ~300 rows at launch (spread to the last row) and for **every row scrolled past** by `scrollTo`
  (4,900 closures to jump to row 5,000), yet still evaluates only the visible rows' bodies. A cheap row closure matters
  on macOS; work in `body` doesn't run for rows passed over.
- **Re-made rows with equal values don't re-run `body`**: after an update, visible rows' closures ran again, but `Row`
  values compared equal, so their bodies didn't.
- **`scrollTo(id)` scans for the id**: on iOS and in `LazyVStack` it reads elements and ids linearly from the start up
  to the target, every time; on macOS it walks from the current position instead.
- **For comparison, `LazyVStack` is lazy in both**: it touches only the visible elements, except for `scrollTo`'s scan.

## LazyRows: making List lazy over any collection (2026-12-14)

`ListLaziness/LazyRows.swift`. Since `List` reads every element but evaluates only visible bodies, give it cheap
elements: `LazyRows` is a `RandomAccessCollection` of `LazyRow` handles (id, position, a copy of the base), and a
handle reads its base element only through `value`, which `Deferred` calls in its `body`.

```swift
List(LazyRows(model.items)) { Deferred($0, content: ItemRow.init) }             // ids are positions
List(LazyRows(model.items, ids: model.ids)) { Deferred($0, content: ItemRow.init) }  // a parallel id collection
List(LazyRows(ids: model.recordIDs, load: Record.load)) { Deferred($0, content: RecordRow.init) }  // ids, then a loader
```

Any `RandomAccessCollection` works as the base (arrays, slices with their own indices, lazy maps, custom collections);
its indices are the handles' indices, and `ForEach(rows, id: \.id)` works as well as `Identifiable`. Every mode with
`--lazy indices` (positions as ids) and `--lazy ids` (a separate `LoggingIDs` collection, items loaded by
`{ items[$0] }`), both platforms:

| Step (macOS) | elements loaded, plain | `--lazy indices` | `--lazy ids` (ids read) |
|---|---|---|---|
| launch | 10,000 | 23 | 23 (10,000) |
| unrelated state change | 0 | 0 | 0 (0) |
| same items, new value | 10,000 | 23 | 23 (10,000) |
| edit every item's contents | 10,000 (23 bodies) | 23 (23 bodies) | 23 (10,000) (23 bodies) |
| append one | 10,001 | 23 | 23 (10,001) |
| scroll to 5,000 | 4,900 | 23 | 23 (4,900) |
| scroll to end | 4,822 | 23 | 23 (4,822) |

iOS: 15 loads at launch and per step instead of 10,000. `LazyVStack`'s `scrollTo` still scans ids from the start, but
loads only the rows it shows. The row closure still runs as before (macOS: for every row `scrollTo` passes), which is
why the load belongs in the row's `body`, not the closure.

- **What it costs**: `List` still walks every handle and every id (twice on macOS) when the data's value changes, so
  ids must be cheap: stored, positions, or a plain id array. Loading moves from the collection to the visible rows.
- **Value semantics** (`./run.sh [--ios] --checks`, 14 checks, all passing on macOS and iOS): handles and rows hold copies, so a handle keeps the element it
  was made from after the array changes, rows made later see the change, slices keep their indices, and walking 1,000
  handles (forwards, reversed, by offset) loads nothing. `LazyRows` and `LazyRow` are `Sendable` when the base and ids
  are. `LazyRows(ids:load:)` is a value only as far as `load` is.
- **@Observable**: build the rows in `body` from the model's property. Checked with `withObservationTracking`: building
  `LazyRows(model.values)` tracks `values`; reading a handle's `value` tracks nothing of the model (it's a snapshot,
  and keeps its old element after the model changes); with `@Observable` elements, a row reading `value.name` tracks
  that element only, so editing one element updates one row without touching the collection. In the app, an
  unrelated store property change read nothing, and editing the contents re-ran exactly the visible rows' bodies with
  the new values.
- **Keep the inputs comparable**: SwiftUI skips the walk only when the new data compares equal to the old. A base or
  ids rebuilt as an equal value (the same array, a struct of the same fields) is free; a load closure that captured
  `items` re-read all ids when `items` changed but not on unrelated updates. Closures compare by what they capture: with
  rows re-made on every update (`--capturing list --lazy indices`), `Deferred`'s content as a function reference, a
  closure capturing an `Int`, and one capturing the same object each time all reloaded nothing, while one capturing a
  new `NSObject` per update reloaded every visible row (23 on macOS, 15 on iOS) on each unrelated update. Captured
  `String`s and arrays weren't measured.
- **A capturing row closure costs a full walk on `List(data)`**: with `--capturing` (the row closure passed through a
  generic builder, so it captures another closure), every unrelated update re-read all 10,000 elements through
  `List(data) { … }`, plain or wrapped (the wrapped walk reads only handles), while `List { ForEach(data) { … } }` read
  nothing. Both platforms.
- **Identity by position** (`LazyRows(base)`) suits data that grows at the end; an insertion shifts later rows'
  identity. Pass real ids (`LazyRows(base, ids:)`) when rows move.
