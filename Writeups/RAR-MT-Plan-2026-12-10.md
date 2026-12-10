# Multithreaded RAR5 decoding: investigation and plan (2026-12-10)

M3 Ultra (24 performance + 8 efficiency cores), macOS 27.2.1, Swift 6.4.4 (Xcode 27.3).

## What exists

`RAR5Decoder` (BytesCompression) decodes one stream on one thread: a register loop (`decodeFast`) that Huffman-decodes
a symbol and applies it to the window at once, with unrar's write-out schedule. NativeRar runs one decoder per stream,
streams in parallel (one stream worker per performance core). So archives of many streams (sg2: 6,714) already use every
core, and **a single large stream uses one**: one big file, or any solid archive (one stream, however many files).

unrar 7.3 (`unpack50mt.cpp`) parallelizes within a stream: one thread finds blocks by their headers' sizes, workers
Huffman-decode two blocks each into items (literals ≤ 8, matches, repeats, filters), then one thread applies the items to
the window, fork-join per 4 MiB of input; a block over 128 KiB packed sends the rest of the file to one thread; a block
without tables reuses whatever tables its worker slot last held (a bug masked by encoders writing tables in every block).
unrar's multithreaded mode decodes crafted streams differently from `-mt1` (found during the decoder's review).

## Measurements

Block layout (`~/Scratch/rar-mt.noindex/probe`, `blockstats`): every block of every corpus stream carries its tables, and
none exceeds 128 KiB packed.

| Stream | Blocks | Packed/block | Unpacked/block |
|---|---|---|---|
| VTK (one solid stream, 1.78 GB) | 4,648 | 41 KB median | 383 KB |
| DEF CON flac (14 streams of ~27 MB) | 1,767 | 16 KB | 16 KB |
| sg2 (6,714 streams) | 4–5 per stream | 22 KB | 80–100 KB |
| rar7-md6g (zeros, 4.3 GB) | 69 | 2.7 KB | 66 MB |

The decoding split in two (`split`, a temporary probe in BytesCompression; CRC-32 matches the file's): **A**, each
block's symbols Huffman-decoded into literals and sequences (parallelizable per block); **B**, the sequences applied to
the window (serial). One core, load ~4:

| Stream | Whole decoder | A | B | Sequences | Literals |
|---|---|---|---|---|---|
| VTK | 0.88–1.0 s | 0.76 s | 0.56–0.6 s | 58.6 M | 17.6 M |
| DEF CON flac, one 29 MB file | — | 0.085 s | 0.003 s | 40 K | 28.9 M |

B is expensive for VTK because its matches reach 1–32 MB back into a 32 MB window: cache misses the fused loop hides
behind Huffman work. So VTK's ceiling is B: ~0.56 s against 0.88 s, 1.6×, and better if B prefetches match sources (the
sequences are known ahead; the fused loop can't). Literal-heavy streams scale with the helpers (B ~nothing).

~~**Conclusion: worth it** for single large streams: VTK-like solid archives ~1.6–2×, literal-heavy streams several ×.
Nothing for archives of many small streams; there it must cost nothing.~~ (The first conclusion; the decision below
replaces it.)

## Decision: not implemented (after the plan's review)

The plan's adversarial review and the measurements that followed cut the gain to where it doesn't pay for the design:

- **The ceiling is ~1.3×, not 1.6–2×.** B's 0.56–0.6 s included the CRC but not the copy to the caller, the per-symbol
  border logic, filters, or the error and table bookkeeping the exact design needs; against the fused decoder's
  0.86 s (`Verify-solid`) that leaves ~1.3× on VTK for ~55% more CPU (A + B = 1.36 s of work for 0.86 s).
- **It applies to few archives.** Groups can't cross files (NativeRar starts the next solid file after the previous
  is finished), so a solid archive of many files gains nothing without a new API queuing the next file's data; only one
  large compressed file does. DEF CON's dozens of streams already fill the cores; sg2's 6,714 do.
- **NativeRar is already faster than unrar's multithreading single-threaded per stream** (`Tools/compare-runs`, 3
  rounds, warm, load ~4–6):

  | Archive | unrar 7.30 `t -mt1` | unrar 7.30 `t` (all threads) | NativeRar |
  |---|---|---|---|
  | VTK (one 1.78 GB solid stream, CRC-32) | 1.94 s, 15.7 G instructions | 1.11 s, 17.6 G | 0.86 s, 8.9 G (`Verify-solid`) |
  | DEF CON 33 flac (40 entries, BLAKE2sp) | 2.44 s, 36.8 G | 0.62 s, 36.5 G | 0.42 s, 13.6 G (`nunarchive -t`) |

- **The design is large and risky**: new concurrency and unsafe code (slots, a process-wide thread pool, claiming), a
  second symbol loop that must match `decodeFast`/`decodeOne` bit for bit, and the review's exactness findings (every
  block boundary inside a group proven, errors proven against the real input end, block-level errors before the write
  border, literal runs' 16-byte stores against the window's history, the tables' copy taken when a group is entered,
  symbols that produce nothing still counted after a border write-out).

What the investigation did change:

- **A fused-decoder fix** the review confirmed: a two-literal pair entry whose second literal was where `decodeFast`
  stops put the border write-out a byte late (unrar decodes a literal a symbol). Past a solid file's size, the next file
  then started a byte off; with a sized file and a filter after, the output's length differed. `decodeFast` now decodes
  the first literal alone there (`RAR5CraftedTests.pairAtTheWriteBorder`, three offsets, unrar 7.3.2 `-mt1`'s outputs;
  it fails without the fix). Cost: +0.8% instructions on VTK, −2.3% on Braid, time unchanged.
- **Checksums**: CRC-32 costs 0.025 s for 1.7 GB; BLAKE2sp (Bytes' 4-lane NEON) 1.29 s, more than decoding VTK. unrar
  hashes BLAKE2sp's leaves on several threads. For one large BLAKE2sp-hashed file (`rar -htb`) the hash, not the
  decoder, is the serial path: overlapping it with decoding (hash chunk k while decoding chunk k+1), or splitting its
  eight leaves over two threads, is the multithreading that would pay. No corpus has such a file (DEF CON flac's 40 entries are 55 MB at
  most, decoded many at once), and none can be made here without `rar`: left for when one exists.
- The draft (`RAR5Parallel.swift`, the helpers' token decoder) and the split probe are in `~/Scratch/rar-mt.noindex`;
  nothing of them is in the package.

The plan as reviewed follows, for reference.

## Design

### Exactness: speculation accepted only when proven

Output must equal the single-threaded decoder's (and so unrar `-mt1`'s) on every input, crafted ones included.

- A block's start is speculated from the previous block's declared size. A helper decodes a **group**: one block with
  tables, plus any following blocks without tables (its tables apply to them), from a copy of its bytes plus the 64
  real bytes after it (zeros only past the end of the file's input, as the staging area's slack), so a last symbol that
  runs past the block's end reads what the single-threaded decoder would.
- Decoding stops exactly where the single-threaded loop's does: symbols until the reader is past the block's last bit
  (`blockUsedUp`), pairs split within the block's last 3 bytes, filters' fields read the same way, an invalid symbol or
  table recorded as an error at its place.
- The group records where its reader ended. The group is used only if it starts where the decoder's reader actually
  is: the previous group (or the decoder's own block) ended at the next byte-aligned header **and** that's the declared
  boundary. Otherwise every speculated group from there is discarded and the decoder goes on itself from the real
  position (the input is still in the ring). Groups starting with a block without tables are never handed out.

### The decoder's two paths, chosen per group

`RAR5Decoder` keeps its fused path. Parallel mode adds:

- **An input ring** (4 MiB): `decode` copies its input there (that's what it returns as consumed; the caller's span is
  only valid during the call), and walks block headers ahead to describe groups in **slots** (16–32: each a group's
  range in the ring and its token buffers).
- **Tokens** per slot: literals (bytes) and 8-byte sequences (literal run, kind and length, distance; a distance past
  2^32 an extra entry; runs past 2^16 split). Capacity for typical groups (e.g. 32 K sequences, 512 KB literals); a
  group that overflows stops and records where: the decoder decodes the rest of that block itself (it reads the
  block's tables again from the ring).
- **Claiming, per slot under a `Mutex`**: a helper takes an unclaimed slot and holds its lock while decoding it; the
  decoder, at each group boundary, locks the next slot: done → it applies the tokens; unclaimed → it claims it and decodes
  the group itself, fused (no tokens, no copy). So the decoder blocks only if a helper is mid-way through exactly the
  group it needs; with no helpers free it is the single-threaded decoder (an atomic and an uncontended lock per group
  of ~2 blocks).
- **Applying tokens (B)**: a loop like `decodeFast` reading sequences instead of bits: literal runs copied (16-byte
  moves), repeats and the last length resolved, matches through the same `copy`/history code; every write-border,
  window-end, and filter-queue rule of the fused path, per symbol (a literal run split where the border falls); output
  full mid-group resumes there. Prefetching match sources a few sequences ahead: measured, kept if it pays.
- **Helpers**: a pool of long-lived threads (Dispatch work items parked on semaphores) the client makes once and
  shares between decoders: a woken helper takes a decoder that has unclaimed slots, decodes groups until none are
  left, parks. The decoder signals parked helpers when it posts groups. No allocation per group or per call;
  wakes are per burst of groups, not per block (a wake costs 0.1–0.7 ms here). A decoder can't be reset or freed
  while a helper holds a reference to its shared state (the helper holds it strongly; the decoder waits for its slots'
  locks before reusing them).

### Refinements while the review ran

- **No ring: each slot owns its group's input.** `decode` walks headers in its input and copies each group's bytes (plus
  up to 64 following bytes) into the next free slot; that's what it returns as consumed. The slots, in order, *are* the
  stream: when the decoder decodes a slot itself (unclaimed, overflowed, or after a speculation failed), it feeds the
  slots' bytes, in order, to its own fused path, which then reads headers wherever its reader really is.
- **A group is one block with tables plus every block without tables after it**, never cut before a block without
  tables; a group over 128 KiB packed, or one starting without tables (a solid file's first block reusing the last
  file's), is decoded by the decoder itself. After a speculation fails, the rest of the file is decoded by the decoder
  itself (valid streams never get there).
- **A group that overflows its tokens is decoded by the decoder itself, whole**, rather than resumed mid-block.
- **Tables after tokens**: helpers' tables aren't the decoder's. After applying a slot, the decoder keeps a copy of
  that slot's last tables' bytes (≤ 2 KB) and the distance count they were read with, and rebuilds its own tables from
  them only if a later block without tables is decoded by the fused path.
- **Errors in tokens are pseudo-symbols** at the exact place (a sequence entry, or a block record for header and table
  errors), thrown when the apply loop reaches them, after the same border checks a symbol gets.

### API

- BytesCompression: `RAR5Decoder` gains `helpers: RAR5HelperPool?` (set before `start`); `RAR5HelperPool(threads:)`
  public. Without a pool, nothing changes.
- NativeRar: a pool per extraction (threads = performance cores − 1); a stream gets helpers when it's large (packed ≥ 8
  MiB) and few streams are left to decode (helpers take cores the stream workers aren't using: a shared count of busy
  cores, so helpers never oversubscribe). The decoder's memory budget counts the ring and slots (~12–20 MiB).

### Validation

- Differential: every RAR5 sample and corpus stream decoded with 0, 1, 3 helpers and with tiny groups/slots (forcing
  every path: overflow, discarded speculation, decoder-claimed groups) gives the single-threaded output byte for byte.
- `RAR5CraftedTests` under parallel mode, plus new crafted streams: a last symbol running past its block's end (the
  speculation discarded), blocks without tables, a full filter queue inside a helper's group, output a byte at a time.
- Benchmarks (≤ 5 s each): VTK, DEF CON flac (one file), zeros with 0 and 3 helpers; allocations per call bounded and
  none per group; `Tools/loops`/`calls` on the apply loop; then NativeRar's and `nunarchive`'s times against unrar's
  multithreaded mode, cold and warm.
