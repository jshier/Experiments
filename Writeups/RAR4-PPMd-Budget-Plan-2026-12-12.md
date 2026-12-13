# RAR 1.5–4.x PPMd budget in extraction: plan (2026-12-12)

This closes the follow-up "A PPMd model that starts mid-stream, in extraction" in `RAR4-Plan-2026-12-12.md`. It is a
plan for review: nothing is implemented yet. The earlier writer-path proposal is in `~/Scratch/rar4.noindex/proposals/`.

## The gap

Extraction budgets each stream's decoder memory from `decoderMemory`, in stream order: the window, the decoder's
overhead, and the PPMd model that the stream's first block asks for (`ArchiveStorage.ppmdModel`, peeked from the first
two packed bytes). Every `RAR4Decoder` is still made with `maximumPPMdMemory = 257 MiB`. So a stream whose first file
starts with LZ, or with a small model, and later resets PPMd with a larger one (mid-file, or in a later solid file)
makes up to 257 MiB its share never paid for, once per stream worker and once per writer.

Verification already closes this. A batch decodes under its share's limit, and a stream past it is verified again
alone with the full limit after the others (`RarVerifier`, `Worker.retry`).

## What must hold

- `decoderMemory` holds in extraction for every stream, the switching ones included, with today's exception: a single
  share larger than the whole budget is granted alone (`AsyncOrderedByteBudget`/`AsyncByteBudget`: "one needing more
  than all of it is decoded alone"). The invariant tests check is `largestHeld ≤ max(decoderMemory, the largest
  single share)`.
- No deadlock.
- Legitimate archives extract byte-identically, with the same summary, warnings, and progress totals.
- The common path doesn't regress: S3 and howfar extraction instructions, mallocs, and peak memory.

## Design

### 1. BytesCompression: a per-stream PPMd limit in `reset`

- The new form is `RAR4Decoder.reset(for:solid:decodedSize:maximumPPMdMemory:)`, with
  `maximumPPMdMemory: Int? = nil`.
  - `nil` means the init's `maximumPPMdMemory`, which stays as the ceiling. A value is clamped to that ceiling, and a
    negative one is a `precondition`, as the shared decoder shape does at init.
  - It takes effect only when a stream starts (`solid == false`, or a decoder with no stream yet). A solid file
    continues its stream's limit: the limit is per-stream, as the shared shape says. `reset()` repeats the last.
- It is stored as `var ppmdLimit` and read only in `startPPMdBlock`'s existing `guard memory <= …` before the model
  is allocated. Changing it never rebuilds the decoder or its window, which removes the writer proposal's rebuilds.
- A retained model larger than the new stream's limit is freed at that `reset` (`ppm.model = nil`). A model is kept
  between streams (`resize` only grows it), so without this a decoder could hold more than the new share across
  files. This costs nothing for retained models within the limit.
- `limitExceeded` stays the error, before any allocation, as now.
- Optional: `public private(set) var requestedPPMdMemory` (the size the refused block asked for), so a retry could
  budget exactly that. Not needed for correctness; see the risks.
- Tests (BytesCompression):
  - The limit changes between streams on one decoder with no new window: an allocation count, or `allocatedWindow`
    unchanged.
  - A solid continuation keeps the stream's limit.
  - A retained model larger than a later stream's limit is freed.
  - `limitExceeded` comes at exactly the block that asks for more.
- DocC and `- Throws:` are updated. The decoder is in the catalog.

NativeRar's `DataReader.limitPPMd(to:)` then sets a stored limit that its next `start(…, continuing: false)` passes to
`reset`. `dropRAR4()` goes away. Verification's batches keep their behaviour and lose their decoder rebuild per batch.

### 2. Writer-decoded files (single-file streams): retry in place

This is the earlier proposal (`ContentSource.writeDecoded`) on the new reset parameter.

- The limit is the peeked model; the writer's share from `state.windows` (`AsyncByteBudget`) is the window part plus
  that model, as now.
- On `limitExceeded` while the limit is below 257 MiB:
  1. Release the share.
  2. `acquire(bytes: window part + 257 MiB)`.
  3. Start the file again with the full limit.
  4. Decode and drop the bytes already written (`written`, counted at each `Self.write`).
  5. Continue.
  If the same data decodes shorter the second time, that's an `invalidValue` failure. Decoding is deterministic, so
  this shouldn't happen.
- The checksum keeps running across the retry. It covers the first pass's written prefix plus the rest, which is
  exactly what was written. The overrun is still `reader.overrun` at the end.
- Why no wait cycle: `AsyncByteBudget` is FIFO, and its holders are only writers decoding whole files. Those never
  wait on anything but the file system lanes, which don't wait on budgets, so every holder releases. The retrying
  writer holds nothing while it waits. A single share larger than the capacity is granted alone, as today.
- The 34 S3 files whose peek is 0 but that hit PPMd, all with `written == 0` at the retry: to explain them, the first
  implementation step logs, for each one, the first packed byte and the decoder's output offset when it throws.
  - If the first byte's top bit is clear (an LZ block) and the PPMd reset comes at a small offset, they're real early
  switches. WinRAR's text-mode heuristics choose PPMd per block.
  - If instead the top bit is set without `0x20`, the peek reads the wrong bytes (for example an offset or encryption
  case) and gets fixed.
  - The peek can't see further cheaply. An LZ block has no length framing: finding the next block means decoding the
  LZ symbols, which is the decode itself.
  - If they're real switches, the retry costs re-decoding at most one write buffer's prefix per such file (34 of
  3,922), plus a 257 MiB share for one file at a time per writer. With a 1 GiB budget that allows 3 such retries in
  flight, and retries are rare.
  - Measure it. If the instruction cost stays above noise after item 1, use the optional `requestedPPMdMemory`: retry
  with exactly the model asked for (25 MiB for S3), which removes the serialization.

### 3. Stream workers: a deferred second pass, no waiting mid-stream

Waiting mid-stream deadlocks: a worker that gives up its share and waits keeps its stream unfinished, and the writers
of the stream's files wait on its chunks. So the worker never waits for a larger share. It defers the rest of the
stream to a pass after the workers.

**First pass (stream worker, `StreamWorkers.decode`):**
- The reader starts each stream with the limit it budgeted: the peeked model for RAR 1.5–4.x streams, which
  `table.window` already contains.
- On `limitExceeded` while the limit is below 257 MiB, at file `k` of the table: `table.defer(from: k)` instead of
  `streamFailed`. It records `deferredFrom = k` and fails chunks from the current one on with a deferral (a new
  `StreamTable` state, not a `RarError` case).
- Then the normal exit: `budget.release(table.window)`, `pool.finish(segment)`. Nothing waits, and tickets go on in
  order as for any stream that ends early.

**First pass (writers):** a writer of file `≥ k` sees the deferral (`streamFailure` returns it) and calls Disk's new
`output.deferFile()` before throwing. Disk then:
- removes whatever part of the file was written (the existing failed-file cleanup: close, `unlinkat`);
- records no failure, counts nothing in progress or the report, and releases the contents (`release(_:)` exactly once,
  as now);
- keeps the job's planner slot and claim, and appends the job (its tag) to the context's deferred list instead of
  freeing them.

Files before `k` are written and checked normally.

**Second pass (planner side, inside the `Extraction.run` plan closure):**
1. After `withBackgroundWork` returns, the first pass is over: planning has ended and every stream worker has
   finished.
2. NativeRar waits until every file of every deferred table has been released by its writer (`StreamTable` counts
   `liveFiles`; add a waitable "all released", resumed by `releaseAll`). Then every deferred job is in Disk's list.
3. If no table deferred, nothing more happens. This is the common path: one check of an empty list.
4. Otherwise, NativeRar builds one `StreamTable` per deferred stream, with these differences:
   - It has the stream's files from `k` on, plus a `skipFiles` prefix: the files before `k`, which the worker decodes
     and drains without chunks, as `readEntry` reads past them.
   - Its window is the window part + overhead + 257 MiB.
   - It gets a new `AsyncSegmentBufferPool` and a new `AsyncOrderedByteBudget(capacity: decoderMemory)`.
5. `StreamWorkers.run` runs over these tables with the same code; the reader's limit is 257 MiB for them.
6. NativeRar calls the new Disk `planner.requeueDeferred { tag in contents }`. It re-queues each deferred job under
   its existing slot and claim, with new contents (`.streamed(newTable, file)`), in archive order.
7. The writers write them as any queued file, and the plan closure returns. Disk's after-writer passes (links,
   metadata, directory times) then run once, after the deferred files: directory times and modes come out right, and
   the deferred files' metadata is applied as for any file (planned with the job).

**Why there is no cycle:**
- First pass: unchanged from today's proven order, except that deferral is one more way for a stream to end early,
  which already releases in order.
- Step 2's wait: the planner waits for writers to release deferred jobs. Writers don't wait on the planner (the queue
  is filled, and the planner pushing is the only producer). A deferred file's writer fails at once on a deferred
  chunk. The other files' writers wait only on chunks from workers that are all finished, so every chunk is
  published or failed. So every queued job reaches `release`.
- Second pass: it's the first pass's structure on its own budget and pool, with no other holders. Its writers are the
  same writers, now otherwise idle except for files the planner queues after the deferred ones, of which there are
  none because planning has ended.
- A second-pass stream can't defer again: its limit is the maximum (257 MiB ≥ any `(MaxMB + 1)` MiB), so
  `limitExceeded` there is a real failure.

**Totals, progress, the summary:**
- `ExpectedWork` is counted once at planning, from the headers, and nothing is added for the second pass.
- A deferred first attempt adds no entries or bytes "done", and the second attempt adds them once.
- Bytes progress written by the first attempt before deferral: Disk's per-writer counters add a file's bytes at its
  finish (`addFile` at the end). The implementation confirms that no partial byte count is added during
  `FileOutput.write`, or subtracts it on deferral.
- The summary gets the second pass's failures, not the deferral.

**Duplicates and overwrite:** the job keeps its claim, so the second attempt isn't a duplicate under any
`DuplicatePolicy`. `existingItems` (overwrite) applies once, at the first attempt's create. The partial file removed
is the extraction's own, so the second create sees no item. The implementation checks the `keepLast` path, where a
later duplicate waits on an earlier file under way.

**Why not a second `Extraction.run` into the same destination:**
- The first run's after-writer passes would already have set directory times and modes.
- Staging and the top-level move (`Destination`) would need splitting.
- Claims wouldn't carry over, so duplicates would be judged wrongly.

One run with a re-queue keeps all of Disk's ordering.

**Cancellation:**
- In the first pass: as today.
- Between the passes: the wait in step 2 honours cancellation. Writers skip queued jobs on cancellation and still
  release them, so the wait ends.
- In the second pass: `StreamWorkers.run`'s `onCancel` closes the new pool and budget, and tables fail
  `.cancelled`. Writers of re-queued jobs fail `.cancelled`, and Disk's normal cancellation applies (the file being
  written is removed, `Destination.discard()` for staging).
- `requeueDeferred` throws if the extraction is stopping, so `stopsOnFirstFailure` stops before the second pass.

**Errors in the second pass:**
- A decoding error at or after `k` is that file's error; later files get `precedingFailure`, as in the first pass.
- An error before `k` (in the drained prefix, which decoded the first time) can only come from a non-deterministic
  input change. It fails file `k` with the error and the rest with `precedingFailure`.
- A deferral marker never reaches the summary. If one is left unprocessed (cancellation), Disk reports the job as
  cancelled.

### Disk API (public: NativeRar is another package)

- `FileOutput.deferFile()`: marks the job deferred. The writer's failure path then removes the partial file and
  parks the job instead of recording a failure.
- `Planner.requeueDeferred(_ contents: (_ tag: Int) -> Contents?) async throws(DiskError)`: re-queues the parked jobs
  in archive order with new contents. `nil` means drop as failed, which needs a failure value: the closure returns
  `EntryError` instead.
- The parked list lives in `ExtractionContext`, under a `Mutex`.
- Disk's own tests:
  - A deferred job leaves no file, no failure, and no progress.
  - A requeued job writes once, with its metadata and claim.
  - Cancellation with parked jobs.
  - `keepLast` duplicates around a deferred job.

## Files

- BytesCompression:
  - `RAR4Decoder.swift`: reset parameter, stored limit, freeing a retained model.
  - `RAR4Decoder+PPMd.swift`: the guard reads the stored limit.
  - The DocC catalog entry.
  - `Tests/…/RAR4PPMdTests.swift`.
- Disk:
  - `Extraction.swift`: the context's parked list.
  - `Writer.swift`: the failure path for a deferred job.
  - `Files.swift`/`FileWriter.swift`: `FileOutput.deferFile`.
  - `Planner.swift`: `requeueDeferred`, keeping the slot and claim.
  - `Progress.swift`: confirm counting.
  - Disk tests.
- NativeRar:
  - `DataReader.swift`: the limit passed to reset; `dropRAR4` removed.
  - `Streams.swift`: deferral state, `skipFiles`, waitable "all released".
  - `Extraction.swift`: `StreamWorkers.decode` defers; the second-pass tables; doc of `budgetsPeekedModel`.
  - `ContentSource.swift`: writer retry; `streamFailure` returns the deferral and calls `deferFile`.
  - `Planning.swift`: second pass in the plan closure; verification's `limitPPMd` on the new reset.
  - `README.md`, `RESULTS.md`; `Writeups/RAR4-Plan-2026-12-12.md` follow-up closed.

## Tests

**Crafted archives (NativeRar tests, RAR 1.5–4.x headers from `RAR4HeaderTests`' builders):**
- **Mid-solid-stream switch:** file 1 is LZ-only, so the peek gives 0. Solid file 2 starts with a PPMd reset block
  whose model is larger than budgeted: a real sample's PPMd-first packed data copied verbatim (junrar's
  `ppm/legit-maxmb63.rar`, 64 MiB). A PPMd block is byte-aligned at its start, and its matches are relative to its
  own output. Files 3–4 continue the stream. This exercises the stream workers' deferral (`k` = 2, with file 1
  written in the first pass) and the drained prefix in the second.
- **Mid-file switch:** one file whose packed data is an LZ block ending with the new-tables symbol, the bits aligned
  to a byte (unrar's `ReadTables30`), then the same sample's PPMd block.
  - This needs a minimal RAR 2.9 LZ block writer: tables plus literals plus symbol 256. I haven't found one in
    BytesCompression's tests. NativeRar's `RarBuilder.writeTables` is RAR5's table format; a RAR 2.9 one is about
    80 lines.
  - Through writers (`writerDecodedLimit = .max`), this exercises the retry with `written > 0` (an LZ prefix larger
    than one write buffer); through stream workers, the deferral mid-file (`k` = the file, partly written, then
    removed and rewritten).
- **Budgets 1 MiB and 1 GiB:** each archive is extracted and verified, and compared byte for byte with
  `TestData/rar-references/unrar x` output (and `unrar t` exit 0). Also checked:
  - `largestDecoderMemory ≤ max(budget, window + overhead + 257 MiB)`;
  - no failures, deferrals never in the summary;
  - progress: entries and bytes finished equal the expected ones exactly.
- **Break once:** with the deferral turned off, the 1 MiB case must exceed the bound or fail.
- **Cancellation during the second pass:** a `beforeWrite` hook on a re-queued entry cancels the task. Expect
  `.cancelled`, no partial files, and `stopsOnFirstFailure` respected. Also cancellation while the planner waits for
  deferred releases (a hook in the wait, the existing `package` test-hook pattern), with no real-time waits.
- **Error in the second pass:**
  - Corrupt the PPMd bytes after the reset so the full-limit decode fails. Expect `decoding` for the file and
    `precedingFailure` for the later ones, the same in verify and extract.
  - A CRC mismatch on a re-queued file is reported once.
- **Duplicates:** the crafted stream's deferred file name repeated by a later entry, under `keepFirst`, `keepLast` and
  `fail`.
- Existing suites (fast, bulk, NativeArchives) unchanged.

## Measurements

- Release `unwrap -d` with `Tools/compare-runs --rounds 5`: old against new on S3 and howfar extraction (plus
  `unwrap -t` for verification's lost per-batch rebuild). Instructions, cycles, peak memory.
- Mallocs: `Tools/runtime-count` on `malloc` for S3, or the NativeRar extraction benchmarks' malloc rows if they
  cover RAR4 streams.
- The 34 S3 files: count retries and their prefix bytes, before and after `requestedPPMdMemory` if it's needed.
- The common path's added work is:
  - one limit store per stream start;
  - one comparison when a PPMd block resets;
  - one empty-list check after the first pass.

  Expect no change above noise. Record in `NativeRar/RESULTS.md`.

## Risks

- **Disk's re-queue is the largest change.** Keeping a job's slot and claim alive past its writer touches the
  planner's slot reuse ("doesn't reuse the slot until its index is released"). A parked job must not be counted
  released, and its path storage must stay valid. The adversarial review should look hardest here.
- **Partial-file removal must not race a hard link to it.** A file planned `hardLinked` has links made after the
  writers, so they are made from the second attempt's file. Check that the first attempt's hidden-name handling for
  linked duplicates doesn't run on deferral.
- **Two passes double a deferred stream's decode time.** This only happens on archives that switch to PPMd past their
  peek, which are rare in practice. The 34 S3 retries suggest WinRAR does switch early inside some files.
- **257 MiB shares serialize the second pass** (3 at a time in a 1 GiB budget). `requestedPPMdMemory` would size them
  exactly, but then a later, larger reset in the same stream needs a third pass: allow at most one extra pass at the
  full limit.
- **The drained prefix can be long** (a large solid stream deferred late). That's correct but slow, and bounded by
  one more decode of the stream.
- `budgetsPeekedModel = false` (tests) defers every PPMd stream, so the second pass gets full coverage in tests.

## Decisions after review (2026-12-12)

The review's findings, all accepted, and what each became. They override the sections above. The review's simpler
first resort also comes first: round 1 implements it, and round 2 implements the deferral (Disk parking, findings 1–8)
for when it can't take the memory.

**Round 1: a non-waiting take first.** BytesAsync's `AsyncOrderedByteBudget.tryAcquire(bytes:)` takes bytes at once
if they're free outside ticket order, and otherwise returns `false`.
- It never suspends, so it adds no wait to any cycle.
- On `limitExceeded`, the stream worker takes the extra (`requestedPPMdMemory` beyond its share), raises its
  decoder's limit to it, and decodes the stream again from its start. It discards and compares the output it had
  already delivered.
- At the stream's end it releases its share plus the extra.
- When the take fails, the stream's remaining files fail with `limitExceeded` until round 2's deferral.

**Findings:**

1. **High: `keepLast` and parked jobs.** Round 2 adds a `parked` state to Disk's `JobStates`.
   - Parking moves `started` → `parked` and wakes the jobs waiting `after` it with `.unmade`. `supersede` succeeds on
     `parked`.
   - The planner records displaced sequences and their hide numbers.
   - `requeueDeferred` handles three cases:
     - a parked job displaced without a hide is dropped, counted as a superseded skip is (Writer.swift 813–814);
     - one displaced with a hide is written straight to its `hN`;
     - the rest are written at their own path.
   - Tests: `writers = 1`; a hard link to a deferred file that a later entry duplicates.
2. **High: pinned chunks in pass 2.** Before pass 2's workers start, every pass-2 file that isn't re-queued is
   released (`releaseAll`). Those are old versions, `keepFirst` drops, superseded files, planning failures, and
   whatever is left when `requeueDeferred` throws. Pass 2 runs under `withBackgroundWork`, whose `stoppingWith` closes
   the pool and budget and fails the tables, as pass 1 does (Planning.swift 74–89).
3. **High: steps 5 and 6 run concurrently.** `withBackgroundWork { StreamWorkers.run(pass2) } _: { try await
   planner.requeueDeferred … }`. Run one after the other, a stream longer than its reservation would block in
   `pool.acquire` with no writer.
4. **Medium: deferral keeps the files before `k`.** Deferral copies the existing error path (Extraction.swift
   552–590): mark the table deferred from file `k`, publish the current chunk, then `fail(from: chunk + 1)`. Writers
   check the stream's state before writing a buffer.
   - A deferral from `reader.drain()` of file `k-1`'s overrun defers `k-1` too.
   - Tested.
5. **Medium: one pool.** Pass 2 reuses pass 1's `AsyncSegmentBufferPool`, with spare segments for the retry tables,
   so chunk memory isn't doubled. The alternative was a BytesAsync call that frees a pool's free buffers.
6. **Medium: progress.** `FileOutput.write` adds bytes on every write in streaming mode (Writer.swift 273). On
   deferral, Disk subtracts `bytesWritten` when `mode == .streaming`, and counts displaced parked jobs as done exactly
   once. The report's counters are unaffected (Writer.swift 876).
7. **Medium: pass 2's share.** It's `ExtractionLayout.window` over the whole stream, prefix included, less the peeked
   model, plus 257 MiB, as verification computes it (Planning.swift 453). `probe.held` reads pass 2's budget too.
8. **Low: parking state.** There's no planner slot to keep: `JobQueue` frees its ring slot and path bytes at `pop`.
   - Parking copies the path bytes, the aside path included.
   - `requeueDeferred` rejects pieces.
   - Directory descriptors stay open until `run` ends.
   - Re-queueing clears `after`, `asidePath` and `hide`.
   - Jobs re-queue in push order (a counter), not completion order.
9. **Low: `reset()` keeps the limit.** `reset()` passes the stored limit, not the ceiling. A kept model larger than
   the new limit is freed at reset, because `resize` only grows. (Round 1.)
10. **Low: the writer retry.** Known-size writer-decoded files are at most 8 MiB and fill before their first write, so
    `written` is 0 for them: the 34 S3 files hit the retry structurally. Only unknown sizes, or tests raising
    `writerDecodedLimit`, reach the drop path.
    - The running CRC covers exactly what was written.
    - The re-decoded prefix is also compared with a CRC snapshot taken at `written`.
    - The `defer` releases the share held at exit, the new one after a retry. (Round 1.)
11. **Low: the deferral API.** No `deferFile()` flag beside a thrown error, which can disagree with it: deferral is a
    dedicated `EntryError` case that the source throws. (Round 2.)

## Round 2 as built (2026-12-13)

Findings 1–8 and 11, as implemented, and the round 1 code review's fixes.

- **Deferral is `DiskError.deferred`**, which the source throws as `.disk(.deferred)`. Finding 11 named an `EntryError`
  case, but `EntryError` is switched exhaustively in about 15 places in the clients (NativeArchives, nunzip,
  NativeAEA, Native7z…). `DiskError` already holds the extraction's control cases (`stopped`, `cancelled`), and no
  client switches over it exhaustively. A thrown error, so no flag can disagree with it.
- **Disk.**
  - Parking: the writer removes the file as for a failure, takes streamed bytes back out of the progress, copies the
    job's fields and its own path's bytes (`ParkedJob`, with `order`: a push counter), and lists it in the context,
    then `JobStates.park` (`parked`; waiters resume `.unmade`). The job's state isn't finished, and its contents are
    released.
  - `supersede` handles a queued job as before. `supersedeParked` (parked → superseded) handles a parked one: the
    later entry inherits nothing to set aside, because the parked file set its own earlier item aside before its
    source wrote. `displace` records `displaced[sequence] = hide` for files it couldn't supersede while queued.
  - `Planner.deferredTags()` takes the parked jobs in push order. It drops those displaced without a hide, counted
    done as a superseded skip is, and returns the rest's tags.
  - `requeueDeferred(_:)` checks for a stop before each job, then pushes it with new contents, without `after`,
    `asidePath` or `hide`. A job displaced with a hide goes straight to its `hN` (its state finished, so the passes
    after the writers find nothing to set aside); any other goes back under its sequence (parked → queued).
  - Parked jobs left once the writers are done (never queued again) fail with `deferred`, unless the extraction
    stopped.
  - Pieces never park: only `writeFile` parks.
- **NativeRar.**
  - `StreamTable.deferStream(from:)` (first-pass RAR 1.5–4.x tables, `deferrable`), on `limitExceeded` that `raise`
    couldn't take and that asks for at most the largest model. It's called on the read path and on the drain path
    (deferring `k-1`). It's followed by the existing publish of the current chunk and `fail(from: chunk + 1)`.
  - Writers check `isDeferred` before writing a chunk, after a failed or passed one, and before finishing, then throw
    `.disk(.deferred)`.
  - `secondPass`, after the first `withBackgroundWork`:
    1. Wait for each deferred table's files to be released (`waitUntilReleased`).
    2. Call `deferredTags()`.
    3. Build a table per deferred stream with all of its files, on the pool's spare segment (`pending.count` + the
       stream's number; the pool has a spare per RAR 1.5–4.x stream), from the same ordered budget (tickets after
       pass 1's, so `probe.held` sees pass 2). Its share is the whole stream's `window` less the peeked model plus 257
       MiB, and its limit is the largest model, so it never defers.
    4. Release every file of those tables that isn't re-queued: written in pass 1, dropped, or failed.
    5. Run `withBackgroundWork { StreamWorkers.run } stoppingWith: { close the pool and budget, fail the tables } _: {
       requeueDeferred }`, and release the files not handed out if it throws.
- **Round 1 review.**
  - `raise` takes `min(max(requested, 2 × held), 257 MiB)`, falling back to what was asked for, and sets the limit to
    what it took.
  - The writer retry waits for the same doubled model.
  - Replayed bytes count apart (`ExtractionProbe.replayedBytes`).
  - `ppmdLimit` is `package`, and the docs put it in code voice.
  - Catalog's doc names the new `reset`.
  - `StreamTable.init` has no defaults.
  - Replay moving `ReadAhead` back is noted as performance only.
