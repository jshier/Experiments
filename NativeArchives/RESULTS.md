# NativeArchives: results

The archive layer's own benchmarks (`Benchmarks/NativeArchivesBenchmarks`, package-benchmark): catalogs, entry
selection, and link resolution over 170 K synthetic names shaped like Xcode.app's tree (fixed seed, the glob work's
generator in `~/Scratch/inspect-glob.noindex`, 112 bytes average). M3 Ultra (32 cores), macOS 27.3, Xcode's toolchain
(Swift 6.4.4). Other agents were building throughout: instructions and mallocs are the firm figures, times a sanity check.

```sh
swift package --disable-sandbox benchmark baseline update NAME --no-progress
../Tools/slim-baselines . && ../Tools/bench-table . selection-before selection-after
```

## Selection: a table of exact names (2026-12-18)

`EntrySelection` held exact selectors in a `[ArchivePath: Int]`, hashing each name with SipHash (about 880
instructions for a 112-byte name, even for one selector), and walked `.subtrees` ancestors by making an `ArchivePath`
per level and hashing each prefix from its start. Now (`SelectorTable.swift`):

- Exact names in one byte arena, keys as offset and length, an open-addressing table (load ≤ 0.5, slots of hash and
  key index) found by CRC-32 (`Bytes.CRC32`: `crc32x`, 8 bytes an instruction) and one `memcmp` where the hash matches.
- A bitmap of the names' lengths: a name or ancestor of a length no selector has isn't hashed or looked up.
- `.subtrees`: one forward pass finds the slashes (Bytes' SIMD scan) and continues the CRC only up to prefixes of a held
  length (32 kept; deeper ancestors are hashed on their own), then the ancestors deepest first; no `ArchivePath` per
  level.
- Construction: no array per selector for its normalization forms (an ASCII path appends only itself), so building
  allocates 8 times whatever the count (the table's three blocks, the forms' arrays); a non-ASCII selector still costs
  Foundation's NFC and NFD strings.

Semantics unchanged (NFC/NFD forms, a glob is also its unescaped literal, literal paths never glob, first selector of a
name wins); a differential probe against the dictionary and `parent` walk (depths to 45, doubled slashes) agreed.

Every name of the catalog (170 K) per iteration for the `Match` rows; instructions per name in the last column.

| Benchmark | Instructions before | after | Mallocs before | after | Time before (µs) | after | Instr./name after |
|---|---:|---:|---:|---:|---:|---:|---:|
| Catalog append 170K | 781 M | 781 M | 170,000 | 170,000 | 38,900 | 38,800 | |
| Selection build 10K exact | 59 M | 28 M | 10,000 | 8 | 4,330 | 1,600 | |
| Selection build 150K exact | 891 M | 414 M | 150,000 | 8 | 69,300 | 24,400 | |
| Selection build 150K exact 10% non-ASCII | 1,880 M | 1,363 M | 336,000 | 171,000 | 124,000 | 73,300 | |
| Match exact 1 | 149 M | 21 M | 0 | 0 | 14,600 | 899 | 124 |
| Match exact 10K | 153 M | 45 M | 0 | 0 | 16,200 | 4,430 | 265 |
| Match exact 150K | 151 M | 56 M | 0 | 0 | 16,400 | 4,540 | 329 |
| Match subtrees 10 folders | 1,230 M | 141 M | 0 | 0 | 95,600 | 14,600 | 829 |
| Match subtrees 10K exact | 1,096 M | 205 M | 0 | 0 | 87,700 | 19,100 | 1,206 |
| Match glob **/*.json | 163 M | 35 M | 0 | 0 | 14,600 | 1,330 | 206 |
| Match glob 100 mixed | 265 M | 145 M | 0 | 0 | 20,400 | 9,240 | 853 |
| LinkResolver init 170K | 171 M | 806 M¹ | 2 | 4¹ | 17,100 | 84,000¹ | |
| LinkResolver resolve 10K | 209 M | 198 M¹ | 90,000 | 80,000¹ | 12,900 | 13,400 | |

¹ Not this change: another session changed `Links.swift` and the read path (`PathClaims`) between the two runs.

Matching allocates nothing (thresholds of 0 mallocs on every `Match` row). A loop over the catalog alone (`path(at:)`,
its arena's retain and release) is most of `Match exact 1`'s 124 instructions a name; `Match exact 150K`'s extra is the
CRC of 112 bytes and the compare of the 151 K names that match. The glob rows now cost what the scratch `GlobSet`
measured (`**/*.json` 11 M, 100 mixed 117 M instructions) plus that loop: the glob's literal is no longer SipHashed per
name. `matchMatchingSelector` calls only `CRC32._update`, `memcmp`, and `GlobSet.firstMatch` (`Tools/calls`): no
retain, release, or allocation.

Not changed here: `ArchiveCatalog.append` copies each name into an `Array` before normalizing it (one malloc per entry,
170 K); `LinkResolver.resolve` makes arrays per call (9 mallocs a resolve) and its name index is a SipHash dictionary
(the same table would serve it).

## Link claims: `LinkResolver.init` back down (2026-12-19)

`LinkResolver.init` now builds `PathClaims` (the first entry of a path claims it, and its folders as folders only
implied): every name and each of its unclaimed folders in an open-addressing table, CRC-32 with a keyed fallback,
NFD folding, folders claimed only up to 1,023 bytes. That made it 257 M instructions (171 M when it was a name
index alone). The fixture's names come in random order and no folder is an entry, so the last entry's parent
(`knownFolder`) rarely matches: most names look their parent up, and 0.7 folders a name are claimed. Profile and
`Tools/calls` showed: the folder walk hashing each unclaimed prefix twice; `lastSlash` a byte loop from the end beside
an 8-byte-word ASCII pass; the parent hashed even when it was known; `arenas[last] !== path.arena` per name (an
`[NameArena]` element read: bridging checks, retain, release); `isNamedFork` reading a lazy global per name; and the
table growing once (512 K to 1 M slots, every claim placed again, the new slots stored one by one by
`Array(repeating:)`).

Now: one 16-byte-lane pass per name finds the last `/` and checks ASCII (`ByteLanes`); the parent is hashed only on a
`knownFolder` miss (the name's CRC continues it), else the name once; unclaimed folders' hashes are kept (16 levels) for
their inserts; the arena check is an `ObjectIdentifier` compare; the named-fork test reads the last 8 bytes as a word
first; the table is zeroed by one `memset` and sized for a folder per entry (4 × entries slots at load ≤ 0.5), so it
doesn't grow for this fixture. Keyed fallback, NFD folding, and the 1,023-byte cap unchanged; the suite passes.

| Step | LinkResolver init 170K | Mallocs |
|---|---:|---:|
| Name index alone (before claims) | 171 M | 2 |
| Claims, round 2 | 257 M | 3 |
| One pass per name, parent hashed on a miss, hashes kept | 202 M | 3 |
| Arena check by identifier | 199 M | 3 |
| Zeroed by `memset` (table still grows) | 191 M | 3 |
| Sized for a folder per entry (no growth) | 178 M | 2 |

| Compact layout: 8-byte slots over 16-byte records (below) | 184 M | 4 |
| No arena retained per name | 177 M | 4 |

(The middle rows are whole-process instruction deltas scaled to one init; the first two and the last are the
benchmark's: 177 M, 4 mallocs, 12.9 ms against 22.6 ms at 257 M.) `LinkResolver resolve 10K` 174 M → 170 M;
`Match subtrees` rows unchanged (141 M, 205 M).

The 24-byte slots sized at 4 × entries (178 M) doubled memory, so the table is now compact: slots of 8 bytes (the
claim's 32-bit hash and its index in a dense array plus one; 0 is empty, so one `memset` makes an empty table), the
claims in that array in claim order as 16-byte records (name pointer, length with the folder flag in its top bit,
claimant). A probe compares the slot's hash before reading a record. Growing re-places only the 8-byte slots by their
stored hashes; the records grow ×2 on their own (`Array`), never re-placed; the keyed switch hashes every record again.
Slots presized at 4 × entries (load ≤ 0.5), records at 1 × entries.

Memory (power-of-two slot counts):

| Layout | Slots | Records | 195 K entries, folders are entries (claims ≈ entries) | This fixture (≈ 1.7 claims an entry) |
|---|---|---|---:|---:|
| Round 2: 24-byte slots, 2 × entries presized | 24 B each | — | 12 MB (63 B an entry) | 24 MB after growing (123 B) |
| 24-byte slots, 4 × entries | 24 B each | — | 24 MB (123 B) | 24 MB (123 B) |
| Now: 8-byte slots, 4 × entries; 16-byte records | 8 B each | 16 B a claim | 8 MB + 3.1 MB = 11 MB (57 B) | 8 MB + 6.2 MB = 14 MB (73 B) |

The 4 mallocs are the slots, the records, the records' one growth for this fixture's folders, and the `arenas` array.

Still 6 M over the name index's 171 M: the claims do work the index didn't (each unclaimed folder is claimed; a missed
parent is a second lookup with a `memcmp`; an append per claim). Left: Robin Hood placement would allow a load of 0.75
(fewer slots) under the keyed-fallback threshold.
