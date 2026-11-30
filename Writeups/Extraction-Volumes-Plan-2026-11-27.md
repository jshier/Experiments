# Extraction on other volumes: hard links, refused items, and what goes unquarantined (plan, 2026-11-27)

From `Bytes-Survey-2026-11-24.md`'s bugs 1 and 2 and its test scenario 1 (a volume matrix), with the open-items
bookkeeping. Bug 3 (real-archive tests skipping silently) is already done: they're `.enabled(if:)` with a reason.

## Outcome (2026-11-27)

Done as revised by the review (below), plus one more bug the exFAT test found: **publishing failed on exFAT and FAT**
(`renameatx_np` with `RENAME_EXCL` is `ENOTSUP` there), so the app couldn't expand anything onto a USB drive whatever
the archive held. `Destination.renameExclusively` makes a placeholder exclusively (a directory for a directory, an empty
file otherwise) and renames over it where the volume has no exclusive rename.

- Disk: `VolumeShortfalls` (`Destination.shortfalls`, shared with reopened destinations; `ExtractionReport.shortfalls`
  per extraction; `notes` for tools and logs): unquarantined items, hard links copied, items not made, items without
  flags. Refused hard links (`ENOTSUP`, `EOPNOTSUPP`, `EMLINK`) are copied after the deferred pass
  (`copyRefusedHardLink`); refused symbolic links and special files are counted and skipped; files are written plain
  where the volume can't compress; refused flags are dropped on a retry; `onlyItem` sees past `._NAME`.
- NativeAEA: `AEAStatistics.shortfalls`; nunarchiver and nunzip print a line per shortfall on standard error (nunzip
  opens its own `Destination`, so `ZipExtractor.extract` keeps its result type).
- The app: `.expanded(URL, warning:)`; a warning alert (its own title) for items unquarantined or not made; every
  shortfall in the log.
- Tests: fault-injected (`SyscallFaults`: `linkat`, `fcopyfile`, `symlinkat`, `mkfifoat`) in Disk's fast set;
  `TestVolume` (DiskTestSupport) images: Disk's matrix (exFAT fast; exFAT, FAT32, HFS+, case-sensitive APFS bulk),
  NativeAEA's `aa archive` tree against `aa extract` on the same exFAT volume and the Xcode-style archive plain on
  exFAT, NativeZip's quarantined staging on exFAT, the app's expansion onto exFAT. Each fix broken once: its test
  failed (copies before the deferred pass, no copy fallback, a partial copy kept, `._` counted, compression on exFAT,
  no flag retry, no placeholder rename).
- Still open: `ENOSPC` on a full volume, case- and NFC/NFD-colliding names; `UF_DATAVAULT` (`EPERM` on APFS).

## What the volumes do (probed today, `hdiutil` images, macOS 27.2)

| | exFAT | FAT32 (`MS-DOS`) | Apple's tools |
|---|---|---|---|
| `link` (hard link) | `ENOTSUP` | `ENOTSUP` | `ditto`: "Operation not supported", carries on, exit 1, the name is missing; `aa extract` the same (survey) |
| `symlink` | works | works | |
| `setxattr` (quarantine) | works (AppleDouble `._` files) | works (AppleDouble) | |
| `mkfifo` | | `ENOTSUP` | |

So on these volumes it's hard links that fail, and FIFOs on FAT. Quarantine survives (contrary to the survey's guess);
the unquarantined count matters on volumes that refuse extended attributes outright (some SMB/NFS shares), where Disk
already counts them (`Destination.unquarantinedItems`, `ExtractionReport.unquarantinedItems`).

## Review (2026-11-27) and what changed

A separate agent reviewed this plan with probes on exFAT, FAT, and HFS+ images; I confirmed 3, 4 and 10 with my own
probe (exFAT, FAT32, HFS+, APFS) and 1 in the code. Accepted:

1. **A copy in the hard-link pass misses the deferred metadata** (a hard-linked file with locking flags, extended
   attributes, or an ACL is finished by the deferred pass, which runs later). Refused links are recorded in the
   hard-link pass and copied in a pass of their own after the deferred pass, before the directories'.
2. **`fcopyfile`'s metadata rewrites the quarantine** (`COPYFILE_STAT`/`ALL`: agent dropped, time replaced) and
   `COPYFILE_SECURITY` copies `uchg` before the quarantine is set. The copy is `COPYFILE_DATA | COPYFILE_XATTR`, then the
   destination's quarantine, the source's ACL, and one `fsetattrlist` of mode, times, and flags from the source's
   `fstat` (keeping the copy's own `UF_COMPRESSED`: `fcopyfile` keeps a compressed source compressed on APFS/HFS+).
3. **exFAT and FAT refuse most flags and all compression** (probed: `UF_NODUMP`, `APPEND`, `OPAQUE`, `COMPRESSED`,
   `TRACKED`, `DATAVAULT` give `EINVAL`; `UF_IMMUTABLE` and `UF_HIDDEN` stick; `VOL_CAP_FMT_DECMPFS_COMPRESSION` is off), so
   a `.xip` (LZVN forks) or an archive with such flags fails there before any link. The destination reads the volume's
   capabilities once; files are written plain where it can't compress; flags the volume refuses (`EINVAL`, `ENOTSUP`)
   are dropped on a retry and the item counted.
4. **`publishUnwrapped` never unwraps on exFAT/FAT**: every item has a `._NAME` AppleDouble file (the kernel's
   provenance attribute alone makes one). Where the volume has no native extended attributes, `onlyItem` doesn't count
   `._NAME` beside `NAME` (probed: a rename carries the `._` file and the quarantine with it).
5. **No `EPERM` or `EXDEV`** in the fallback: `linkat` to a `uchg` file is `EPERM` on every volume (an ordering bug
   would turn into silent copies). `ENOTSUP`, `EOPNOTSUPP`, `EMLINK` only. (`_PC_LINK_MAX` is 1 on exFAT/FAT, 32767
   elsewhere, but the error already says it; not used.)
6. **A failed copy leaves a partial file** (`ENOSPC`): the name is removed on any failure. `fcopyfile` goes through `Sys`
   with a fault kind, so `ENOTSUP` for `linkat`/`symlinkat`/`mkfifoat` and a failed copy are tested in the fast set
   without images.
7. **The NativeAEA comparison**: `aa archive` hangs on a FIFO (the FIFO case comes from Disk's planner), and much
   differs on exFAT (modes all 0700, time granularity, `._` files, `.fseventsd`). Extract into a subdirectory, ignore
   `._*`, compare names, bytes, and extended attributes with `aa extract` onto the same volume.
8. **The app's alert**: a warning needs its own title (`FailureAlert.title` says "Unable to expand"), and an alert holds
   off auto-quit. A warning only for what the user should act on (items not quarantined, items the volume couldn't
   make); copies and dropped flags go to the log line.
9. **Counters on `Destination`** (shared with reopened ones, as the unquarantined count already is): the app reads them
   from its staging destination, `ExtractionReport` keeps this extraction's difference, and `ZipExtractor.extract` keeps
   its result type (nunzip opens its own `Destination`).
10. A 64 MB `MS-DOS` image is FAT16: `MS-DOS FAT32` (works at 64 MB).
11. `TestVolume`: explicit `remove()` with `defer`, detached before its temporary directory goes.
12. `EOPNOTSUPP` as well as `ENOTSUP` everywhere.

Also found: `UF_DATAVAULT` gives `EPERM` on APFS (needs an entitlement); left as it is (not a volume difference).

## 1. Hard links the volume refuses become copies (bug 1)

(As revised above: findings 1, 2, 5, 6.)

Today `Destination.makeHardLink` throws on any `linkat` error but `EEXIST`, and with `stopsOnFirstFailure` (NativeAEA's
and the app's default) the extraction stops: later links, symbolic links, and the deferred metadata never happen.

- In `makeHardLink(_:to:)` (Destination.swift ~763): on `ENOTSUP`, `EPERM` (some volumes' answer), `EXDEV`, or `EMLINK`
  (a file's link limit), copy the target instead: open it (`openat` from the root, `O_RDONLY | O_NOFOLLOW_ANY |
  O_RESOLVE_BENEATH`), create the new name exclusively (honoring `existingItems` as the link path does), and
  `fcopyfile(source, target, nil, COPYFILE_ALL)` (data, extended attributes (the quarantine with them), ACLs, mode,
  times; `decmpfs` files read through). Return a result that says "copied", not just `Bool`.
- `ExtractionReport.copiedHardLinks` (and the counter in the hard-link pass); the copy is still counted as an entry made.
- The pass runs after the writers and before the deferred pass (locking flags), so the target is complete and still
  writable-free to read; a copy made before the deferred pass gets the target's flags only if the archive lists them
  for the link's own entry (the deferred pass handles names, not inodes): check what the deferred pass does for a
  hard-linked file with `uchg`, and copy the flags with the rest if needed.
- Not `clonefile`: these volumes don't clone, and `fcopyfile` already clones where it can.

## 2. Items the volume refuses are counted and skipped, not failures

`symlinkat`, `mkfifoat`/`mknodat` returning `ENOTSUP` (FAT's FIFOs; symlinks on volumes without them): counted in a new
`ExtractionReport.unsupportedItems` (the extraction goes on), with the first such error kept for a message. Any other
error still fails as now. (A hard link that can't even be copied fails as now.)

## 3. Reporting (bug 2)

(Revised: findings 8 and 9. `Destination.shortfalls` (`VolumeShortfalls`: unquarantined items, hard links copied,
unsupported items, items without their flags), `ExtractionReport.shortfalls` for one extraction, `AEAStatistics` the
same; nunzip passes its own `Destination`; the app's outcome is `.expanded(URL, warning: String?)`. The original text
follows.)

- **NativeZip**: `ZipExtractor.extract(…)` returns a `ZipExtractionSummary` (`failures`, `unquarantinedItems`,
  `unsupportedItems`) instead of `[ZipExtractionFailure]`; the instance `extract(_:to:options:)`/`into:` return it too
  (`@discardableResult`). ZIP has no hard links, so no copies to count. Callers: `nunzip`, the app's `ZipAdapter`, the
  tests (about 8 sites).
- **NativeAEA**: `AEAStatistics` already has `unquarantinedItems`; add `copiedHardLinks` and `unsupportedItems` from the
  report (`Extraction.swift:276`).
- **CLIs**: `nunzip` and `nunarchiver` print one line to standard error when any count is non-zero ("3 items weren't
  quarantined: the volume doesn't keep extended attributes"; "2 hard links were made as copies: the volume has no hard
  links"; "1 FIFO wasn't made: the volume doesn't support it"); exit status unchanged.
- **The app**: after `opened.extract(into: staging, …)` in `Expander.expand`, read the staging destination's counts
  (`staging.unquarantinedItems` is shared with the reopened destinations the packages use; the other two come from the
  adapters' summaries), return them with the URL (`ExpansionOutcome.expanded(URL, notes: ExpansionNotes)`), and the
  feature adds one warning alert to the existing queue (`store.alerts`) when any is non-zero, naming the archive.
  TCA26 test for the feature with a fake expander.

## 4. The volume matrix (scenario 1)

A `DiskTestSupport` helper, `TestVolume` (`hdiutil create -fs … -size 64m`, attach `-nobrowse` at a temporary mount,
detach `-force` on deinit or `remove()`), for `ExFAT`, `MS-DOS` (FAT32), `HFS+`, and case-sensitive APFS.

- **Disk** (`VolumeMatrixTests`, bulk): a planned tree with a file and two more hard-linked names, a symbolic link, a
  FIFO, a file with an extended attribute, a quarantine on the destination, a locked file hard-linked; on each volume:
  the extraction succeeds; every name's bytes match; links are links on HFS+/APFS and copies (with the xattr and the
  quarantine) on exFAT/FAT; the FIFO is counted on FAT; the report's counts. One exFAT case in the fast set.
- **NativeAEA**: an `aa archive` of the same tree (built in the test, as the survey found `aa` does), extracted onto
  exFAT: succeeds, the counts in `AEAStatistics`, every item compared with `aa extract` onto APFS (names, bytes, links
  as copies the only difference).
- **NativeZip**: a zip with a symbolic link onto exFAT: succeeds, symlink made; the summary's counts.
- The rest of the survey's matrix (a full 16 MB APFS image for `ENOSPC`, case- and NFC/NFD-colliding names) is left for
  later: separate behaviors, recorded as open.

## 5. Bookkeeping

- `Open-Items-2026-11-25.md`: strike items 3–6, 16, 17, 22, 26 (done in its "Done" section, never struck); add these.
- HTTPBytes' HTTP2 target drops its unused `BytesMacros` dependency (`Package.swift:61–62`), so HTTPBytes doesn't build
  swift-syntax for nothing (survey, "Also found").

## Checks

Tests first fail on the images (break-test: the copy fallback disabled), then pass; no warnings anywhere; Nunarchiver
builds and its tests pass; Disk's benchmarks unchanged (the fallback is off the success path: hard-link rows on APFS
flat).
