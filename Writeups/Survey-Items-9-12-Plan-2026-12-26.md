# Plan: survey items 9 to 12 (2026-12-26)

Evidence: `~/Scratch/survey-1226.noindex/{perf-net,perf-archives,ergonomics}/REPORT.md`. Machine: M1 Max (8P+2E, 64 GB), macOS 27.3.1, Swift 6.4.4. Each item has a gate: what doesn't gain what's written there isn't kept.

## 9. `-Z` over HTTP/2: fewer wake-ups for many small responses (swurl, BytesSockets)

Today `ParallelClient.gather(on:)` waits only for bodies whose rest is known to be 8 KB or more. 10,000 responses of 13 bytes, 50 at once, cost 8,326 `kevent`, 8,326 `recvfrom`, 8,275 `sendto`; HTTP/3 needs about 440 of each. A plain 30 µs sleep gave
31 to 40% fewer cycles and no more wall time, but holds up every connection.

- The low-water mark that's there already (`NOTE_LOWAT`, `burstTime`), for one connection at a time, with a second `ReceiveBatching` for small responses on it: `ReceiveBatching(smallest:largest:longestWait:)` gets its `smallest` as a parameter (now a constant).
  Small: from 64 bytes, at most 16 KB, 100 µs at most. Its rate rule stays: what comes in half of the longest wait, at the rate things come at. A slow or distant server never reaches the smallest mark, so nothing waits there.
- What's sure to come: open streams that have sent their whole request, times the mean bytes a finished response took on this connection (all bytes received by the connection, over responses finished, both since the last time it was idle), **halved**: never the last of them, so a server
  that answers in order, or holds one back, isn't waited for.
- Only with 8 or more streams open whose request is out, no body going out, no pacing, no 100-continue expected, nothing waiting to be sent, nothing in TLS's buffer. A known large body goes first by today's rule. HTTP/1.1 and HTTP/3 unchanged.
- An expired wait halves the limit and skips the next, as today. **Expired waits in a row (3) turn it off** for the connection for 20 ms.
- Risk: `kevent`'s timer may come late (coalescing): measure how late 100 µs is; if over 200 µs, the longest wait is set from that.

Gate, against today's build in turns: 10,000 × 13 B with 50 at once and 5,000 × 13 B with 16 at least 20% fewer cycles, no more wall time (over 2%); 1, 2, 4 and 8 at once, 2 KB, 10 KB, 1 MB bodies, HTTP/1.1 and HTTP/3 no worse than noise; a server that answers after 0, 0.2, 1 and 20 ms
no more wall time.
Tests: `ReceiveBatching` with a small `smallest`; `-Z` against a server that holds back the last response, answers one by one, closes with GOAWAY in the middle of a wait.

## 10. Certificate chains already accepted (swurl, BytesTLS)

A chain is verified again for each full handshake: 26% of a new connection's instructions, 12% of its cycles.

- `CertificateVerifier.verify` gets a form that returns until when the acceptance holds: the least `notAfter` and the greatest `notBefore` over every certificate of the path found, the trusted one included. `verify(chain:host:unixTime:)` stays as it is.
- `AcceptedChains` (SwurlCore, internal), owned by `TrustedRoots` with its verifier and thrown away with it, so roots and lists can't differ; a final class with a `ThreadLock`, shared by `SharedTrust`'s threads. At most 8 entries, the oldest replaced; an entry is the chain's bytes (all certificates, in order),
  the host's bytes, and the interval. A hit needs the same bytes, the same host, and the time inside the interval. Full bytes are compared, no hash.
- **Never remembered:** a refusal; what macOS judged (`SystemTrust`); anything with revocation lists; `--insecure`. Never skipped: `CertificateVerify`'s signature by the leaf's key (TLS's own, each handshake), `--cert-status`, and `--pinnedpubkey`.
- An entry also lapses 5 minutes after it was verified (a clock set back, a long-lived client).
- Memory: 8 chains of at most 64 KB; a longer one isn't remembered.

Gate: at least 15% fewer instructions a new connection without tickets; the first connection within 0.5% of today.
Tests: hit and miss by each part of the key (one byte of any certificate, order, a certificate more, host, options' roots, time before and after); a refused chain is refused again; pins and status still checked on a hit; two threads at once.

## 11. Extended attributes set by the writer (Disk, NativeZip, NativeAEA)

Files with attributes are finished in a pass after the writers that opens each again: `openat`, `fstat`, `fsetxattr`…, `fsetattrlist`, `close`. That's 24 to 40% of the time for archives that have them. "P4 respecified" (`Malloc-Syscall-Plan-2026-12-11.md`) is the start of this.

- `Planner.file(…, extendedAttributes: RawSpan)` and `hiddenFile(…)`: a blob known when the file is planned. Copied into storage that doesn't move (chunks of 64 KB the context owns, freed with it; no allocation a file), and the job, `PreparedFiles.Item` and `ParkedJob` carry its pointer and count.
- The writer sets them in `WriterCore.finish` on the descriptor it made the file with: after the data and the quarantine, before the one `fsetattrlist` (the mode, times and locking flags stay last). No identity to record or check: the file was never let go.
- **The pass stays** for what isn't known then or can't be done there; the planner decides, callers don't: a blob with `com.apple.ResourceFork` (it decompresses a file, and counts change), one over 64 KB, an ACL as well, large and streamed files, a hard-link target with locking flags, attributes by path.
- Failure stays as it is: a file whose attributes can't be set is kept with its data, mode and times, and the entry's failure recorded once (thrown with `stopsOnFirstFailure`).
- Clients: NativeZip (AppleDoubles are read before planning), NativeAEA's entries (where the blobs come before the data; tar's and cpio's), XAR, StuffIt, LHA. Each gives the blob with the file where it has it.

Gate: `Extended attributes: 2,000 files x 3` 6,000 system calls fewer (`openat`, `fstat`, `close` a file), no malloc more on any row, other rows' instructions within 0.5%; `unwrap extract` of an SDK ZIP by `ditto`, `.tar.gz` and `.aar` at least 10% less wall time, and no more for one without attributes.
Tests: item by item the same tree as before the change (every kind of blob, compressed and not, prepared in batches and alone, replaced by a later entry, hidden, deferred and queued again, read-only modes, locking flags, quarantine); `SyscallFaults` failing `fsetxattr` and `fsetattrlist`; the clients' whole suites.

## 12. One step to a mutable raw span (Bytes, everywhere)

304 places make `var span = x.mutableSpan` and then `var bytes = MutableRawSpan(mutating: &span)`.

- Bytes gets `mutableBytes: MutableRawSpan` on `Array<UInt8>`, `ContiguousArray<UInt8>`, `ArraySlice<UInt8>` and `InlineArray<_, UInt8>` (and on `InlineArray` of ByteN's elements where those are used), `@export(implementation)`, one `_overrideLifetime` with its reason.
- The writing initializer the survey proposed (`Key32 { … }`) and `SecretBytes(byteCount:writing:)`: only if a caller gets simpler; not part of the gate.
- Adoption by a script that changes only the exact two-line pattern where the first variable isn't used again; tests and benchmarks, then clients, then Bytes' own sources. The hot code of BytesCrypto and BytesCompression: only where `codegen-gates` and instruction counts are the same.

Gate: `codegen-gates` and `ct-gates` pass, allocations thresholds unchanged, crypto rows' instructions within 0.2%.

## Order

9, 10 and 11 touch different packages (swurl and BytesSockets/BytesTLS; Disk and the archive packages) and are built side by side. 12 touches everything and comes last. Then the whole suites, thresholds, `RESULTS.md`s, `LESSONS.md`, SwiftFormat.

## After the review (2026-12-26): these replace what's above where they differ

All findings accepted. Baseline first: copies of today's `swurl` and `unwrap`.

**9.** (1) Decided once a turn, just before `queue.wait`, for connections that received something in it, when the replacement requests are out; `begin()` leaves a small wait alone; `mark()` is called once a receive. (5) The connection records which `ReceiveBatching` set the mark; `burstTime`, `didWait`, `smallest`
come from that one. (6) The first build prints marks and expiries: whole wait or half, rounding or not, are chosen from that; an expiry halves the limit, but not below two mean responses; the skipped receive after an expiry doesn't break a row of expiries. (7) The wall-time gate runs on a loaded machine too.

**10.** (2) The verifier and its `AcceptedChains` leave the lock as one pair, and lookups and stores go through that pair only: an entry can't outlive or change its roots. Test: two option sets on two threads. (11) The five minutes come from a clock that runs during sleep (`CLOCK_MONOTONIC_RAW`), and the certificates' interval from
wall time. (12) A leaf that's in the store has its own interval. (13) What gains is full handshakes after the first: no tickets, `--no-sessionid`, `--cert-status`.

**11.** (3) Apple Archives hold `DAT` before `XAT`: a small whole file with blobs is held (its contents retained, as `pending`) and planned in `endEntry`. If its buffers can't be held safely, `.aar` leaves the gate. cpio's `._NAME`s come by path: they stay in the pass. (4) **An attribute that can't be set never removes the file**: it's
made, with mode, times and flags (which today's pass leaves out: a change, on purpose), its state is `made`, and the entry's failure is recorded once; `stopsOnFirstFailure` stops as today. Tested for prepared files and alone. (8) Gate: **8,000** system calls fewer on the 2,000 × 3 row. (9) `attachments: true` with a blob always defers, and the
planner then copies the blob to its arena, so `addAccessControlList` works as before. (14) A file its writer finished has no identity for a later attachment by path, as files without attributes today. (15) `com.apple.decmpfs` in a blob is passed over, always: it replaced a compressed file's contents (there before this).
With it: `FileOutput.isSkipped`, so that a source stops decoding a file that Disk skips (NativeRar's only known issue, `abandonedStream`).

**12.** (10) Three `_overrideLifetime`s (cut both spans' dependences, tie the result to `&self`), `@inline(__always)`: without it the array's stayed a call. The exact pattern is at 253 places.

## Outcome (2026-12-26)

All four are done; numbers in `swurl/RESULTS.md`, `Disk/RESULTS.md`, and `Bytes/Benchmarks/RESULTS.md`.

- **9**: CPU −36% at 50 small responses at once, −28% at 16; wall time no worse.
- **10**: 500 full handshakes −25% instructions. The first connection costs 0.6% more, not the 0.5% allowed: 16 KB more of program at launch.
- **11**: 8,000 system calls fewer, as asked; `unwrap` −21% on a `ditto` ZIP, −18% on `.tar.gz`, and −8% on `.aar`, short of its 10%.
- **12**: 282 places. The same machine code but for 29 functions, none of them hot.
