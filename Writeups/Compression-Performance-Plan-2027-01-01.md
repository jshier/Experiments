# Compression performance: the plan (2027-01-01)

Asked for: beat xaea on Xcode's `.aea`; the losses to libdeflate and 7-Zip; whatever else makes it faster with the same results and no more waste; tuned for the hardware it runs on; and, apart, whether other hardware of the
M3 Ultra helps (answered: `Other-Hardware-2027-01-01.md`). Measurements: M3 Ultra (24P+8E, 256 GB), macOS 27.3.1, Xcode 27.3 RC's `.aea` (2.17 GB, 167,552 entries, 9.7 GB), archives in the page cache, in turns; scratch and drivers in
`~/Scratch/performance-0101.noindex`.

**Done, 2027-01-01** (not committed): `Performance-Summary-2027-01-01.md` has the results, what was tried, and what's left. Left of this plan: part F on a Mac with ten cores.

## What was found

| | wall | user | system | peak |
|---|--:|--:|--:|--:|
| `unwrap` 1.6.0, as people use it (the archive is quarantined) | 8.5–9.1 s | 76 s | 33–35 s | 1.24 GB |
| the same without the quarantine mark, which xaea doesn't write | 7.7 s | 76 s | 28 s | 1.24 GB |
| xaea 0.3.2, LZBITMAP; by LZ4 the same | 6.4 s | 79 s | 24 s | 4.9 GB |

1. **Dates aren't the difference.** Xcode's `.aea` has none (`NativeAEA/FORMAT.md`), so neither tool sets any.
2. **The file system is the limit, not the cores.** For 4.4 of 6.3 s five lanes work and three quarters of the cores wait; then for 1.7 s all cores decode and compress large files, and the lanes wait. xaea has the same shape.
3. **64,000 files were stored compressed without saving a block.** APFS keeps an extended attribute of up to 128 bytes in its tree; a longer one takes 4 KiB, as much as a plain file of up to 4 KiB. We compressed those as `aa` does: two system calls a
   file more, for nothing. Stored by what saves a block: 7.74 → 6.38 s, −3.5 s of system time, the same space.
4. **Overlapping the two halves**: writers that hand small finished files over and go on, instead of waiting for a lane: 6.4 → 5.9–6.1 s, with up to 420 MB waiting. With the quarantine mark 9.1 → 7.6 (3) → 7.0 s (3 and 4).
5. **Then the lanes are busy from the first moment to the last**, and the same calls replayed without any decoding (`replay.c`) take 4.9–5.6 s. That's the floor. What doesn't lower it: processes instead of threads, other orders, more or fewer
   lanes, folders made beforehand (−0.1 to −0.2 s), quality of service, the resource fork by another path, `XATTR_CREATE`, other call orders.

Prices, in microseconds of wall time a file with five lanes: created empty 10, plain up to 4 KiB 18, inline attribute 29, fork of 40 KB 40, the quarantine mark 3.

## A. Stored compressed where it saves a block (Disk)

`StoragePolicy` gets a rule by blocks, used for what an archive asks for (`forArchivedType`) and for a codec the user chooses (`compressing`): a file of up to 4 KiB is inline only if the attribute is 128 bytes at most, else plain; a larger one of one chunk
inline up to the kernel's limit of 3,802 bytes; a fork only if it takes fewer 4 KiB blocks than the file. `aa`'s own rules stay (`appleArchive`), for the tests that compare stored bytes with `aa`. `xip --expand`'s rules don't change: LZVN forks over 16 KiB only.
Contents, names, modes, and attributes are the same; what differs from `aa` is which small files carry `UF_COMPRESSED`.

## B. Finished files wait, writers don't (Disk)

(Changed on 2027-01-01 before it was built: blocks and published files instead of the prototype's batches.)

- **A writer owns a block** (2 MiB) and appends each small file it has prepared: a record with the file's item, its path, and its stored bytes. When the source has returned without an error, the writer **publishes** the record, and goes on with the next job.
  It never waits for the file to be made, and never holds a finished file back: so `PreparedOffers`, `PreparedBatch`, and "make them before anything that may wait" go away.
- **Lanes take records one at a time**, from the oldest block that has any, after the jobs somebody waits for (large files, pieces, `run`). A record costs a lane one lock, no wake-up: batches of 16 were there to save wake-ups of waiting writers.
- **A lane is started for records** when none runs, or when more than twice as many records wait as lanes run; for jobs as now.
- **A block is used again** from its start when everything in it is made; a full one is given up by its writer, and goes to the free list when its last record is made. New blocks are made up to the limit: a 64th of the memory, at most 1 GiB and at least one block
  a writer and two more. Past it a writer waits for a free block. It can't wait for ever: with fewer open blocks than blocks, one is given up or free, and lanes wait for nothing but the file system.
- **The first files of an extraction** are made by their writer, as now.
- Every record's state is finished by the lane that made it; after a stop, lanes take the records and skip the work; the passes begin when the last record is made; nothing is published after that.
- Allocations: two a block, none a file. Fewer than today's (an arena, a batch, and an array of items a writer).

## C. Options

- **Dates** (the user's offer): `ExtractionSettings`… `setsTimes`, on by default; `--no-dates` and a switch in the app's settings. Files then have the time they were extracted. To be measured on archives that have dates (`.xip`, ZIP, tar); if it gives nothing, it's reported rather than added.
- **LZ4 on disk** (`decmpfs` types 15 and 16, macOS 27): faster where the cores are the limit, about a fifth larger. A choice beside LZBITMAP, LZFSE, and zlib, never the default: an older macOS can't read such files on an external disk.

## D. Codecs (three agents, each in a copy of the packages)

DEFLATE against libdeflate; Brotli 5 (size and speed); LZMA decoding, LZBITMAP encoding, and the decoders of Apple's formats. Merged one at a time, each with its tests, gates, and thresholds.

## E. The other losses in `Unwrap/COMPARISONS.md`

`xz -9` in blocks of 192 MiB (the memory allowed: 2 GiB, 8 blocks at once of 10), one `.lz4` file (1.07), a sparse tar against 7-Zip (it writes the holes), and archives of a few KB (5 ms against 2: starting up).

## F. Tuning across Macs

The lanes, the bytes that may wait, the decode window, and the decoders beside the writers, for machines described as 8P+2E, 4P+4E, and this one; instructions, and wall time with that many decoders and writers.

## G. Everybody who writes (asked for on 2027-01-01, during the work)

- **Every archive format, and writing in general**: what A and B bring holds for each format by Disk; check each one's source and driver for what still makes it wait (small files that aren't prepared, decoders sized for writers that waited, windows, files gathered before they're written), and the synchronous `FileWriter` and the other writing API. Measured per format before and after.
- **Disk's tests reviewed**: what's tied to an approach or a rule that may change (numbers of batches, sizes of arenas, who waits) is said as what a user of the library sees; what users do and nothing covers gets a test.
- **Disk's benchmarks**: rows that show this kind of problem: many small files before large ones, with a source that costs CPU; cores busy and lanes busy over a run; by machine (serial, 8P+2E, this one).

## H. Everything else where we're behind (asked for on 2027-01-01, for after the archives)

From `Comparisons-Plan-2026-12-30.md` and each project's `RESULTS.md`, one agent an area, two or three at a time, each in a copy:

1. **Crypto**: X25519's shared secret (1.10 of AWS-LC's time), RSA signing (1.01 to 1.04), XXH64 of 64 bytes (1.03), whatever else `CryptoComparison/RESULTS.md` lists.
2. **Base64 and JSON**: Base64 encoding (1.08 to 1.48) and lines of 76 (1.15); JSON's `find` (1.07 to 1.34 of simdjson's), shuffled names into types (1.15), writing `canada` (1.28 of glaze's), the visitor.
3. **Launching**: 5 ms for our smallest archives against 2 to 3 for C tools, 8 against `ping`'s 6: the runtime, the argument parser, dyld, what's done before `main`.
4. **Allocators**: mimalloc, jemalloc, and the system's own settings under Swift programs: speed, memory, several cores; what a shipped tool could use.
5. **Networking**: HTTP/2 receiving (1.05 to 1.25 of cursed-http's), HTTP/1.1 sending against URLSession, `swurl` into a pipe, WebSocket over TLS at 16 bytes, small messages; `swerf` and `swing`.
6. **Images**, if `ImageComparison/RESULTS.md` has losses left.

Then one summary: what got faster, what was tried, what's left.

## Done when

Xcode's `.aea` under xaea's time on this Mac with and without the quarantine mark, trees equal item by item to 1.6.0's (contents and every attribute but the stored form), no more blocks used, peak memory under 2.5 GB, every threshold met without raising one, and the
numbers in `NativeAEA/RESULTS.md`, `Disk/RESULTS.md`, `BytesCompression/RESULTS.md`, and `Unwrap/COMPARISONS.md`.
