# BytesCrypto performance: every primitive against every competitor (2026-11-28)

The user's goals, in order:

1. Benchmarks of every existing BytesCrypto primitive against CryptoKit, Security/CommonCrypto, BoringSSL called
   directly, and swift-crypto built on BoringSSL.
2. Beat every competitor on every primitive in every metric (time, instructions, allocations, system calls), with the
   hot loops vectorized and the CPU's crypto instructions used; multi-core variants of what parallelizes, beside the
   single-core ones.
3. The `portable` and `portable-no-c` builds measured and made as fast as they can be.
4. When done, an adversarial review of BytesCrypto, its tests, and its benchmarks, and a numbered report of next steps
   (with the earlier report's points).
5. Any reusable API may be added; access control needn't be perfect (`package` APIs measured from another package
   become `public`).

## What's there (measured 2026-11-28 unless said)

- **Primitives**: AES (block, CTR in both counter layouts), AES-GCM (128/192/256), ChaCha20-Poly1305, SHA-1, SHA-224,
  SHA-256, SHA-384, SHA-512, HMAC over each, HKDF, PBKDF2, scrypt, P-256 and P-384 (ECDH, ECDSA sign and verify, key
  forms, PEM/DER keys), RSA (PKCS #1 v1.5 and PSS verification, key parsing), HPKE (P-256, AES-GCM), TLS 1.3 (key
  schedule, record protection), X.509 (parse, read, signature check), DER and PEM.
- **Benchmarks**: about 125 rows in BytesCompression's `CompressionBenchmarks` (public API) and Bytes' `BytesBenchmarks`
  (`package` API), compared with CryptoKit, Security, or CommonCrypto only. No BoringSSL, no swift-crypto, and the portable
  builds' runs (`Bytes/bench portable`) cover only `portable-subset.txt`, which has no crypto rows.
- **Against BoringSSL** (the scratch comparison, Bytes/Benchmarks/RESULTS.md "against swift-crypto"): P-256 signing 168
  against 18 µs; P-384 signing 548 against 377 µs; RSA-PSS verify 17 against 15 µs (2048) and 58 against 51 µs (4096);
  SHA-224 1 MB 501 against 447 µs. The rest is unmeasured against BoringSSL.
- **Builds**: `HardwareCrypto && arch(arm64) && !Portable` selects ARM's AES/SHA/PMULL instructions through the
  `CBytesCrypto` C shims; otherwise portable Swift: AES by field inversion per byte per round (no tables: constant time,
  slow), GHASH bit-serial (128 steps per block), SHA in plain Swift. `portable` = C modules compiled portable;
  `portable-no-c` = `--disable-default-traits` (no C, Swift only). ChaCha20, Poly1305, the curves, and RSA are the same
  Swift in every build.
- **Probed today**: Swift's `Builtin` module reaches `aese`, `aesmc`, `sha256h`, and `pmull` (a single `pmull.1q` from
  `Builtin.int_aarch64_neon_pmull64`); overloaded intrinsics (`tbl1`) aren't reachable. swift-crypto 5.2.0's `Crypto`
  re-exports CryptoKit on Darwin with no switch; patched (every `canImport(CryptoKit)` gate and with BoringSSL linked on
  Darwin, a macOS 26 minimum), it builds on BoringSSL here.

## Review (2026-11-28): 13 findings, all accepted

An adversarial review (probes in `~/Scratch/crypto-plan-review.noindex`) found the following; each claim checked here
before it was accepted. The decisions and order below are the revised ones.

| # | Finding | Change |
|---|---|---|
| 1 | **A 2.4× regression on the curves**: ECDH P-256 818 K → 1,943 K instructions (`ecc-final` → `api-before`), P-384 2.95 M → 7.91 M, HPKE open 849 K → 1,970 K, verification unchanged; `Tools/calls` finds 5,383 static calls to `specialized InlineArray<>._checkIndex` in `JacobianPoint.multiply` (the constant-time 16-entry select). Signing is one such ladder plus 70 K: the comb tables aren't the whole gap | Phase 0 first: the bounds checks out of the select, gated by `Tools/calls --callee _checkIndex` finding none; the gap table from after it |
| 2 | Every metric on every row breaks measurement: the malloc interposer costs ~10% and shifts instructions; `syscalls` is process-wide on Darwin (GCD wakeups count); instructions across libraries with different strategies aren't a target (SHA-224: fewer instructions, slower) | Timing rows (wall, instructions, CPU) and separate single-threaded `Allocations:`/syscall rows; win = time and mallocs (and syscalls in their rows); instructions a diagnostic across libraries and a target only against our own earlier builds; multi-core rows exempt from instructions, CPU, syscalls; a tie is within the run's noise (5% wall, ±10% under 100 K instructions); the machine named (M1 Max) |
| 3 | Rows not like for like: in-place AEADs against allocating `Data` APIs; BoringSSL's key context kept, swift-crypto's set up per call; ECDSA over digests with DER output (BoringSSL) against hashed messages with raw output; no competitor for TLS's schedule, X.509, PEM, DER | Two kinds of rows: **core** (keys set up outside the loop, caller's output buffer, digests given, raw signatures) and **API** (each library's natural one-shot call); a published matrix of which competitor exists for each row; rows without one aren't "beaten"; CryptoKit/Security out of the portable rows |
| 4 | The patched swift-crypto's PBKDF2 still uses CommonCrypto (`canImport(CommonCrypto)`), and its checked API refuses under 210,000 rounds | The patch flips `canImport(CommonCrypto)` too; the set's script checks every product with `nm -u` (no CommonCrypto, Security, or CryptoKit symbols); the rows use `unsafeUncheckedRounds:` |
| 5 | Two copies by environment variable aren't needed: one patched copy with a `NoAsm` trait (`OPENSSL_NO_ASM`) gives BoringSSL's portable C (probed: `EVP_has_aes_hardware` 0, AES-128-GCM 1 MB 155 → 8,276 µs, P-256 sign 17 → 67 µs) | One set, a `NoAsm` trait; CryptoComparison mirrors Bytes' traits (as BytesCompression does) and maps `Portable` to `NoAsm` |
| 6 | `Builtin` intrinsics gain nothing (the shims are `always_inline`, already inlined), C stays for DIT anyway, and the earlier plan found `sha512h`/`eor3` builtins crash the compiler for iOS-family targets (decision 12 there) | Dropped from the main path; at most last and optional, under that decision's limits |
| 7 | Multi-core security: open's restore-on-mismatch contract across chunks; DIT is per thread (workers don't inherit it); DIT covers only EC today (extending it costs an `msr` per call: measure on 64 B rows first); GCM's inc32 wrap and 2³⁶−32 limit per chunk; Poly1305's separate AAD and ciphertext padding and length block when combining | All in decision 7 and its tests; `ct-check` on the combining steps |
| 8 | Phase 4 repeats reverted experiments (RESULTS-ecc.md v2, v3, v5/v10: P-256's special reduction, wide integers, P-256's dedicated square, each slower); the generator's table is a lazily computed `static let` read in verification | Cited; retried only in a new form (a dedicated 4-limb P-256 field); the table becomes literal data (probed: an 18,944-entry literal compiles in 1.3 s into `__DATA,__const`, no `swift_once`, and a masked scan over it has no branches) |
| 9 | Hedged signing's 32 random bytes are 32 single-byte draws: 1.27 µs, 7% of BoringSSL's whole signature (four `UInt64` draws: 0.15 µs) | In phase 4 |
| 10 | Some multi-core items aren't worth it: ECDSA has no algebraic batch verification; parallel PBKDF2 helps only multi-block outputs (WinZip AES-256's 66 bytes: 4 SHA-1 blocks); multi-buffer hashing has no competitor API | Batch verification dropped; PBKDF2 framed for WinZip's output; multi-buffer rows labelled "Bytes batch", never counted against single-message rows |
| 11 | RSA work misaimed: only public-key operations (no branch-free subtraction needed); NEON multipliers unlikely to beat `mul`/`umulh` on Apple cores; where the extra 0.1 M instructions go (MGF1 and encoding, or the exponentiation) is unmeasured | Profile first; the subtraction stays; NEON only if a probe says so |
| 12 | Missing: HPKE seal; key generation and public-key derivation; RSA-3072; scrypt against BoringSSL and swift-crypto; AEAD sizes 0, 16, 64, 1,350 B, 16 KB, 1 MB and odd ones, AAD only; key setup (AES expansion and GCM's powers of H). AES-CBC decryption lives in Native7z (its own shim), not BytesCrypto | Rows added; CBC excluded (outside BytesCrypto), listed in the report |
| 13 | Run cost: ~750 rows × 3 builds | Each phase runs its own filter; the full matrix only at the baseline and the end |

**The user's direction after the review**: compare against the libraries' assembly builds in every build, so that
optimized BytesCrypto is shown fastest against them and the portable builds show what portability costs. So the
reference's flavor (BoringSSL with its assembly, or `NoAsm`) is chosen apart from Bytes' build, and every build of Bytes
runs against the assembly flavor; the portable builds run against `NoAsm` as well (a second run); CryptoKit, Security,
and CommonCrypto (always the hardware's) stay in every build's rows. This replaces finding 3's "out of the portable rows"
and finding 5's mapping of `Portable` to `NoAsm`.

## Decisions

1. **One comparison package, `CryptoComparison/`** at the repository root (benchmark-only, as `BinaryParsingComparison`
   is), so no library package takes a third-party dependency. It depends on `../Bytes` and on the reference set below,
   and has:
   - `CryptoComparisonBenchmarks` (package-benchmark): rows named `"<primitive> <size> [core|API]: <implementation>"`,
     implementations `Bytes`, `Bytes N cores` and `Bytes batch` (new variants, compared only with themselves and the
     single-core row), `CryptoKit`, `Security`/`CommonCrypto`, `BoringSSL` (the C API), `swift-crypto` (its Swift API on
     BoringSSL). **Core** rows: keys set up outside the loop, the caller's output buffer, digests given, raw signatures;
     **API** rows: each library's natural one-shot call. Timing rows measure wall clock, instructions, CPU, and throughput;
     separate single-threaded `Allocations:` rows count mallocs and system calls (the malloc interposer perturbs timing).
     Fixtures made in `setup:`, every row's result checked there against another implementation's.
   - `CryptoComparisonTests`: differential tests of every primitive against BoringSSL on seeded random inputs at every
     size class (and the multi-core variants against the single ones), beside BytesCrypto's own tests (Wycheproof etc.).
   - `bench [optimized|portable|portable-no-c] [--reference asm|noasm]`: as `Bytes/bench`, each combination in its own
     scratch path; the package mirrors Bytes' traits (as BytesCompression does), and its own `ReferenceNoAsm` trait turns
     on swift-crypto's `NoAsm`.
   - `MATRIX.md`: for each row, which competitors exist.
2. **The reference is test data, made by a script.** `Tools/test-data` gains `swift-crypto-boring`: a clone of
   swift-crypto 5.2.0 plus `CryptoComparison/swift-crypto-boring.patch` (BoringSSL linked on Darwin; the
   `canImport(CryptoKit)` and `canImport(CommonCrypto)` gates behind `CRYPTO_FORCE_BORINGSSL`; `CCryptoBoringSSL` a
   product; a macOS 26 minimum; a `NoAsm` trait defining `OPENSSL_NO_ASM`, BoringSSL's portable C, the competitor for our
   portable builds). The set's script checks every product's undefined symbols (`nm -u`: no CryptoKit, CommonCrypto, or
   Security). Nothing third-party is checked in.
3. **What "beat" means.** For each row with a competitor: Bytes' p50 wall time below every competitor's beyond the run's
   noise (one interleaved run, idle M1 Max; within 5% is a tie, and a tie is not a win), and mallocs and system calls (in
   their single-threaded rows) no more than any competitor's. Instructions are a target only against Bytes' own earlier
   builds, and a diagnostic across libraries. Where a hardware unit bounds every implementation (AES-GCM at the AES
   pipes' throughput), equal is the ceiling: shown with `Tools/counters` (the unit saturated), not assumed. Portable builds
   are judged against BoringSSL's `NoAsm` build (to beat), and measured against the assembly builds and CryptoKit (what
   portability costs, recorded).
4. **Constant time stays the rule** for anything secret: new tables are read by scanning (every entry, masks), new code
   paths go through `Tools/ct-check` with a positive control and `Tools/calls --branches`, DIT around secret work.
   Variable-time code only on public data (verification, public-exponent RSA), documented at the site.
5. **The machine code is checked, not the timing alone**: a checked list (`CryptoComparison/codegen.txt`, run by a script
   in `CryptoComparison/`) of each hot loop with `Tools/loops --require` for its instructions (`aese`/`aesmc` pairs,
   `pmull`/`pmull2`, `sha256h`/`sha256su0`, `sha512h`, `sha1c`, vector arithmetic for ChaCha20 and Salsa20, `umulh`/`mul`
   with `adcs` chains for field and bignum arithmetic) and `--forbid` for calls, retains, `swift_once`, and
   unspecialized generics. Run after every phase.
6. **The C shims stay** (they're `always_inline`: Swift already inlines them to the instruction). `Builtin` intrinsics
   only last and optional, under the Codecs-Crypto plan's decision 12 (AES, SHA-1/256, PMULL, reversals; never SHA-512 or
   `eor3`, which crash the compiler for iOS-family targets).
7. **Multi-core variants** (new API, `lanes:` defaulting to the performance cores, `concurrentPerform` with a one-lane
   round inline; async forms over a task group where a caller is async):
   - AES-CTR, AES-GCM, ChaCha20-Poly1305 seal and open on large messages: chunks encrypted on separate cores; GHASH and
     Poly1305 per chunk, combined with powers of H and r (no second pass). Below a measured threshold, single-core.
     Each chunk's counter computed with GCM's 32-bit wrap and the 2³⁶−32-byte limit checked once; Poly1305's AAD and
     ciphertext padded separately and the length block last, as in one pass. Open keeps its contract: on a mismatch the
     whole buffer holds the ciphertext again (every chunk re-encrypted), and nothing is released before the check (the
     async form returns only after it). DIT, where used, set inside each worker (it's per thread). `ct-check` on the
     combining steps; tests against the single-core form at every chunk boundary, odd sizes, and a forged tag in each
     chunk.
   - SHA-1/2 and HMAC over many messages: multi-buffer (2–4 messages interleaved on one core, hiding the SHA
     instructions' latency) and multi-core batches, labelled "Bytes batch". PBKDF2's output blocks in parallel for
     multi-block outputs (WinZip AES-256's 66 bytes: 4 SHA-1 blocks). No batch signature verification (no algebraic
     batch for ECDSA; a caller can run independent verifications itself).
   - scrypt's lanes exist already; TLS records already have lanes.
8. **API added freely where reuse warrants it**: precomputed-table keys (`P256.PrivateKey` keeping nothing secret in
   tables: the tables are of the public generator), batch hashing, `seal(…, lanes:)`.

## Techniques to try, by gap (the baseline orders them)

- **The curves' regression first** (phase 0): the constant-time select's 5,383 bounds-check calls removed (unchecked
  access within a range proved once, or a span), then re-measured; verification's lazily computed generator table made
  literal data.
- **P-256** (9× behind BoringSSL on signing): fixed-base comb tables of the generator (affine, Montgomery form, literal
  data, about 150 KB as BoringSSL's), constant-time table selection by scanning; key generation and signing through them;
  verification's double-base wNAF over the literal table; ECDH's variable-base ladder through faster field arithmetic.
  Hedged signing's random bytes as four 64-bit draws (1.27 → 0.15 µs). Field work only in forms not already measured and
  reverted (RESULTS-ecc.md v2, v3, v5, v10: P-256's special reduction, wide integers, P-256's dedicated square, each
  slower in the generic `Residue`): a dedicated 4-limb P-256 field is the new form; inversion by an addition chain.
- **P-384** (1.45× behind): the same (its regression, a dedicated 6-limb field), and generator tables, which BoringSSL
  doesn't have for P-384.
- **RSA** (1.1–1.15× behind; public-key operations only): profile where the extra 0.1 M instructions go (MGF1 and the
  encoding, or the exponentiation) before changing anything; then Montgomery with a dedicated squaring (e = 65537 is 16
  squarings and one multiplication), carry chains to `adcs`. NEON multipliers only if a probe beats `mul`/`umulh`.
- **SHA-1/2**: rounds scheduled around the instructions' latency (the message schedule interleaved two rounds ahead),
  loads and byte swaps hoisted; multi-buffer for batches. SHA-512 on `sha512h`/`sha512su*`.
- **HMAC, HKDF, PBKDF2**: pads hashed once per key (states kept), no per-call setup; PBKDF2 at two compressions per
  iteration with nothing else in the loop.
- **AES-CTR, AES-GCM**: depth (12 blocks in flight exists for CTR; GCM's stitched loop re-measured against BoringSSL's),
  GHASH aggregated reduction; small messages' fixed costs (key schedule kept, tag and length blocks).
- **ChaCha20-Poly1305**: ChaCha20 on 4–8 blocks across vector registers (as now) checked against BoringSSL's assembly;
  Poly1305 with 2^26 or 2^44 limbs in vectors for long messages, scalar for short; the two stitched.
- **scrypt**: Salsa20/8 in vectors, BlockMix without copies, memory touched once.
- **X.509, DER, PEM, HPKE, TLS**: allocation and copy counts; they compose the above.
- **Portable builds**: AES bitsliced over 8 blocks (Boyar–Peralta S-box, 113 gates, on 64-bit words or SIMD vectors) for
  CTR and GCM; GHASH by BearSSL's constant-time 64-bit multiply (`ghash_ctmul64`); SHA rounds unrolled with the schedule
  in vectors. These are what BoringSSL's no-asm build does in C.

## Order

Each phase ends with the codegen list, the differential tests, BytesCrypto's suites, the allocation gates, and a
re-run of the comparison rows it touched; records at the end of each.

0. **The curves' regression** (review finding 1): bounds checks out of the select, `Tools/calls` gate, the generator
   table literal; ECDH, HPKE, signing re-measured against `ecc-final`; `ct-check` again.
1. **Harness**: the `test-data` set and patch, `CryptoComparison/` (core and API rows for every primitive, competitor,
   and size, the allocation rows, the matrix, differential tests, `bench`), `package` APIs public. Baseline of all three
   builds (`cmp-before-*`), the gaps table.
2. **Codegen list** and its script; the baseline's verdicts.
3. **Curves**: P-256 tables, signing (with its random draws), key generation, verification, ECDH, the field; P-384.
4. **RSA** (profile first).
5. **Hashes and MACs**: SHA family, HMAC, HKDF, PBKDF2; multi-buffer.
6. **AEADs and CTR** (DIT's cost on 64 B rows measured before any extension of it); scrypt.
7. **Composites**: HPKE, TLS, X.509, DER, PEM.
8. **Multi-core variants** (decision 7), with their rows and tests.
9. **Portable builds**: bitsliced AES, constant-time GHASH, SHA in Swift; the portable rows against BoringSSL `NoAsm`
   (which signs P-256 in 67 µs against our ~160: the curves are the same code in every build, so phase 3 carries them).
10. **Final measurement** of all three builds (`cmp-after-*`), records (CryptoComparison/RESULTS.md, Bytes RESULTS,
    LESSONS, PACKAGES.md, Open-Items), constant-time checks of every new path. (`Builtin` intrinsics, decision 6, only
    here and only if time allows.)
11. **Adversarial review** of BytesCrypto, its tests, and its benchmarks (separate agents, probes in `~/Scratch`), real
    findings fixed or listed; the numbered report (this work's results, the review, and the earlier report's points).

## Rows

Every primitive at its sizes, core and API kinds where they differ: AES block and key setup; AES-128/256-CTR 1 KB, 1 MB;
AES-128/256-GCM and ChaCha20-Poly1305 seal and open at 0, 16, 64, 1,350 B, 16 KB, 1 MB, an odd size, and AAD only, plus
key setup; SHA-1/224/256/384/512 at 64 B and 1 MB; HMAC over each at 64 B and 1 MB; HKDF; PBKDF2 (SHA-1 ×1000 for 20
and 66 bytes, SHA-256); scrypt (2¹⁴, 8, 1 and 4); P-256 and P-384 key generation, public-key derivation, ECDH, sign,
verify, key parsing (raw, X9.63, DER, PEM); RSA-2048/3072/4096 PKCS #1 v1.5 and PSS verification and key parsing; HPKE
seal and open; TLS 1.3 key schedule and record seal and open; X.509 parse, read, and signature check; PEM and DER.
Excluded: AES-CBC decryption (Native7z's own code, not BytesCrypto; in the report).

## Progress

- **Phase 0, done.** The cause: no source change but access levels (`Residue` and the moduli became `package` on
  11-25); the ladder, with point doubling and addition inlined into it, grew past the inliner's budget, and
  `InlineArray`'s index check (`specialized InlineArray<>._checkIndex`) stayed a call at 5,383 sites, so even
  constant-index checks didn't fold. `JacobianPoint.doubled` and `addingDistinct(_:)` are `@inline(never)` now: each is
  small enough that its field arithmetic folds its checks; `Tools/calls --callee _checkIndex` finds none in BytesCrypto.
  `CryptoTiming`, per operation: P-256 ECDH 1.94 M → 0.816 M instructions (488 K → 237 K cycles), P-384 ECDH 7.91 M →
  2.95 M (1.62 M → 0.83 M cycles), P-256 signing 2.01 M → 0.89 M, P-384 signing 8.23 M → 3.24 M; back to `ecc-final`'s
  counts (0.818 M, 2.95 M). `ct-check` (7 secrets): P-256 ECDH and P-384 signing per key the same. BytesCryptoTests pass.
  The generator table's literal form moves to phase 3 with the comb tables.
- **Phases 1–2, done.** `Tools/test-data` sets `swift-crypto` (5.2.0 pinned) and `swift-crypto-boring` (the generator's
  checked substitutions; 180 gates; HPKE in BoringSSL's umbrella header); `CryptoComparison/` with `Contestants` (one
  method per implementation, buffers made once), 12 differential test suites (every library agrees on every primitive
  and size, damaged signatures refused by all), the benchmark rows (about 850, timing and allocation rows apart),
  `bench` (builds × reference flavor), `bench check-references` (172 swift-crypto objects, no Apple crypto),
  `MATRIX.md`, `codegen.txt` and `codegen-check`; `Tools/bench-table --pivot IMPL` (one line per row, a column per
  implementation, IMPL ÷ best other). `package` APIs used here made public (signing, PSS, SHA-224, fixed-size key
  forms). Baseline `cmp-before-optimized` in CryptoComparison/RESULTS.md: no allocations or system calls anywhere
  (nothing to win there); behind on P-256 (1.7–10.7×), short AEAD messages (1.1–5.8×), RSA (1.2–1.3×; key parsing
  21–69× from R² at parse), 1 MB AES-CTR and SHA-1/224/256 (1.08–1.22×); ahead on P-384, the KDFs, parsing.
  Codegen: every hot loop has its instructions; verification's lazy generator table (`swift_once`) the one failure, for
  phase 3. The portable builds' baselines are taken when phase 9 starts (their builds would perturb today's timings).
  The RSA rows gain "parse and verify" (BoringSSL defers R² to its first verification).
- **Phase 3, done (curves).** Per operation, `CryptoTiming` (instructions, cycles), from phase 0's end:

  | | before | after |
  |---|---|---|
  | P-256 public key | 817 K | 133 K (39.9 K cycles) |
  | P-256 signing | 890 K | 206 K (64.6 K) |
  | P-256 ECDH | 816 K (237 K cycles) | 513 K (156 K) |
  | P-256 verification | 828 K | 572 K (169 K) |
  | P-384 ECDH | 2.95 M (830 K cycles) | 2.79 M (789 K) |

  What did it, in order: the generator's fixed-base comb (37 signed 7-bit windows × 64 affine entries, literal tables
  in `ECGeneratorTables.swift` from `swift run CryptoTables`, a mixed addition per window, no doublings; the
  verification table literal too, so no `swift_once`); the comb's table scan in NEON (128-bit loads ANDed with a
  `cmeq` mask, 14 instructions an entry); `P256Field`, P-256's field as its own type (SOS product with p's shape,
  −p⁻¹ = 1); its subtraction's borrows as overflow-reporting subtractions (UInt128's bit 127 compiled to five
  instructions a limb instead of one `sbcs`; −13% of ECDH's instructions); inversion by p − 2's addition chain (255
  squarings, 12 products, against the window power's ~78 products); the product in C for the optimized build
  (`bytes_p256_multiply`, clang's carry builtins: −12% of ECDH's cycles; the portable builds keep the Swift product);
  the ladder on signed 5-bit windows (52 additions instead of 64: −5%); hedged signing's 32 random bytes in four
  64-bit draws. Measured and rejected: a dedicated square in Swift and in C (fewer instructions, more cycles: the
  doubling's shifts are serial), the reduction's carries folded into one chain or deferred to the end, m·p₃ by shifts,
  CIOS in C (721 K instructions, 215 K cycles an ECDH). Tests: the comb against CryptoKit over edge scalars; the
  ladder over the same for both curves (P-384's ~600 in a bulk suite); `P256Field` against the generic `Residue` at
  the carry chains' edges (it caught a dropped carry the random-element test passed). `ct-check`: public key, signing
  per key and per nonce, ECDH on both curves, the same for every secret. Codegen check: the comb's scan added
  (`cmeq.2d`, `and.16b`, `orr.16b`, no calls); no `swift_once` left.
- **Phase 4, done (RSA).** Keys hold no R² mod n: verification takes the signature into Montgomery form by long
  division (`RSAModulus.toMontgomery`: normalized, a quotient digit per limb from Möller and Granlund's 2-by-1 with a
  reciprocal, Knuth's D3 correction, add-back), costing what the Montgomery product with R² did. Key parsing 6.4–22 µs →
  0.12–0.15 µs (0.42–0.47× BoringSSL, which defers R² to the first verification); making a 2048-bit key from n and e,
  891 instructions. Verification unchanged (1.23–1.31× BoringSSL); parse-and-verify 1.07–1.12×. The products are
  where the rest is: 7 instructions a product in the inner loops, and about 125 a column around them (the column
  state's register moves), 9.6 a product in all against BoringSSL's 6.2 (its `armv8-mont` assembly). Measured and
  rejected: the square's cross and reduction products in one loop (7.7 a product, the columns' work unchanged); CIOS
  in plain C (clang -O3: 5,474 cycles and 26 K instructions a 2048-bit product, twice ours). `CryptoTiming` gained
  `rsa2048-public`, `rsa4096-public`, `rsa2048-key` (293 K instructions, 52.5 K cycles; 1.02 M, 186 K; 891, 132). Tests:
  the raw public operation (`RSA.PublicKey.publicOperation`, package) against Security's `rsaEncryptionRaw` on
  normalized and unnormalized moduli, fewer significant limbs than the arithmetic's, and values reaching the
  division's add-back (disabling it fails the test).
- **Phase 5, measured, nothing to change without assembly (hashes).** SHA-256 over 1 MB takes 92.8 cycles a block
  (`CryptoTiming sha256-1mb`) against the libraries' ~82–83, with 100 instructions a block against BoringSSL's 116.
  `Tools/cpu-probe insn sha`: `sha256h` has 4 cycles of latency, one every 2 cycles. The difference is register
  assignment: LLVM ties the destructive `sha256h` to a fresh copy of abcd, so the hash runs on a just-copied register
  every quad; BoringSSL copies abcd for `sha256h2`'s source and runs both in place. A C probe with that assignment
  pinned by inline assembly: 85.1 cycles a block against 93.4 for the same C without it. Reordering in Swift (BoringSSL's
  instruction order exactly, or `sha256h2` first) changed nothing. SHA-1 likewise (89 against ~82); SHA-384/512 at
  parity. The fix is a three-instruction inline-assembly helper in CBytesCrypto, which this repository doesn't write:
  left for the user (report). HMAC and the KDFs already lead.
- **Phase 6 (AEADs), done as far as it goes.** AES-GCM below 128 bytes and every message's tail: J₀ and the tail's
  counter blocks encrypted in one interleaved pass (2, 4, 6, or 9 blocks), GHASH over the tail and the lengths block
  aggregated against H¹…H⁹ with one reduction, the AAD's remainder likewise, the tag from vectors, J₀ built from two
  loads, and a partial block read by overlapping loads (a 13-byte TLS header was inserted into a vector a byte at a
  time: a chain of lane inserts). 64-byte seal 0.29 → 0.155 µs (BoringSSL 0.063), 1,350 B 0.82 → 0.42 µs; 1 MB and 16
  KB unchanged (0.90–1.14). What's left at short sizes: 12.8% of cycles discarded to mispredictions (`Tools/counters`):
  loops whose trip counts differ between the AAD and the tail. ChaCha20-Poly1305: Poly1305's key, padded blocks, and tag
  without byte loops; up to 192 bytes, the key and the keystream in one 4-block vector pass; an empty message keeps a
  scalar key block (0.12 µs, BoringSSL 0.21: the vector pass's chain is longer than four scalar quarter rounds); the
  tail under 256 bytes in one vector pass. 64-byte seal 0.376 → 0.31 µs (BoringSSL 0.25), instructions 4,874 → 2,350.
  AES-CTR at 1 MB (4.4 cycles a block against CommonCrypto's 3.8) not reached. Tests: GCM long AAD (eight-block groups
  and the aggregated rest) with messages around the tail's sizes, against CryptoKit; ChaCha's 0–600-byte sweep covers
  the new boundaries.
- **Phase 8, done for the ciphers (multi-core).** `ParallelCiphers.swift`: `AES.counterMode(_:counter:lanes:)`,
  `AESGCM.seal/open(…, lanes:)`, `ChaCha20Poly1305.seal/open(…, lanes:)`, `ParallelCiphers.defaultLanes` (the
  performance cores), at most 32 lanes, at least 64 KiB a lane (shorter messages run serially). One chunk per lane,
  whole batches but the last; each lane runs the serial stitched code with its counter advanced
  (`AES.Counter.advance(by:)`, every layout) and its MAC from zero; the partial MACs combine in order: GHASH y ← y·Hᴸ ⊕ g,
  Poly1305 h ← h·rᴸ + g mod 2¹³⁰ − 5 (a general product in 26-bit limbs, `Poly1305.multiply`, since rᴸ isn't clamped). A
  forged tag restores the whole ciphertext on the lanes. On 8 performance cores (`cmp-phase8-lanes`): 1 MB AES-128-GCM seal
  171 → 75 µs, ChaCha20-Poly1305 549 → 162 µs, AES-128-CTR 90 → 60 µs; 16 MB 424 µs, 1,214 µs, 255 µs (6.4×, 7.2×,
  5.6× the serial forms). Tests (`ParallelCiphersTests`, bulk to 4 MB and 32 lanes): every form against its serial one,
  ciphertext, tag, and the counter state left (every layout from just below its wrap, then continued), forged tags
  restoring the ciphertext, and `Poly1305.multiply` against schoolbook arithmetic at the limbs' extremes (the
  whole-message tests missed a dropped carry that this caught). Not done: batch hashing across messages and PBKDF2's
  blocks in parallel (report).
- **Phase 9, done for AES, GHASH and SHA (portable builds).** Against BoringSSL's portable C (`NoAsm`; baselines
  `cmp-portable-noasm`, then `-aes2`, `-sha`): the curves, RSA, ChaCha20-Poly1305 and HKDF were already ahead. AES was
  14.5× behind (field inversion per byte on 16 lanes, 85 ms a megabyte): now `AESBitsliced.swift`, BearSSL's `aes_ct64`
  (four blocks in eight 64-bit planes, Boyar and Peralta's S-box circuit), the round keys bitsliced once in the key,
  counter mode four blocks at a time: AES-128-CTR 1 MB 85 → 4.3 ms (BoringSSL 5.7), AES-128-GCM 1 MB 94 → 5.7 ms (7.9),
  64-byte seal 7.4 → 0.74 µs (1.07). (The first version held the planes in an `InlineArray` and ran 22 ms: 33 `memcpy`
  calls a batch; as a struct's fields they stay in registers.) GHASH: BearSSL's `ghash_ctmul64`
  (`FieldElement.multiplyByIntegerProducts`) instead of the bit-serial product. SHA-1 and SHA-256: rounds renamed rather
  than shifted (five and eight at a time), SHA-256's schedule in a first pass of 16 and three of 16 with constant
  indices: SHA-1 2,163 → 1,858 µs (BoringSSL 1,542), SHA-256 3,195 → 3,131 (2,904). Tests: the bitsliced cipher against
  FIPS 197 in each block position and against the field-arithmetic one on 600 random keys and blocks; the integer-product
  GHASH against the bit-serial one, random and every single-bit input; both portable builds' full crypto suites (142).
- **Phases 10–11, done (reviews and the final run).** Three adversarial reviews (BytesCrypto, its tests, the
  benchmarks); the real findings fixed (contests poisoned before each run, BoringSSL's harness mallocs out of its CTR and
  HPKE rows, `bench optimized` keeping the default traits, RSA keys' `==`, GCM's message limit, key candidates wiped,
  `codegen-check`'s `none` verdicts, MATRIX.md's claims), the rest in the report. Final baseline `cmp-final-optimized`
  (CryptoComparison/RESULTS.md): the fix to BoringSSL's CTR row uncovered a new gap, AES-CTR at 1 KB (2.6×).

## Risks

- BoringSSL's assembly is a high bar for Swift; where Swift's codegen is the limit (carry chains, register allocation in
  unrolled loops), the record says so with the machine code, and the C-free `Builtin` path is the only lever short of
  writing assembly, which this repository doesn't do.
- Large generated tables raise binary size (about 150 KB for P-256, about 230 KB for P-384): recorded.
- The patched swift-crypto may drift from upstream behavior; the differential tests catch wrong results on our side,
  not theirs.
- Multi-core variants change no single-core result; their thresholds are measured, and they never start threads for
  small inputs.
