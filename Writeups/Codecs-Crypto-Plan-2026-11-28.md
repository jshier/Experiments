# Sections 3 and 4: BytesCompression's open items and BytesCrypto (plan, 2026-11-28)

The user's numbering (the remaining-work list of 2026-11-28): section 3 is Open-Items 12–28 and the features no client
asks for; section 4 is Open-Items 32–36. Narrowing (3.9, Open-Items 29) is out, by the user's choice. Inventories by
three read-only agents this session (file:line evidence in their reports; summarized here). Network types (HTTP, MQTT,
SocketStream's own work) are left for later: where an item's client is one of those, the item is built and tested here
and the client's adoption waits. Revised after an adversarial review (below): 16 findings, all accepted.

## What's there

**Encoders' tops** (all three clamp in their initializers, and `CompressorTests.swift:131–133` pins the clamps):
- **Brotli, q1–9** (`BrotliEncoder.swift:53–55`; `ParallelBrotli.swift:50–52`). Matcher qualities follow Google's hasher
  shapes; lazy from q3; one block type per category, NPOSTFIX/NDIRECT 0, LSB6 context, one literal and one distance
  tree, no static-dictionary matches, no block splitting, context modeling, histogram optimization, or clustering. The
  decoder handles all of those. q9 is 1.6× faster than Google's.
- **zstd, levels 1–4** (`ZstdEncoder.swift:64–89`): fast and dfast with libzstd's parameters for inputs over 256 KB
  only; byte-for-byte libzstd's frames with those parameters (the test oracle, `ZstdEncoderTests`, `searchLog` fixed at
  1). `Strategy` is a public enum of two cases; `Parameters` has `targetLength` but no `searchLog`. libzstd 1.6.0's
  levels come from four size tiers (`clevels.h`: > 256 KB, ≤ 256 KB, ≤ 128 KB, ≤ 16 KB), so level 4 already differs from
  `ZSTD_compress(…, 4)` on small inputs (greedy there).
- **DEFLATE, levels 0–9** (`DeflateEncoder.swift:69–72`; libdeflate's parameters, hash chains, its block-split
  heuristic). No binary-tree match finder, no near-optimal parser (libdeflate's 10–12). The `Deflate.swift:49` doc
  already says "0 through 12".
- References installed by Homebrew (brotli 1.2.1, libdeflate 1.26, zstd 1.6.0; pkg-config in tests and benchmarks);
  their sources aren't in the repository (`Tools/test-data`'s `c-references` set fetches lzfse and libzbitmap only).

**Smaller items**: `ParallelDeflateDecoder.decompressAllConcurrently` is `package` on purpose (no outside caller);
`ParallelBrotliEncoder` (package) is one-shot, handles stream joins already, no streaming form, no client;
`XZCursor.integer()` hand-rolls LEB128 (Bytes' `read(LEB128.self, maxByteCount: 9, requiringMinimal: true)` gives the
same results and errors, and consumes nothing when it throws); no DocC catalog for BytesCompression,
BytesCompressionAsync, or BytesCrypto. Features no client asks for: zstd dictionaries (refused as `.unsupported`); xz
filters other than LZMA2 (Native7z's `Filters.swift` has them, same IDs); no LZMA, bzip2, or LZ4 encoder; parallel
decoding exists for multi-unit xz, zstd, bzip2, AEA, `pbz`, not single-member gzip (`ParallelDeflateDecoder` unused by
`StreamSources`) or Brotli (impossible: no independent units). The standard LZ4 frame is done (Open-Items' line is
stale). **BytesCrypto's benchmarks and its tests' cross-package rows live in BytesCompression** (`Package.swift:128,150`).

**BytesCrypto** (17 files, ~8,900 lines; Wycheproof, RFC 8448, RFC 9180, OpenSSL (`/usr/bin/openssl` is LibreSSL 3.3.6),
Security, CryptoKit as oracles; no allocations in any measured row):
- AEADs: `AESGCM` (16-, 24-, 32-byte keys), `ChaCha20Poly1305`, in place, same method shapes; two dispatch enums with
  four switches (`TLSRecord.swift:38–61`, `HPKE.swift:46–49`), the nonce XOR twice, key sizes in three tables,
  `TestedAEAD` in the tests. ChaCha's tag compare is its own loop; its doc promises "between buffers", which doesn't exist.
- X.509: a strict, borrowing parser (basicConstraints, keyUsage, EKU decoded; SAN, SKI, AKI, policies by OID only; no
  name constraints); `isSigned(by:)` for RSA PKCS #1 v1.5 (non-NULL parameters refused) and ECDSA P-256/P-384; a package
  `RawSpan.equals` byte loop where Bytes' `bytesEqual` exists. NativeAEA's `CertificateChain` validates ordered chains
  with Apple pins (SHA-1 and 1024–4096-bit RSA for `.xip`'s chain, Apple's EKU, an allowed-critical-extension list).
- Missing: X25519, Ed25519, RSA-PSS, ECDSA signing (all parts exist but the nonce, constant time where secret: masked
  k·P, Fermat inversion, branch-free selects), SHA-3. HPKE is hard-wired to P-256 in its public initializers.
- Secrets: only scrypt wipes. `TLSSecret` is an inline `InlineArray<48>` copied per TLS lane. Public keys and HPKE's
  encapsulated key serialize to `[UInt8]` (an internal `writeX963(to:)` already writes without allocating).
- C shims: CBytesCrypto (AES, SHA-1/256/512, PMULL, reversals, `eor3`), CBytesCRC (pmull/eor3, `udot`, CRC32),
  CBytesNEON (`tbl`/`tbx`, `movemask`, `asm` barriers). `BuiltinModule` is on for `Bytes` and BytesCompression only.

## Measured before planning (2026-11-28, M1 Max; `RatioReport`, baseline `cc-before-brotli`)

| File | Brotli q1 Bytes/Google | q5 | q9 | Google q11 |
|---|---|---|---|---|
| dickens | 3.82 / 4.04 M (−5.5%) | 3.59 / 3.38 M (+6.1%) | 3.34 / 3.11 M (+7.4%) | 2.85 M |
| xml | 731 / 764 K (−4.4%) | 553 / 521 K (+6.2%) | 517 / 479 K (+7.8%) | 430 K |
| x-ray | 6.64 / 6.69 M | 5.63 / 5.50 M (+2.3%) | 5.31 / 5.35 M (−0.8%) | 4.69 M |
| samba | 5.26 / 5.57 M | 4.63 / 4.46 M (+3.7%) | 4.37 / 4.20 M (+4.1%) | 3.82 M |
| Main.js | 842 / 893 K | 693 / 672 K (+3.1%) | 647 / 621 K (+4.3%) | 560 K |

DEFLATE: level 1 the same size as libdeflate's on every file (likely identical); levels 6 and 9 within 0.1% but not
identical (dickens L6 3,857,566 against 3,859,436). libdeflate 12 is 3.4–4.0% below its 9. Brotli small-input decode:
1.6 KB q5 4.80 µs (53 K instructions) against Google's 3.79 µs (43 K), q11 5.88 against 4.63 µs (66 K against 49 K): 27%
behind; at 119 KB 5–6% behind (1.44 M against 1.19 M instructions at q5).

## Review (2026-11-28): 16 findings, all accepted

Probes and fetched sources (zstd 1.6.0, brotli 1.2.1, xz 5.8.1, Wycheproof, x509-limbo) in `~/Scratch/cc-review.noindex/`.

| # | Finding | Change |
|---|---|---|
| 1 | Builtins: on macOS every shim's builtin compiles to its instruction, but Bytes also builds for iOS/tvOS/watchOS/visionOS, whose default CPU (`apple-a12`) lacks sha3/sha512/dotprod: `sha512h` and `eor3` crash swift-frontend there ("Cannot select"), even behind a constant-false guard | Decision 12: convert only instructions every declared platform's default CPU has (AES, SHA-1/256, PMULL, reversals, CRC32), built for each platform; keep the SHA-512, `eor3`, `udot`, SHA-3 shims; last and optional (its gain is less C, the instructions must not move) |
| 2 | BytesCrypto's benchmarks and cross-package tests live in BytesCompression; Bytes clones break `package:` identities and clients; speed gates need an idle machine | No parallel codec agent: one tree, phases in sequence; interim gates by instructions; speed gates in one idle, interleaved run per phase |
| 3 | zstd's levels come from four size tiers; level 4 already differs on small inputs; identity needs the hash-chain finder (windows ≤ 14), the pre-splitter's levels, the post-block splitter (btopt+, windowLog ≥ 17), btultra2's pre-pass, `minMatch` 3 (levels 18–19) | Decision 4 rewritten: by strategy, with the tiers and splitters listed; fallback by strategy |
| 4 | Google's Brotli: greedy block splitting and histogram optimization from q4, context modeling from q5, clustering/HQ splitting/NPOSTFIX search only in q10–11's metablock builder; q0–1 fragment compressors | Decision 6 restructured to Google's design; targets by quality range; static-dictionary tables; ParallelBrotli's dictionary distance limit |
| 5 | x509-limbo is mostly name constraints and IP names; "refuse name-constrained chains" passes failures trivially; path building needs backtracking and a budget | Decision 9: IP SANs and iPAddress constraints, other constraint forms refused (closed), webpki SERVER profile, results per expected outcome, skips with reasons, budgeted backtracking; NativeAEA's policy explicit |
| 6 | Constant time can't be checked by reading call sites; no value barrier in Swift; DIT not considered | Decision 3: equal retired instructions and branches across secrets (`Tools/counters`), a forbidden-branch scan, a C value barrier, a measured DIT decision |
| 7 | Ed25519's verification policy undefined (29 acceptable, 22 non-canonical cases) | Decision 10: a stated policy, CryptoKit's verdicts and the speccheck vectors as oracles |
| 8 | X25519's vectors are all valid/acceptable; the zero check belongs in key agreement; HPKE's public API is P-256-only | Decision 10: raw function computes every vector; zero check in agreement and HPKE; HPKE's KEM choice as public API |
| 9 | `SecretBytes` for `TLSSecret` would allocate per derive and spread `~Copyable` through TLS and SocketStream | Decision 11: TLS stays inline; `SecretBytes` (BytesCrypto) for rare long-lived secrets only; `explicit_bzero` off Darwin |
| 10 | PSS parameters under-specified | Decision 10: RSASSA-PSS-params on the signature algorithm, explicit salt length, emBits masking |
| 11 | AEAD shape: AES-GCM key sizes vary; maximums differ; ChaCha's doc | Decision 8 adjusted |
| 12 | RFC 6979: all of A.2.5/A.2.6, bits2int truncation; verification-only cross-checks | Decision 10 |
| 13 | SHAKE isn't a `HashFunction`; CryptoKit has SHA3-256/384/512 only; LibreSSL | Decision 10: an XOF type; NIST/ACVP vectors pinned; OpenSSL 3 optional (installing is the user's call) |
| 14 | DEFLATE 10–12 has no fallback; no identity test at 1–9 | Decision 5: fallback stated |
| 15 | xz filters: ARM64's comment, held-back tail bytes, delta's per-filter allocation, BCJ start offset | Decision 15 |
| 16 | DocC for these targets needs Bytes' symbol graphs; ports need license notices; Thresholds; zstd 20–22 | Decisions 13, 4, and Tests |

## Decisions

1. **One tree, phases in sequence** (finding 2). Interim gates by instruction and allocation counts; each phase's speed
   gates in one idle run with old and new interleaved (AGENTS.md).
2. **Reference sources and test data**, fetched by `Tools/test-data` at pinned versions into `TestData`: brotli 1.2.1,
   zstd 1.6.0, libdeflate 1.26, xz 5.8.1 sources (`c-references`, read for porting, never built into products); Wycheproof
   additions (`x25519`, `ed25519`, `rsa_pss_*`); C2SP x509-limbo; ed25519-speccheck's vectors; NIST/ACVP SHA-3 and SHAKE
   vectors; RFC 6979's examples (in the test source). Ports carry their upstream's license notice (zstd BSD, brotli MIT,
   libdeflate MIT), as `DeflateCompressor.swift` does.
3. **Constant time** (finding 6), for every entry point that handles a secret (ECDSA signing, X25519, Ed25519 signing, and
   the field and scalar code under them): (a) a driver per entry point run with secrets 0, 1, n−1, all-ones, and random,
   which must retire identical instruction and branch counts (`Tools/counters`); (b) `Tools/loops`/objdump scans of the
   ladder, field, scalar, and select functions forbidding conditional branches and secret-indexed loads; (c) a C value
   barrier helper (CBytesCrypto) where the compiler turns masks into branches; (d) DIT: a C shim that sets and restores
   `PSTATE.DIT` around the secret operations, its cost measured, adopted if under 5% of the operation. Timing tests
   (dudect) only as a supplement on an idle machine.
4. **zstd, by strategy** (finding 3). Order: greedy, lazy, lazy2 with the row match finder and the hash-chain finder for
   windows ≤ 14 (`ZSTD_rowMatchFinderUsed`), btlazy2, btopt, btultra, btultra2 (with its first-block pre-pass); the
   pre-splitter's split levels and the post-block splitter (btopt and up, windowLog ≥ 17) alongside. Levels follow
   libzstd's four size tiers for every level, 1–4 included (fixing small inputs), once the tier's strategy exists;
   `Parameters` gains `searchLog` and `minimumMatchLength` 3; `Strategy` gains the cases; levels 20–22 run as 19
   (documented). Oracle: byte-identity with `ZSTD_compress2` given the same parameters, per strategy, one-shot and
   streaming (extDict variants for streaming). Fallback: a strategy that can't reach identity ships only with its ratio
   within 0.5% of libzstd's on the same parameters and its speed at least libzstd's; otherwise the levels whose tier
   names it run the highest strategy that's done (documented, a test pins it).
5. **DEFLATE 10–12**: libdeflate's `bt_matchfinder` and near-optimal parser (match cache, cost passes). Oracle: sizes
   within 0.5% of libdeflate's at 10, 11, 12 on the corpus, decoded by zlib and ours (identity isn't available: 6 and 9
   already differ in size); speed at least libdeflate's. Fallback: if a level misses either gate, it stays clamped to the
   highest level that passed, documented and pinned by a test. An identity test for level 1 against libdeflate added.
6. **Brotli, Google's design** (finding 4), each step measured and kept only if it pays:
   (a) q4+: greedy block splitting (`BrotliBuildMetaBlockGreedy`) and histogram optimization (`BrotliOptimizeHistograms`,
   RLE-friendly counts);
   (b) q5+: literal context modeling (`DecideOverLiteralContextModeling`);
   (c) static-dictionary search in the matchers, with the encoder's lookup tables generated from the dictionary the
   decoder has and checked in (with their generator), and ParallelBrotli's lanes computing the dictionary distance limit
   from the absolute stream position (a test with dictionary matches across chunk boundaries);
   (d) q10–11: the binary-tree hasher (H10), Zopfli-style shortest path, and `BrotliBuildMetaBlock` (clustering, HQ
   splitting, NPOSTFIX/NDIRECT search).
   Targets: q1–3 at least Google's ratio (q1 already is) and speed; q4–9 within 2% of Google's size at each quality, no
   slower than Google's at q5 and q9; q10–11 within 2% of Google's size and no slower. q0–1's fragment compressors
   aren't ported (q1 already beats Google's ratio; its speed gap on small inputs is a separate, recorded item).
7. **Brotli small-input decode**: 27% behind at 1.6 KB (measured above). Profile the setup (`Tools/profile`, `Tools/calls`
   on `BrotliStream.init`/`reset`, context maps, tree building) and close the gap on the 1.6 KB and 64 B rows without
   slowing 119 KB.
8. **AEAD protocol** (public): `protocol AEAD` with an instance `keyByteCount` (AES-GCM's varies) and static
   `nonceByteCount`, `tagByteCount`, `maximumMessageByteCount`; `init(key:)`, `seal`/`open` in place; a nonce-XOR helper;
   requirements generic and `@inlinable`, never existential (TLS and HPKE keep one internal enum for runtime choice,
   dispatching to generic helpers). ChaCha's compare on `constantTimeEquals`; its doc fixed. The tests' `TestedAEAD`
   goes. Gate: TLS and HPKE rows' instructions unchanged, zero mallocs.
9. **X.509 path validation** (finding 5): `X509Validator` in BytesCrypto with a policy (purpose/EKU, signature
   algorithms and RSA key sizes allowed, allowed critical extensions, maximum path length, a work budget):
   path building from unordered intermediates by issuer/subject and AKI/SKI, depth-first with backtracking and cycle
   detection under the budget; validity at a given time; basicConstraints with the self-issued rule; keyUsage; EKU; SAN
   (dNSName and iPAddress) and `matches(hostname:)`/`matches(ipAddress:)` (RFC 6125: one leftmost-label wildcard, no
   CN fallback); name constraints for dNSName and iPAddress enforced, any other constraint form (directoryName,
   rfc822Name, URI, otherName) refused. Oracle: x509-limbo with the webpki SERVER profile, `conflicts_with` cases and the
   `has-crl`, `has-mldsa`, `name-constraint-dn`, `denial-of-service`-beyond-budget features skipped with written reasons,
   results reported per expected outcome (SUCCESS and FAILURE counted separately); OpenSSL on generated chains; system
   roots. NativeAEA's `CertificateChain` becomes explicit policies over it (`.archive`: EC keys, Apple Root CA - G3 pin,
   issuer rule; `.softwareUpdate`: SHA-1 and 1024–4096-bit RSA, Apple's EKU, Apple Root CA pin) plus `bytesEqual` in the
   parser; its tests unchanged.
10. **Primitives** (findings 7, 8, 10, 12, 13):
    - **ECDSA signing**, P-256 and P-384: RFC 6979 (bits2int truncation, every hash in A.2.5/A.2.6), hedged form with
      injected randomness for tests; `signature(for:)` on the private keys; cross-checked by our and CryptoKit's
      verification (CryptoKit's signatures are randomized).
    - **RSA-PSS verification**: RSASSA-PSS-params parsed on the signature algorithm (SHA-256/384/512, MGF1 with the same
      hash, explicit salt length, trailer 1, inner and outer identifiers equal); id-RSASSA-PSS SPKIs accepted with their
      constraints when present; an API with an explicit salt length and emBits = modBits − 1 masking; every Wycheproof
      `rsa_pss_*` file, `misc` and `mgf1_0` included; `isSigned(by:)` dispatching to it.
    - **SHA-3**: Keccak-f[1600] (portable; ARM's `eor3`/`rax1`/`xar`/`bcax` only where every platform has them, which per
      finding 1 they don't, so through the existing C-shim pattern under `__ARM_FEATURE_SHA3`, measured), SHA3-224/256/384/512
      as `HashFunction`s, SHAKE128/256 as an XOF type with `squeeze`. Oracles: NIST/ACVP vectors, CryptoKit's SHA3-256/384/512.
    - **X25519**: its own radix-2^51 field and Montgomery ladder (RFC 7748: mask bit 255, reduce u mod p; every Wycheproof
      vector computed, all of which are valid or acceptable); the all-zero check in key agreement, not the raw function.
      **HPKE**: the KEM chosen through public API (a KEM type or protocol; `Sender`/`Recipient` over it), DHKEM(X25519)
      0x0020 (Nenc 32, X25519's `DeriveKeyPair`, the zero check, RFC 9180's vectors).
    - **Ed25519**: on X25519's field; complete Edwards formulas; a masked base-point table for signing; scalars mod L
      with a 512-bit little-endian reduction (new: `Residue`'s reduction doesn't fit). Policy: S < L; A and R decoded only
      if canonical (y < p; x = 0 with the sign bit set rejected); cofactorless verification comparing encoded R; small-order
      A accepted as RFC 8032 permits. Oracles: RFC 8032, Wycheproof (each "acceptable" case's verdict recorded against this
      policy), ed25519-speccheck, and CryptoKit's verdicts on the same vectors (differences listed). `isSigned(by:)`
      accepts Ed25519 certificates.
11. **Secrets** (finding 9): `SecretBytes` in BytesCrypto (`~Copyable`, heap, `memset_s` on Darwin, `explicit_bzero`
    elsewhere) for rare long-lived secrets only: private keys' raw export (`withRawRepresentation { }` or `SecretBytes`),
    NativeAEA's recipient key, HPKE's exporter secret. `TLSSecret` and cipher states stay inline (documented, until
    SE-0544). **Fixed-size serializers**: `InlineArray` forms for public keys (X9.63, compressed, X25519/Ed25519 raw), raw
    signatures, and HPKE's encapsulated key; the `[UInt8]` forms stay; NativeAEA's ECDH and HPKE use the fixed ones.
12. **C shims to builtins** (finding 1): last, optional; only AES, SHA-1/256, PMULL, reversals, CRC32 (every platform's
    default CPU has them), each converted only if its loops' instructions don't move, and the package built for every
    declared platform; SHA-512, `eor3`, `udot`, SHA-3, and CBytesNEON stay in C. `BuiltinModule` for BytesCrypto.
13. **Small items**: `XZCursor` on an `AlignedBytesReader` with Bytes' LEB128; DocC catalogs (landing pages with Topics)
    for BytesCompression, BytesCompressionAsync, BytesCrypto, AGENTS.md's DocC check extended (with Bytes' and the
    dependencies' symbol graphs as additional directories), broken links fixed; `decompressAllConcurrently` closed as
    correct; Open-Items' stale lines fixed (LZ4 frame, parallel decoders).
14. **Streaming `ParallelBrotliEncoder`**: ParallelDeflate's round loop, history of the window size, header once, the final
    empty meta-block on `.finish`, positions and the dictionary limit from the stream's start, `ResettableByteTransform`,
    `package`; round trips through Google's decoder at every split.
15. **Features no client asks for, last, each independent**: xz BCJ and delta filters (Native7z's `Filter` moved into
    BytesCompression: the ARM64 comment fixed to ±512 MiB, delta's history without a per-filter allocation, BCJ's start
    offset property, unconverted tail bytes held back in the streaming decoder, chains of up to three; `xz --x86/--arm64/
    --delta` fixtures); single-member gzip through `ParallelDeflateDecoder` in `StreamSources` (kept only if faster on a
    1 GB file); zstd dictionary decoding (`ZstdDecoder(dictionary:)`, raw and formatted, `zstd --train` fixtures); an LZ4
    encoder (block and frame, `lz4` CLI); a bzip2 encoder (`bzip2`/libbz2); an LZMA/xz encoder (liblzma). Parallel Brotli
    decoding: impossible, recorded.

## Tests and measurements

- Baselines before each phase (`cc-before-<phase>`), slimmed; rows first where missing: encoder sizes per level
  (`RatioReport` recorded per step), DEFLATE 10–12 and zstd by strategy against their references, ECDSA sign, X25519,
  Ed25519 sign/verify, RSA-PSS verify, SHA-3 and SHAKE at 1 MB/64 B/1,000,003 B, chain validation (unordered three
  certificates), xz with filters. Zero-malloc `Thresholds/` for every new row (none allocates per operation).
- Encoders: identity where decided, round trips through the reference decoder and ours at every level and split, the
  clamp tests changed to the new tops, worst-case inputs (zeros, period 3, window + 1) under instruction bounds in bulk.
- Crypto: every applicable Wycheproof group (skips only with a reason in the test), RFC and NIST vectors, CryptoKit and
  OpenSSL cross-checks, malformed and non-canonical inputs, the constant-time checks of decision 3, each check broken once.
- Builds: every package (SocketStream through its toolchain where BytesCrypto's API changes) and the app; the portable and
  no-C builds of Bytes and BytesCompression; for decision 12, every declared platform.
- Reviews: the AEAD protocol with the serializers and secrets; each primitive group (ECDSA signing and PSS; SHA-3;
  X25519 and HPKE; Ed25519); the validator; zstd's strategies; DEFLATE's parser; the Brotli steps.

## Order

1. Small items (13), reference sources and test-data sets (2).
2. AEAD protocol (8), fixed-size serializers and `SecretBytes` (11), `bytesEqual`, ChaCha's compare.
3. Constant-time tooling (3); ECDSA signing, RSA-PSS (10).
4. SHA-3 and SHAKE; X25519 and HPKE; Ed25519 (10).
5. The validator (9), NativeAEA onto it.
6. zstd by strategy (4).
7. DEFLATE 10–12 (5).
8. Brotli: small decode (7), ratio steps (6), streaming parallel encoder (14).
9. Features no client asks for (15).
10. Shims (12).
Each phase ends with records (RESULTS, LESSONS, PACKAGES.md, Open-Items, DocC), SwiftFormat, builds without warnings,
full suites. This is several days of work; progress is recorded below as phases finish.

## Progress

- **Phase 1, done.** `XZCursor` reads through an `AlignedBytesReader` (Bytes' LEB128 with 9 bytes and minimal
  encoding; `~Copyable` now, as the reader is); the xz, LZMA, and block-decoder suites (79 tests) pass. DocC catalogs for
  BytesCompression, BytesCompressionAsync, and BytesCrypto (landing pages with Topics); 28 links in the codecs' public
  docs to non-public symbols (internal decoders, package encoders, internal sizes) now code voice; the only "doesn't
  exist" left are links into other modules (`BytesError`, `BitBuffer`, the `Transform*` types), which a single module's
  build can't resolve; AGENTS.md's DocC check covers the four catalogs and says how to read it. Open-Items' stale lines
  fixed (LZ4 frame, parallel decoders, `decompressAllConcurrently` correct as is, `XZCursor`). `Tools/test-data`'s
  `wycheproof` set gains X25519, Ed25519, HPKE-X25519, HMAC-SHA3, and 16 RSA-PSS files (fetched). The other reference
  data (x509-limbo, Ed25519 speccheck, NIST SHA-3 vectors, the codecs' sources) joins in the phase that first uses it.
- **Phase 2, done.** `AEAD.swift`: a `package protocol AEAD` (no other package uses it, so not public;
  no `keyByteCount` requirement either, as nothing reads one), `KeyedAEAD` (TLS's and HPKE's run-time choice, replacing
  `TLSRecordAEAD` and HPKE's `Cipher`), `perMessageNonce` (the nonce XOR, once); the tests' `TestedAEAD` gone; ChaCha's
  tag on `constantTimeEquals`, its doc fixed; X.509's `RawSpan.equals` replaced by `bytesEqual`. Instructions equal on
  all 28 AEAD/TLS/HPKE rows, allocation gates 0 (`cc-before-aead` → `cc-after-aead`). Decision 11, with two changes:
  `SecretBytes` is a `final class` (immutable, cleared in `deinit`), not `~Copyable`, because NativeAEA's public
  `AEADecryptionKey` (in NativeArchives' credentials and the app) would otherwise become `~Copyable`, the spread finding 9
  refused for TLS; HPKE's exporter secret stays inline, beside the AEAD's round keys (as secret, and inline), as moving it
  would allocate in an HPKE setup gated at zero. Fixed-size forms: `x963Bytes`, `compressedBytes`, `rawBytes`,
  `withRawRepresentation` (a stack buffer cleared after), `HPKE.Sender.encapsulatedKeyBytes`; one `secureZero` for
  scrypt and `SecretBytes`. NativeAEA's recipient key is `SecretBytes` and its ECDH uses the fixed X9.63 form
  (`mainKey` takes spans); its symmetric key and password stay arrays (they arrive as `String`s, which can't be cleared).
  HPKE's `AEAD` enum shadows the protocol inside `HPKE`; harmless while the protocol is `package`.
  Review (`~/Scratch/cc-review-aead.noindex`): no defect in TLS, HPKE, or X.509 behavior; `withRaw`'s clearing and
  `SecretBytes`' unsafe code confirmed sound by probes. Fixed: NativeAEA's key file bytes and BytesCrypto's decoded PEM
  DER (both held d) are cleared after parsing (`secureZero(_:)` public for arrays, `SecretBytes(clearing:)`); the
  cipher choice is an exhaustive `switch` again in TLS and HPKE (an `==` would have made a new suite AES-GCM silently);
  `secureZero` covers Musl too; `withRaw` states its 48-byte limit; `withBytes` keeps `self` alive explicitly; forms
  only tests use (`compressedBytes`, `rawBytes`, P-384's forms, `encapsulatedKeyBytes`, whose 65 bytes X25519 will change)
  are `package`; a test for tags of 0, 15, 17, and 32 bytes. The PEM text itself (a `String`) can't be cleared:
  documented.
- **Phase 3, done.** SHA-224 (the user asked for it, with benchmarks: SHA-256's block function, the
  same instructions; Wycheproof HMAC-SHA224; CommonCrypto at every length). ECDSA signing, `package` (no client outside
  Bytes): RFC 6979 (all 20 examples of A.2.5/A.2.6, every hash), hedged with 32 random bytes by default, a fixed-nonce
  hook for known answers and timing; CryptoKit verifies ours. RSASSA-PSS verification, `package`: RSASSA-PSS-params, MGF1
  over any of the five hashes, explicit salt length, `id-RSASSA-PSS` keys restricted to their parameters, X.509 through
  `isSigned(by:)` (OpenSSL's PSS certificates); all 16 Wycheproof PSS sets, Security's signatures; `RSA.DigestAlgorithm`
  gained SHA-224 (PKCS #1 v1.5 too: the 24 Wycheproof vectors skipped before now pass). Constant time, decision 3:
  (a) `Tools/ct-check` with `CryptoTiming` (counts by secret, a positive control); (b) `Tools/calls --branches`, every
  forward branch of the ladder, inversion, and signing step traced to a public compare; (c) no value barrier needed;
  (d) PSTATE.DIT measured within noise and adopted around every private-key and nonce operation. Benchmarks in
  `BytesBenchmarks` (the API is `package`), zero-allocation gates for signing and PSS.
  Review (`~/Scratch/cc-review-phase3.noindex`): RFC 6979, EMSA-PSS-VERIFY's steps and buffers, and DIT's register
  sound. Fixed: `calls --branches` read `tbz`'s bit number as its target (every `tbz` "back"; the target is the last
  operand now, tested); `ct-check`'s noise was the widest spread, so one interrupted run hid a real 500-instruction
  difference (now the gap between each variant's two smallest runs; the control's noise fell from 248 to 63), and a
  misspelled `--compare` passed (now exit 2); an `id-RSASSA-PSS` key's salt is a minimum, not exact (RFC 4055, 3.3; the
  test had asserted the wrong rule, and a longer salt only failed through decoding: a new test signs with Security and
  checks keys stating 20, 32, 48); nonce generation, d's conversions, and ECDH's final write now inside DIT (the whole
  signing loop, key init, and ECDH; the compiled code checked: no multiplication after any restore); HMAC's padded key
  cleared at init and `wipe()` for its states, which the nonce generator calls; DIT off Darwin a plain call (`sysctlbyname`
  is Darwin's); a salt length near `Int.max` false, not a trap; a digest-size precondition; SHA-224 `package`; the
  retry path (step h.3) tested against HMAC_DRBG written from the RFC through a `package` nonce-sequence hook.
