# The survey's work: bugs, windows, `AsyncClient`, DEFLATE on several cores

Status: planned and reviewed 2026-12-29, and implemented the same day ("What was built", at the end); where "What the review changed" (at the end) differs from the sections, it holds. From `Survey-2026-12-29.md`. The user: "plan, review, and implement steps 1 to 4, as well as the shared UTF-16 name conversion, and the `unwrap list -j` without Foundation work. No archive creation or additional images yet. […] apply the multithreaded decoding to every
format where it improves things, and make sure the threading properly scales for the system's resources. Double check to ensure minimal memory usage while maintaining top performance."

## 1. Small fixes (no review needed: each is a local change with a test)

- **Tar and cpio paths**: `.` and empty components are dropped anywhere in a path and in hard links' targets (`TarWalker.normalized`, `CpioWalker`); `..` and absolute paths are refused as before. A path that is all dots is the root, as `./` is now. Differential: bsdtar's tree for the same archives.
- **ZIP behind other bytes**: `ArchiveFormat` asks `ZipArchive` for a file with no other format, whatever its name. Only then, so that nothing recognized today changes; the cost for a file that is no archive is the search for the end record (64 KB from the end).
- **`unwrap list -j`** on a kept `JSONTextWriter` and `UTCDateTime`, no Foundation date; same bytes as before on every archive in `TestData`. `UTCDateTime.description` writes digits.
- **UTF-16 to UTF-8** in one pass in Bytes, vectorized where it pays (ASCII, and runs of two and three bytes); 7z, TNEF, LHA, RAR 4, X.509 use it and lose their own. Lone surrogates as each does today.
- **`WinZipAES.verify`** derives the one block that has the check bytes.

## 2. Receive windows that follow the path

**Harness first.** `DelayRelay` takes a seed; `./choices` runs eight a row and prints the medians' median and the share of slow runs; nginx's own `http3_stream_buffer_size` beside 1 MB.

**The rule.** A stream's window begins at 256 KB (or `bodyBufferSize` if that's less) and only grows, up to `bodyBufferSize`:

- *Not* "the window went within two round trips", as Chromium's and curl's rules say: with a queue in the path the measured round trip grows with the window, so it always goes on to the limit, and that is the fault to be cured.
- But twice what the path holds: `2 × rate × least round trip`. The rate is what arrived over at least one least round trip, the largest of the last few; while the window is what limits, that doubles it each round trip, and once the path is, it stays.
- The least round trip: QUIC's `Recovery` has it. TCP: the time `connect` took, and `TCP_CONNECTION_INFO`'s where it's less.
- A reader that doesn't keep up grows nothing: the rate is of bytes consumed.
- The connection's window is no less than the largest stream's, and grows with it.

Pure and without a clock of its own: `ReceiveWindow` (Bytes: BytesQUIC and HTTP2 both reach it), given times, tested with numbers. Goals: poor path ≤ 210 ms beside a download over HTTP/2 and ≤ 171 over HTTP/3 (256 KB's); far path within 3% of 1 MB's download; loopback downloads within 1%; no more memory anywhere.

## 3. `AsyncClient`'s basics

- **`Response.url`** (after redirects), **`metrics`**: `TransferMetrics`, made from `TransferInfo`: name lookup, connect, TLS, first byte, total; bytes each way; version, address, whether the connection was reused or resumed, redirects. For streamed ones what's known at the head, and the rest at the end.
- **JSON** in a target of its own (`SwurlJSON`), as the command shouldn't link it: `response.decoded(as:)` for `@JSONRecord` types and for `Decodable`; request bodies of both. The error has the status and says when the content isn't JSON.
- **Progress**: `TransferProgress`, atomic counters that a caller polls (bytes sent and received, and what's expected), as Disk's `ExtractionProgress`. Nothing for who doesn't ask.
- Gates: a request allocates no more than before (`Benchmarks`' thresholds).

## 4. DEFLATE on several cores, wherever it helps

`ParallelInflater` decodes any DEFLATE stream on several threads (2.2 to 2.7 times as fast with 4 lanes), with only PNG as its user. Its interface (all input in memory, an exact size, a callback that blocks, Dispatch's threads) doesn't fit archives, whose decoding is tasks that hand blocks of a pool to a walker or a writer.

**4a. The engine.** `InflateWork` stays the one engine. What waits is separated from what it does: `next()` gives a job, or says to wait. `ParallelInflater` waits on the monitor as now; tasks suspend (a queue of continuations under the same lock), so nothing blocks the cooperative pool. Jobs are at most a piece long (about a millisecond).
New: a size that may be unknown (`nil`; a hint cuts windows); the end's position either way; CRC-32 in place of Adler-32 (per piece, on any lane, combined in order); input that's read (below).

**4b. `ParallelInflateSource`**, a `StreamingBlockSource` as `ParallelStreamSource` is, chosen by the same `make`: gzip, zlib, raw. Lanes are child tasks of `run()`. A mended piece is copied into the pool's blocks in order by one lane at a time, which may suspend for a buffer; the others go on until the slots are used up, which is the back pressure.

- *Members*: at a member's end its trailer is checked and the next header read; the engine starts again if at least as much input is left as makes it worthwhile, else one thread does the rest. (bgzip's 64 KB members, thus, go to one thread, as today.)
- *Anything wrong*: the stream is decoded again by one thread from its start, and what was given out is skipped. So blocks, errors, and their order are `StreamBlockSource`'s by construction, for at most twice the time, for damaged files only.
- *Streams not worth it*: other lanes start only after the first piece, and not if it was mostly stored blocks or expands more than about 50 times (those decode at memory's speed).
- *Input*: mapped where the stage maps it. NativeAEA's files are read: `ArchiveFileStage` maps where `mappingCanFault` is false (internal disks); else each slot reads its window into a buffer of its own, and on from there.

**4c. How many lanes.** The mending and the copying are in order, so more lanes than decoding takes longer than those are wasted CPU. Both are a core's work: their ratio holds on any Mac, and `SystemResources.decoders(decodingAt:consumedInOrderAt:)` is that rule already. The rate in order is measured here (1 to 8 lanes, six kinds of data), then: `min(that, decoders(decodingAt:into:), what the budget holds)`. Efficiency cores
count by their speed. Never a constant count.

**4d. ZIP.** Entries decode apart, one a worker, and that stays: it costs no extra CPU. Only an entry that alone would take longer than all of them together should, `size > total / workers`, goes through the source, with `ceil(size × workers / total)` lanes, at most 4c's. For extraction and verification alike, computed from the directory; so an archive of one entry gets all, one of ten alike none. The source is `make`'s, so big bzip2, xz, and Zstandard entries come
apart too. Not encrypted ones, nor those cut by a split set.

**4e. The rest.** `.gz`, `.tar.gz`, `.cpgz`, packages' payloads, `.deb`, `.rpm`: through `make`, nothing of their own. 7z's DEFLATE folders: through `Runs`, if its feed takes them. XAR members of some MB: measured, then decided. Not: Deflate64 (the engine has 32 KB of history), network streams, and AEA's, pbzx's, and `decmpfs`' blocks, which are apart already.

**4f. Memory.** Today `(lanes + 2) × (2 MB + notes)`, 15 MB with 4 lanes on Silesia, beside the source's pool. To be swept, on six kinds of data: output per slot (0.5 to 2 MB), slots (`lanes + 1`, `+ 2`), window output, and the pool's blocks (pieces wait in slots already, so fewer extra buffers). The least memory within 2% of the best time wins. It's charged to the caller's budget; buffers are made as
lanes start; released at the end.

**Goals** (this Mac): Silesia's `.tar.gz` `test` 0.22 → 0.10 s; one ZIP entry of 212 MB the same; a tree of small files no slower and at most 5% more CPU; many ZIP entries unchanged; peak memory at most 12 MB more than one thread's; PNG's rows and thresholds unchanged.

**Tests**: the engine's sweeps again with unknown sizes, with tasks, and with read input; every source test of `StreamBlockSource` for this source too (stop at every block, cancel, a consumer that's slow or leaves); members (empty, tiny, large, garbage and zeros after them, a wrong CRC or size in each); cuts at every byte of a small file, and damage, against `StreamBlockSource`'s blocks and errors; pools of the fewest buffers (no deadlock);
`SystemResources` of an M1, an M3 Ultra, an M5 Max, and one core: lanes and entries' shares by table. Bulk: every `.gz` of `TestData` against `gzip`'s output. Thread and address sanitizers.

## Order

1 and 2's harness at once, in copies of the tree; 4 in the tree; 2's rule after this review; 3 after 1. Then everything together: `Tools/check` on every package that's changed and its clients, `bulk-tests`, Unwrap's build, an independent review of 4's and 2's code, numbers in `RESULTS.md`.

## What the review changed

An independent review with probes (a simulator for the windows, lanes and damaged streams for DEFLATE).

**Windows.** With "the largest of the last few" samples, a lost packet over HTTP/2 looks like a fast path (what waited behind it comes at once), and the window goes to the limit after all. So: the median of the last four, and credit at a quarter of the window rather than half, which is what lets the median still see growth. Samples follow each other without gaps, and none spans a time when the reader held the transfer back. `connect`'s time isn't the server's behind a proxy: HTTP/2 measures with its own frames. No `TCP_CONNECTION_INFO` (smoothed, whole milliseconds, 0 for less). At least 1 ms. What holds a transfer back follows the stream's window. The connection's window stays `2 × (streams + 1) × bodyBufferSize`: with less, one paused body could stop the others. A new stream begins with what its connection has learnt. The latency goals were impossible (twice what the path holds is 35 ms more queue than 256 KB): within 40 ms of 256 KB's.

**DEFLATE.**
- *Decoding again after something went wrong* could have joined a wrong first half to a right second one, and ended well. What was handed out has a CRC-32, which the second pass must reproduce. It starts at the member that failed, not at the file's beginning, and goes on in the block that is half full.
- *Members*: "as much input is left as makes it worthwhile" is true at almost every member of a `bgzip` file, and starting costs what the rest of the file is long. Another member goes to several lanes only after one that had four pieces a lane; else one task does all the rest.
- *Errors*: a serial decoder hands out nothing of the megabyte that has the error in it, pieces do. The contract: the same bytes and the same `BytesError`; the block named is the one being filled.
- *Lanes*: the rates are this source's own (a lane that notes matches and puts them right does 0.8 GB/s, not 1.1; what's in order 3.2). Fewer than three lanes: one task (two save a quarter of the time for half as much CPU again).
- *Memory*: `make` cuts the callers' extra buffers (up to three a core) to two, as pieces wait in the engine's slots.
- *Stopping* isn't failing: the engine has three outcomes, and `stop()` ends it before the pool.
- *Read input* (external disks, network volumes, split sets) stays with one task: a piece can run on through many windows, and there the disk is often the limit.
- *ZIP*: the rule takes the machine, not the workers (one entry has one worker): `share = size × cores / bytes not yet begun`, in performance cores, read when the entry begins; one lane below 2.5. One budget for the archive. An entry's size counts for no more than 1,032 times what it takes in the archive. The stop at the first byte too many stays.
- Each of the other formats (7z's folders, XAR's members, entries read one at a time) gets a yes or a no with a number.

**`AsyncClient`.** JSON is parsed whatever the content type says, which is named only in the error. `Response.url` has no user or password, and keeps the fragment as curl does. Metrics of a body that's dropped: what is known until then.

## What was built

- **1.** As planned. The code reviewed found one more: asking whether a file ends with a ZIP opened it again, which waits for ever on a pipe whose writer has gone. A file without a size isn't asked.
- **2.** Not windows that grow. Those met every goal here and made bodies of 0.3 to 2 MB on a warm connection take 2 to 4 times as long, which no goal looked at. Now each stream begins with all of its window, and its server is told of less than was read once the rate has stood still: 1.5 times what the
  path holds, at least 256 KB (`ReceiveWindow`). Short bodies are as fast as before; a small answer beside a download takes a third to a half of the time. Several long bodies at once still queue the sum of theirs. Numbers: `swurl/RESULTS.md`.
- **3.** `TransferMetrics`, `TransferProgress`, `Response.url`; `SwurlJSON` reads and sends `@JSONRecord` and `Codable` types. `Encodable` types had no writer: `JSONTextEncoder` (BytesJSON), `JSONEncoder`'s text at a quarter of its instructions.
- **4.** ZIP (Deflate, bzip2, Zstandard, xz), 7z (Deflate and bzip2 folders, behind filters too), XAR, gzip and what's in it, Debian and RPM payloads: 2 to 6 times as fast for one large item, by what the others leave idle (`DecodingShares`). Read on one core as before: entries read by themselves (`cat`,
  previews), Deflate64, encrypted folders of 7z, Zstandard in one frame, files that are read rather than mapped. Numbers and memory: `BytesCompression/RESULTS.md`; a gzip stream costs 37 mallocs more, over the limits that were one task's (`NativeAEA/RESULTS.md`).
