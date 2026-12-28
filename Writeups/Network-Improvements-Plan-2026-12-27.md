# Plan: the network survey's items, in its order (2026-12-27)

What: `Network-Survey-2026-12-27.md`, groups 1 to 3, with what was left of 2026-12-26. Not P3 (its gain is for servers on the same Mac only; "when somebody needs it"), nor the 16 KB hash table.
Base: commit 5d5003c. Prototypes and evidence: `~/Scratch/survey-1227.noindex/{core,io,shape,layout}/REPORT.md`, `patches/`.

## 0. Checking fast (item 24 first)

Threshold checks run 2,122 rows of which 254 have thresholds, and Bytes' 17 test bundles run one after another. `Tools/check [--quick] [--no-bench] PACKAGE…`:

- builds tests once a package (`-j` by cores), warnings are failures;
- runs a package's test bundles side by side (`swiftpm-testing-helper`, as many at a time as fits the performance cores), a table of seconds and failures, whole output kept in a file for each;
- `codegen-gates` for packages with a `codegen-gates.tsv`, beside the tests (they count nothing that load changes);
- then thresholds, alone: only rows with a threshold file (a filter made from the files' names); `--quick` leaves them out;
- exit 1 if anything failed, with the failing test's text. Clients of a changed package are named by the caller.

**Who runs what, when.** While working: the suite touched (`--filter`), and the one benchmark row or probe that shows the change. At a merge: `Tools/check --quick` on the packages merged and their clients. At the end of each phase: `Tools/check` with thresholds, nothing else running.
Judged by instructions, mallocs, system calls, and footprint, which load doesn't change. **Times once, at the end, on a quiet machine, all comparisons in one batch** (HTTPComparison, WebSocketComparison, WebTransportComparison: 30 minutes together).

**New rows before the change they judge** (baseline from the base commit): streams taking turns (2, 10, 100) for HTTP/2 and HTTP/3; a read with one whole WebSocket message; an exchange with 12 KB heads. **A footprint gate**: `swurl/Benchmarks`' new program
`Footprint`, from the review's probe: KB a connection (idle, after small messages, after 1 MB) for each kind at 300 connections, against a file of limits; lowered with every item below.

## 1. Lanes

Lanes P and C each have a clone (`~/Scratch/net-work.noindex/LANE`) and their own files; finished items come back as patches onto the live tree, one at a time, after `check`. Lane S is the live tree, the coordinator's.

| | Lane P: HTTPBytes, BytesCompression | Lane C: Bytes | Lane S: swurl (merges) |
|---|---|---|---|
| Phase 1 | rows; P1; P2; M5a; M4; `PeerStream`'s packing | M1; M2a (the sealer); M3a (lending in `DatagramBatch`); `SocketAddress`; M8 | `Tools/check`; `Deadline`; `Footprint`; B1–B5 |
| Phase 2 | M6a (coder lent); D2; E1 (`HTTPURL`, `append`) | M7, in three parts | M2b, M3b, M5b; then M6b, M9 |
| Phase 3 | 17 (decoders' shell) | 18 (extraction types), 16, 19, 21 | D1, E1–E3, 25 |

At most two lanes besides the coordinator, `-j 4` each.

## 2. The items


**E4, `Deadline`.** `Deadline(after:from:)` with 0 is now, not never. `Deadline.in(_: Duration)`; `Deadline.passed`. curl's rule ("0 is none") moves to one place in swurl, where options become deadlines: every one of its callers is looked at by hand and listed in the change. `SocketAddress`: `Hashable`,
`CustomStringConvertible`. Failures and `HTTPURL` print (without passwords).

**B1.** `HandshakeAbort` holds a set of descriptors (attempts race), given each as it's opened, taken back before it's closed (a number reused must never be shut down). `openWebTransport` and `connectHTTP3` use it as TCP does. Test: a silent UDP socket; the socket's end awaited with the hook, no time.
**B2.** `Client.setupDeadline` at both waits. **B3.** `passTime` in `ProxyTunnel.readFrames`, at most every 5 s. **B4.** What's owed is sent when a read finds a stream's end, and before `next` returns with nothing left to read. Test: scripted server sees the acknowledgement with no further call. **B5.** the two lines, and
`swift build --sanitize=thread` with the WebTransport and WebSocket suites run under it once.

**P1.** Search from the slot after the last, wrapping; HTTP/3 keeps its last-slot test first. Gate: exchanges not over today's instructions + 0.5%. **P2.** `.needsMore` inline for nothing left and no frame begun.

**M1.** `ByteBuffer` storage of 256 KB and more from `mmap`, its size rounded to pages, freed by `munmap`; the storage's own count says which it was. Darwin only (glibc maps large blocks itself). Codecs, NativeAEA and Disk use `ByteBuffer`: their rows decide the threshold. Buffers that are freed and made again in a loop would fault every page:
find them with a count of `mmap`s in the thresholds' `.syscalls`.
**M2.** a: the sealer's two buffers at first use. b: `encrypted`, `outgoing`, `received` lent. **`SpareBuffers`** (Bytes): a process-wide list behind a `Mutex`, by size class, a few of each, more are freed. Taken when a socket is ready, given back when empty at the end of the turn; a buffer with bytes in it stays. An upload keeps its own.
**M3.** The same for a batch's memory. **M4.** `release(at:)` trims sections and outputs over 4 KB and trailing slots past 8; QPACK's encoder table when SETTINGS allow one, the decoder's at the first insertion, `encoderInstructions` at first use, static entries once.
**M5.** a: the two arrays at first use. b: peers in chunks of 64 that never move. **M6.** The coders lent by the loop where neither side keeps its context; a connection in the middle of a fragmented compressed message holds a decoder until its last fragment.
**M7.** Handshake-only state (TLS: `handshake` but for what tickets and key updates need, `handshakeOpener`, `earlyProtection`, `records12` for 1.3; QUIC: the first two packet spaces, `remembered`) in a heap block, erased then freed when the handshake is confirmed. SecretScan, ct-gates, and the QUIC simulation must pass. The riskiest item: last in its lane, and
dropped if hot rows cost over 0.5%.
**M8.** as measured; compile-time checks of the four strides. **M9.** `maximumTotalByteCount` for a loop, by default a sixteenth of memory (`SystemResources`): counts what peers have queued and partly received. Over it, reading pauses for peers with output queued; a message that would cross it while partly received closes that peer with 1013. A test with many slow readers.

**D1.** `giveSegment`, `isLastPiece`, `hasMore`, `HTTP3Error.code`; `HTTP3Tunnel.waitForAnswer` follows the rule. **D2.** `IdleFrameAllowance`; one `DecodedField`. **E1–E3** as in `shape/REPORT.md` (E1, E2, E3, E4, E6), siblings' names made alike in one change with their callers.
**16, 17, 18, 19, 21, 25** as in the reports of the 26th. 18's proof is `Tools/bulk-tests`; 17's, instruction counts of small chunks.

## 3. Reviews

This plan, before the start. Then M1 with `SpareBuffers`, M7, and B1 with M9 (memory, secrets, concurrency) by a reader who didn't write them, while the next item is being made. The rest goes by its tests.

## 4. Time

| | Minutes |
|---|--:|
| Plan, its review, `Tools/check` | 40 |
| Phase 1 (three lanes) | 80 |
| Phase 2 (three lanes) | 105 |
| Phase 3 (three lanes) | 90 |
| Reviews' fixes | 35 |
| Full checks, quiet comparisons, records, format | 60 |
| **Together** | **410 (about 7 hours)** |

A lane that's done takes the next item of the slowest one.

## 5. What the review changed (these win over the text above)

Each was read from the code or probed by the reviewer.

- **B1.** `SO_NOSIGPIPE` on QUIC's sockets: `sendmsg_x` on one that was shut down raises SIGPIPE (probed). A descriptor is registered right after its non-blocking `connect` returns: before that `shutdown` does nothing. A TCP attempt shut down while connecting shows no error in
  `SO_ERROR`, so both races look at `abort.isAborted` after every `poll` and before every attempt. With an abort there's always the race's path, also for one address. Owners are moved out under the lock and released after it (their `deinit` takes the descriptor back); `shutdown` stays under it. Looking up a name can't be cancelled: say so.
- **M1.** Above 256 KB, not at it: `Client.largeBufferByteCount` and the loop's buffer are 256 KB. The capacity asked for stays apart from the rounded size; `MAP_FAILED` traps; the `mmap` path isn't inlinable. The loop keeps `held` and a fragmented message's buffer as it keeps `spare`; uploads' batches of 528 KB are kept for the upload. Judged by swurl's, the
  loop's, and SocketStream's rows with **page reclaims and cycles** too (`time -l`), since instructions don't show faults. `Tools/linux swift Bytes test`.
- **M2.** `encrypted` and `outgoing` first, `received` on its own after. The take is inside `seal`, `open`, and every receive, never at their callers: sizes doubled from 0 stay 0, and a receive into no room reads as the end. `errno` is kept over a give. Tests from empty buffers: KeyUpdate, a TLS proxy, HTTP/2, a deferred handshake.
- **`SpareBuffers`** has an owner (a loop, a poller's thread, a `Client`) and no lock; nothing process-wide. Bounded; buffers that are cleared for their secrets are never in it. M3's lending is asked for (`swerf` keeps its slots filled).
- **M6.** Coders are kept by window, level, and limit; each direction decides for itself; a decoder is reset when a message starts; `remove(_:)` gives a held one back; an adopted client in the middle of a message keeps its own.
- **M7.** (a) `remembered`, freed when established; (b) TLS's handshake block, over at the end of `advance()` (TCP has no confirmation) and of `advance12()`; (c) QUIC's packet spaces: contents behind an optional box, `isDiscarded` and the deadlines inline, the array's places as they are. Each measured, each droppable. What's still read afterwards: the review's two tables, in lane C's brief.
- **M9.** One budget, shared by the loops given it (`WebSocketBudget`), an explicit option; by default a sixteenth of `hw.memsize`, one for the process. Over it, the peer that holds the most is ended (`.tooSlow` for queued output, 1013 for a partial message); messages up to 64 KB always pass; a partial message has a time limit; capacity counts, not bytes.
- **E4.** 0 meant "never" on purpose in five places (`TransferCourse.swift:41`; `connectTimeout` in `Client.swift:774`, `WebSocketConnecting.swift:110`, `WebTransportConnecting.swift:35`, `WebTransportClient.swift:180`): each says so itself. Overflow stays "never". B2's waits get `setupDeadline`, or they'd end at once.
- **Checks.** A merge runs the changed package's threshold rows too, not only tests. New rows get threshold files with them. Limits of 0.5% only on rows of 1 M instructions and more. BytesCrypto's changes run both portable suites.
