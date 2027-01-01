# Every comparison, again and fair: the plan

2026-12-30, on the M3 Ultra (24P+8E, 256 GB). Asked for: a complete run of all comparisons of Bytes and the tools against everybody else's, with what's missing installed and all
data updated; comparisons that are fair both ways, so that later work can rely on them; and then improvements wherever ours loses. Unwrap 1.6.0 is validated first and not released.

HTTPComparison, JSONComparison, ImageComparison, WebSocketComparison, and WebTransportComparison have no result from this Mac. swurl's newest here are of 2026-12-23, the crypto rows' of 2026-12-05 to 21,
the archive tools' of 2026-12-22.

Three read-only audits of the harnesses came before this plan, and a review after it, whose corrections are in it.

## Rules for every comparison

1. **The same work, or it says so in the row's name.** Where one side checks more, converts more, or keeps what another copies, the like-for-like row is the headline and the other is labelled.
2. **Results are compared before anything is timed**, and a difference is an error, not a note.
3. **Libraries built for this CPU** (`native`), assertions off, each with its own recommended switches; ours as shipped, for the oldest CPU it runs on, which each table says. Command-line rivals are Homebrew's, as people have them, with their versions recorded.
4. **One thread against one thread, all cores against all cores.** A row that sets our 32 cores against one thread says so, and a one-thread row stands beside it. "One thread" is only said where CPU time is at most 1.1 of wall time; else "one decoder, one writer", with the ratio. (`unwrap` has no switch for one thread: planning, decoding, checksums, and writing are tasks of their own.)
5. **In turns**, the order rotated each round; best or median of the same number of rounds for everybody. A difference within the spread is a tie. Nothing is compared with a time of another day: across dates only instructions, allocations, and one core's cycles; a time only old against new in turn.
6. **The strongest rival is there.** "Fastest" is only claimed against those measured, by name.
7. **A missing rival stops the run**, instead of leaving out its rows.
8. Machine line, load, versions, and date head each result (`Tools/machine --line`). Timed only when nothing else runs.

## 1. Tools and data

- Homebrew: `rust`, `go`, `zig`, `libspng`, `imagemagick`, `vips`, `ffmpeg`, `unxip`, `plzip`, `aws-lc`, `zlib-ng`; into the `Brewfile`. From source where Homebrew has none, or named as missing in the table: `rapidgzip`, `lbzip2`, `ripunzip`, `xaea`.
- `Tools/test-data fetch` for everything: this Mac's sets were older than their generators (`swift-crypto` 5.2.0 for 5.4.0, whose P-384 is up to 13 times faster, so today's run would have shown wins that aren't).
- New references: AWS-LC and OpenSSL for crypto, simdutf for Base64, liblz4, zlib-ng.

## 2. The harnesses, by what could change a conclusion

| | Where | Wrong | To whom | Fix |
|---|---|---|---|---|
| A1 | `compare-cli` tar rows | only macOS's bsdtar 3.5.3, the slowest | others | add GNU tar and Homebrew's bsdtar; ratio against the best |
| A2 | tar.gz, bz2, xz, lz | no parallel or fast decompressors | others | `xz -dc` (five blocks, all cores by default), `7zz` (two cores for bzip2), `libdeflate-gunzip`, `plzip`, `rapidgzip`, `lbzip2` before a tar; a section of single files without tar. (`pigz` and `pbzip2` don't decompress such files in parallel) |
| A3 | Xcode rows | `unxip` and `xaea` missing | others | add them, with what they leave out (checks, dates) |
| A4 | one-thread rows | several tasks, and passes run beside (no `--pass-width 1`); most sections have none | others | the option, a row in every section, called "one decoder, one writer" with CPU over wall |
| A5 | old against new | installed helper stripped, build product not | ours | time the exported archive's helper |
| A6 | ZIP, cpgz, tar.lzma/lz4/lzfse/Z, XAR | rivals missing | others | bsdtar, 7zz, unar, ripunzip; the usual tool for each codec |
| A7 | all of it | no output is compared | both | `Tools/tree-manifest` once per section, untimed |
| A8 | memory | resident peak has the mapped archive | ours | footprint only |
| A9 | regressions | flag hides 10% in short rows | both | 20 runs under 0.5 s; medians and least too |
| N1 | TLS and QUIC rows | ours chooses AES-128-GCM, brew's curl, wget, and rustls AES-256-GCM (the client's first choice decides); key exchange differs too | others | pinned in nginx (`Ciphersuites`, `ssl_ecdh_curve`), one row as shipped, and each connection's suite, curve, and resumption in nginx's log |
| N2 | swurl's libraries | Rust left out silently without cargo | others | an error |
| N3 | new connections | the documented command runs them only for HTTP/1 and without Rust; over HTTP/2 and 3 hyper and h3 may resume where ours can't, over HTTP/1 ours skips checking a chain it knows | both | all run; resumption off, or a row of its own; the skipped check named |
| N4 | blocking clients "100 at a time" | as many as there are cores | all | threads of their own |
| N5 | rows where nginx or the generator is the limit | measure the server | all | marked; judged by CPU; 8 and 16 workers tried |
| N6 | library rows | one client after the other | both | `turns`, order rotated |
| N7 | swerf | iperf3 always first; each its own server | both | rotated; both servers for both clients |
| N8 | HTTP/3 on loopback | our datagrams of 9 KB | others | a row at 1,452 bytes |
| N9 | WebSocket server sends of 16 KB and more, in memory | tokio-websockets queues a reference, ours copies | ours | `sendInPlace` beside it |
| L1 | HTTP and JSON's C and C++ | `-mcpu=apple-m1` | others, slightly | `native` |
| L2 | JSON `find`, `document` | the others convert values too | others | headline `walk`; the label |
| L3 | JSON Lines | simdjson's second thread is off (needs `-pthread`), though the results say it's on | others | rows with and without; the text corrected |
| L4 | JSON | sums aren't compared | both | compare, exit 1 |
| L5 | PNG | one round for the slow, several for the fast | others | at least 5 each; encoders in turn |
| L6 | HPACK and QPACK encoding | ours starts from identified names | others | headline "from text" |
| L7 | AES-CTR | CommonCrypto makes its key each time, and its reset does nothing for CTR | others | key setup in everybody's row, or one cryptor that runs on, named |
| L8 | chunked bodies | cursed-http's decoder missing | others | add |
| L9 | crypto, compression, Base64 | rows not in turn | both | 3 rounds in rotated order, by cycles |

Each harness change is checked by breaking it once where that says something (a wrong sum must stop the run). All of them, their checks, and a quick pass come before the first run that counts; then the harnesses don't change.

## 3. The runs

In this order, each alone on the machine, results into the project's own record under a heading of the day:

1. In memory: HTTP, JSON (values, written, lines, types, enums), PNG (decode, encode, color, programs), crypto, Base64, compression rows with a rival, BinaryParsing. Perhaps 45 minutes.
2. Tools: Unwrap's default sets and Xcode, Native7z's three modes. One set is timed first to know: with 20 runs of the short ones and the new rows it's well over an hour.
3. Network, loopback only: swurl's programs and libraries, swerf, swing, WebSocket, WebTransport. With the built programs run directly, not through the package plugin for each client and round, which alone would take hours.

Outputs are compared before a section is timed. Every row whose place is quoted, won or lost, is run twice.

## 4. What counts as a loss, and what's done

A loss is a like-for-like row that is behind by more than its spread in both runs: ours in parallel against theirs by wall time; one thread against one by wall time, cycles, and CPU time; footprint. More CPU time in a parallel row that's faster is a cost, listed but no loss. A regression is more instructions or allocations than recorded, or old against new in turn. Known candidates from the old records, mostly the M1 Max's:

- **Start-up** decides rows of a few milliseconds (small TNEF, ZIP, self-extracting archives: 1.7 to 4.6 times): 1.6.0 starts faster; what's left is the process's own.
- **CPU time while faster by the clock**: Debian packages (1.5), 7z by Zstandard, Brotli, LZ4 (1.3), small cabinets (1.4), LHA (1.3).
- **WebSocket messages** received by a client (1.1 to 5.0) and sent by a server; WebTransport with 100 streams from tasks (CPU 2.4 to 3).
- **JSON**: strings and names (`citm_catalog`, `twitter`: 1.36), walking an index (1.35).
- **DEFLATE** against libdeflate on some texts (1.04 to 1.16); P-256's ECDH and signing (about 1.2, to be measured against the current BoringSSL).
- **Uploads** over HTTP/2 and HTTP/3; swing's start-up (4.0); swerf's one-byte blocks on two streams (1.6).

Each confirmed loss gets a line here: how far, why (from profiles and machine code, not guesses), what would fix it, what that's worth. They're done in the order of what they're worth to users against their size; the list is reviewed before the work and big changes after it.
Existing gates hold (allocations, system calls, instructions, constant time). What isn't worth doing, or is the price of doing more, is written down as such, with the number.

### Confirmed so far

| | How far | Why | What to do |
|---|---|---|---|
| HTTP/2, 16 MB sent, a frame | 426 instructions where 334 were recorded on 2026-12-27; the rivals' counts are the same to 0.1% | Proven: with `ByteBuffer._noteEnd()` emptied (the highest place ever filled, kept since 2026-12-28 at every `consume`, `compact`, and `removeAll`) it's 327 instructions and 42.5 cycles for 426 and 55.9 | Keep `usedCapacity` right without work on the hot path, and measure all that writes through `ByteBuffer` (TLS, QUIC, WebSocket, JSON) before and after |

### Improvements, in order (reviewed 2026-12-31)

Worth is to users, against size. Each keeps its gates (allocations, instructions, constant time), and is measured before and after in turns. "Both runs" means the loss was there twice.

| | Loss | Cause, and how sure | Fix, and when it's done |
|---|---|---|---|
| I1, **done** | HTTP/2, 16 MB sent: 1.3x its own earlier cycles | Proven by emptying `ByteBuffer._noteEnd()`; not how one load, max, and store become 99 instructions a frame (inlining, or state kept in memory) | Three variants measured; done at 334 instructions a frame or fewer, checked in the machine code. `usedCapacity` is only needed for buffers over 256 KB: the API and its tests narrowed together. It can't be sampled when it's read (peaks between reads) |
| I2, **done** (0.064 s, lz4 0.062) | One `.lz4` file 1.80x | CPU time is equal; the blocks are linked, so they decode in order. `lz4` reads, decodes, checks, and writes on several threads | Overlap decoding, XXH32, and writing |
| I3, **done** (X25519's shared secret 1.10x left) | X25519 1.12x and its public key 1.23x, Ed25519 signing 1.19x, P-256 ECDH 1.11x and its public key 1.14x; both runs, against AWS-LC's assembly | Fermat's inversion is 12% of an X25519 secret; the rest to be profiled | Inversion by divsteps, as P-256 has. Already rejected (`RESULTS-ecc.md`): five limbs, conditional swap, a comb for the public keys |
| I4, **done** | AES-128/256-CTR, 1 KB under a new key 1.60x and 3.08x, both runs | 276 and 930 cycles a key; the 256-bit one stalls on something the 128-bit one doesn't | A round key at a time in vector registers (written, not measured). Portable builds and 192-bit keys keep the loop; constant-time gates and `SecretScan` pass |
| I5, **done** for Brotli (1.6 KB 1.17x left); DEFLATE decoding not touched | Brotli decoding, level 5, 1.08 to 1.36x (Apple) | To be profiled | What the profile names. Then DEFLATE on xml and Main.js (1.08 to 1.17x); 1 to 5% elsewhere isn't worth it |
| I6, **done** (1.15x left) | Base64 in 76-column lines 2.77x | About 250 instructions a line beyond decoding: scan, spans, and a `memmove` call; which of them isn't shown | Gather 64 bytes at a time (written, not measured). Errors keep their offsets and their order |
| I7, **done** (0.94 to 1.01x) | LZ4 decoding 1.03 to 1.38x | mozilla: fewer instructions than liblz4, 16% more cycles, so stalls or mispredictions. x-ray: 27% more instructions | x-ray: a path for literal runs of 15 and more before a short match. Judged by cycles. 32-byte steps were tried and reverted, by instructions only; if tried again, with a copy and a margin of LZ4's own (`LZCopy.overrun` has many users) |
| I8 | JSON: `find` 1.07 to 1.34x simdjson (we do less and still trail); shuffled citm_catalog into types 1.15x glaze; canada written 1.28x glaze; the visitor on a few files 1.01 to 1.25x | To be profiled | Strings and names in the index. (`walk` is won by `JSONVisitor`, 2.54 against 2.30 GB/s: the row to quote) |
| I9, **done** for DEFLATE (9: 0.99 to 1.06x on text, 6: about 1.11x left) | Encoders, by size and cycles at every level (2026-12-31, six files): **DEFLATE 2 to 9 1.13 to 1.30x libdeflate at the same size** (within 0.3%), level 1 0.96 to 1.07x; **Brotli 5 0.97 to 1.20x Google's and 2 to 6% larger**, 3 and 4 1.05 to 1.8x; Brotli 1 wins (0.59 to 0.89x, same bytes: the "1.78x" row is the engine for streams, not what one call uses); Zstandard is a tie at the same bytes | To be profiled | DEFLATE's match finders first; Brotli 5's ratio (context modelling of literals, block splitting) is a project of its own |
| I10, **decided** | `big.7z` needs 765 MiB, 7-Zip 45 | Chunks waiting for the disk; faster by 1.4x | Kept: 256 MiB would take 1.10 s, 768 takes 0.75 (`Native7z/RESULTS.md`). ARC1 came of it. `code4bench.rar` 71 to 131 MiB since 1.5.0: one sample, to be repeated |
| I11 | Xcode `.aea` 1.31x (xaea 0.3.2) | xaea stores small files and text by LZ4 (`decmpfs` types 15 and 16, new in macOS 27: our record that there is none is out of date), and writes no dates or attributes | A row with `--compress-algo lzbitmap`, and sizes on disk. More writers, buffers, and widths were rejected before. LZ4 on disk would be a choice for the user: faster, and larger |
| I12 | HTTP/2, 16 MB received: 1.05x and 1.25x cursed-http at the same instructions; exchanges 1.03x | Memory, not code | Look again after I1 |

From the network runs of 2026-12-31 (two full passes, after the restart). A row is here only if ours trailed in both; the narrow ones were then run again in turns, 9 to 20 rounds, which left few:

| | Loss | Cause, and how sure | Fix, and when it's done |
|---|---|---|---|
| NET1, **done** (8 to 12 MB) | WebTransport, uploads on many streams: 23 to 45 MB of memory (10 streams as 100), Rust's 5.2 (speed 1.4 to 1.5x theirs) | Proven with `vmmap`: 68% fragmentation, by rings of doubling sizes that a hundred streams made and freed | Blocks of 16 KB from one pool (`SendBlocks`), same instructions. What's left is the connection's 4 MB of unacknowledged data and 16 KB a stream |
| NET2, left | WebSocket over TLS, 16 B at a time: 7.80 µs of CPU, rustls 7.40 and 7.48 (medians of 12 in turns; 3% fewer messages a second) | 85% is `recvfrom` and `sendto`; ours needs fewer instructions (56 K, theirs 59 to 60 K) at a lower rate. Of our own 1.2 µs, 1.6% of the whole are exclusivity checks on `SecureState` | Not worth unchecked access in the TLS code. With 64 in flight it takes 0.14 µs, theirs 2.8 |
| NET3, left | WebSocket in memory against uWebSockets: small messages received 1.12 to 1.36x (0.3 to 0.9 ns), 125 B sent by a server 1.42x (1 ns), 1 MB of binary received 13 ns against 5.2 and 2.6 | Known (`WebSocketComparison/RESULTS.md`, "What we lose, and why"): it checks neither masking nor lengths as RFC 6455 says one must, writes around the message, and frames into memory the caller made sure of | None: ours does more |
| NET4, left | WebSocket server, an idle connection: 1.1 KB, uWebSockets 0.2 (the others 6 to 144); an echo's CPU 1.02 to 1.07x | Known too: `WebSocketConnection` itself, with room for control frames; 3.5 KB before 2026-12-27 | None |
| ARC1, **done** (1.06 s, 7-Zip 1.16; 4 GB: 1.61 s, 1.77) | One large file in a `.7z` with 7-Zip's own settings: 6.6 s for 2 GB, 12.3 for 4 GB; 1.5.0 the same. Found while looking at I10; in no comparison before | Runs larger than what a decoder may have waiting stood still until the file's writer reached them | The writer takes chunks in any order, writes them where they belong, and joins the checksums. A 2 GB file in `native7z-speed` and in `compare-cli` |
| ARC2, **done** (1.92 and 2.59 s, 7-Zip 2.16 and 3.18) | The same behind BCJ2 and Delta: 7.5 and 10.0 s for 2 GB | Read in order, so whole runs have to wait | Whole runs reserved, and up to 2 GiB for them |
| ARC3, **done** but for 1.40x with ten blocks (2.28 s, 7-Zip 1.63, xz 2.50) | `.xz` by `xz -9`: 8.8 s for 2 GB, on one core | Blocks over 128 MiB weren't decoded side by side; these are 192 | The limit raised; what's left is the memory allowed |

Real, and left:

- `swurl`, 1 GB into a pipe: 0.19 s, wget 0.18 (medians of 20 in turns), with 13% fewer instructions. Only how two processes wait for each other: with `perl` as the client, reads of 64 KB gave 0.17 to 0.20 and those of 512 KB 0.18 to 0.19.
- HTTP/1.1, 100 MB sent: 15.9 ms, URLSession 13.0. It has more CPU time than wall time (15.0 ms), so it works on more than one thread; everybody on one takes the same (hyper 16.1, NIO 16.1).
- `swing`, one packet: 8 ms and 42 M instructions, `ping` 6 ms and 24 M. The process's start (the Swift runtime and the argument parser), worked on for 1.6.0. With 1,001 packets there's no clear order.

Ties after all, in turns: 100 MB received over HTTP/1.1 (14.3 ms, hyper 14.0, with 15% less CPU), 500 KB over HTTP/2 (40.1, hyper 39.9, with 59% less CPU). HTTP/3 with 16 at a time is won (27.1, h3 29.2, reqwest 35.2).

Rivals that gave no number: URLSession over HTTP/3 with new connections by the server's doing, and sending 20 MB in small datagrams (failed in all six rounds). `swerf`'s failures in both passes were `swerf/compare`'s own: it took ports that others listened on (fixed; its second pass was run again whole).

Small and left: Base64 encoding (1.10x on long input), RSA signing (1.01 to 1.04x), XXH64 of 64 bytes (1.03x), LZFSE (1.04 to 1.09x), LZRAVEN, LZVN, LZBITMAP of 64 KB (1.37x on one file), `tnef many` with one decoder (1.08x), and start-up (5 ms against 1.5 to 4 for C tools on archives of a few KB, worked on for 1.6.0).

Not like for like, so no losses:

- packages against 7zz, which unpacks only the outer XAR, and sparse GNU tar against 7zz, which writes the holes as zeros
- GNU tar on `pax10-ok`, which writes 2,560 of the file's 4,096 bytes
- tiny requests against hparse, which checks less, and chunk sizes against httparse, which isn't a decoder
- HPACK "store made too", `encodedString`, and `decodedBytes`: ours do more (they allocate, or build what others are given); rows to label
- Native7z `code-bcj2`, one thread (0.97): 7zz uses more CPU time than wall time there, so it isn't on one thread

**Who does what**, at most three at once: `Bytes` and `BytesCrypto` (I1 alone first, with its clients' thresholds, then I4 and I3); `BytesCompression` against that `Bytes` (I2, I5, I7, I9); `BytesBase64` and `BytesJSON` in a clone, merged after I1 (I6, I8). Final timings afterwards, on an idle machine, every quoted row twice: the won ones too, which `repeat.sh` left out.

**2027-01-01**: I3 (X25519), I4's rest, I6, I8's numbers, I9, I11, ARC3, and WebTransport's 100 streams from tasks are done: `Performance-Summary-2027-01-01.md` has what's left.

## Not covered

- The app against Archive Utility, which has to be driven by hand. Its numbers in the public README are of Unwrap 1.2 and macOS 27.2.1.
- The public README and casks: they describe a released version, so they change with the release.

## Where this stands (2026-12-31, 21:00)

**Unwrap 1.6.0 is published.** One final pass was run, not two (the user's decision): `~/Scratch/comparisons-1231.noindex/first`, and `~/Scratch/unwrap-compare.noindex/2026-12-31-first` with `-first-xcode` and the rechecks. All of it is written up, in each project's `RESULTS.md` under 2026-12-31 and in `Unwrap/COMPARISONS.md`. No loss in it that isn't listed here already; what's left, the largest first: DEFLATE encoding (1.04 to 1.24 times libdeflate's cycles) and decoding (up to 1.10), Brotli level 5 (up to 1.21 on files, 1.59 on random data, and larger), `xz -9` (ARC3), Xcode's `.aea` against xaea (I11), Base64 encoding (1.08 to 1.48), JSON's `find` and two types (I8), the X25519 shared secret (1.10).

Earlier:

## Where this stands (2026-12-31, 11:30)

Every test, code generation gate, and threshold passes on the merged code (`Tools/check --changed`), but for what a firewall held back in one run (`swing`, `swurl`: they pass since). The thresholds found I9 slowing PNGs down; fixed (`BytesCompression/RESULTS.md`). 20 limits lowered, and all pass. Next is step 1, the restart; then each network program started once, so that the user can answer the firewall's questions together.
`~/Code/swift-serialization` is at upstream's `main` (c4c3670), so `BytesSerialization` and `JSONComparison/Typed` build; the comparisons of types there were with an older one, and the edits that were in it are a stash and in `~/Scratch/swift-serialization-local-1208.noindex`.

Done and in the tree, not committed: I1, I2, I3, I4, I5 (Brotli), I6, I7, I9 (DEFLATE), each with its tests, two independent reviews (curves; LZ4 and Brotli), and its section in the projects' `RESULTS.md`; `compare-cli` with sizes on the disk, xaea by LZBITMAP, and
`bsdtar` without compressing files again (1.9 s for the SDK that way, 0.7 without). Unwrap 1.6.0 (13) as archived is validated against 1.5.0 by time; what's in the tree since is newer than that archive.

Still to do, in this order:

1. The Mac restarted (the user's): 10,900 UDP sockets' records left in the kernel slow the others' HTTP/3 more than ours. Check with `sysctl net.inet.udp.pcbcount`.
2. Network, one after the other, nothing else running: `cd swurl && mise run compare`; `mise run libraries` (with `turns --raw FILE`); `./turns --no-build --workers 16 --rows 'at a time'`; `cd swerf && ./compare`; `WebSocketComparison/compare --rounds 3`;
   `WebTransportComparison/compare`; swing against ping by `Tools/compare-runs`. Losses there get their own rows in the table above.
3. In memory and archives again, all of it, on the merged code, twice: `~/Scratch/comparisons-1230.noindex/run.sh unwrap xcode http json image base64 crypto codecs native7z` (the helper in it has to be a new build: the archived one is older than the improvements).
4. The tables: `Unwrap/COMPARISONS.md` and `RESULTS.md`, `HTTPComparison`, `JSONComparison`, `ImageComparison`, `CryptoComparison`, `WebSocketComparison`, `WebTransportComparison`, `Native7z`, `Bytes/Benchmarks`, `BytesCompression`, `swurl`, `swerf`, `swing`.
5. I8 (JSON), I10 (memory of `big.7z`), I11 (LZ4 on the disk: the user's choice, with the numbers), I12.
6. Scratch to delete: `~/Scratch/{tune-1230,h2-bisect,improve-1231,improve-codecs,improve-curves,review-codecs,review-curves,compare-inmemory,compare-network}.noindex` (their `TestData` are links: remove those first).
