# CryptoComparison: BytesCrypto against CryptoKit, Security, CommonCrypto, BoringSSL, and swift-crypto

M1 Max, macOS 27.2, Xcode 27.3 (Swift 6.4.4), idle machine, unless a section says otherwise. How rows are judged:
"Method" below; what each phase changed: its section. Which implementations each row has: `MATRIX.md`. Read a
baseline as one line per row with `Tools/bench-table CryptoComparison --pivot Bytes --metric 'wall clock' --filter '^(?!Allocations)' NAME`
(the last column is Bytes ÷ the best other: below 1 is a win).

```sh
Tools/test-data fetch swift-crypto-boring     # swift-crypto 5.4.0 patched onto BoringSSL (once)
CryptoComparison/bench baseline update NAME --no-progress                 # optimized Bytes, BoringSSL's assembly
CryptoComparison/bench portable --reference noasm baseline update NAME …  # portable Bytes, BoringSSL's portable C
CryptoComparison/bench check-references                                   # swift-crypto calls no Apple crypto
```

## Method (2026-11-28)

The goal: every BytesCrypto primitive against CryptoKit, Security/CommonCrypto, BoringSSL's C API, and swift-crypto on
BoringSSL, the optimized build fastest, the portable builds' cost shown. Decisions, and the review measurements behind
them (M1 Max):

- **Rows**: `"<primitive> <size> [core|API]: <implementation>"`. Core rows: keys set up outside the loop, the caller's
  output buffer, digests given, raw signatures; API rows: each library's natural one-shot call. `Bytes N cores` and
  `Bytes batch` rows are compared only with themselves and the single-core row. Timing rows (wall, instructions, CPU,
  throughput) and separate single-threaded `Allocations:` rows, because the malloc interposer costs ~10% and shifts
  instructions, and `syscalls` is process-wide on Darwin (GCD wakeups count). Multi-core rows are exempt from
  instructions, CPU, and system calls. Each row's result is checked in `setup:` against another implementation's.
- **What "beat" means**: Bytes' p50 wall time below every competitor's beyond the run's noise (one interleaved run, idle
  M1 Max; within 5% is a tie, and a tie is not a win), and mallocs and system calls (in their single-threaded rows) no
  more than any competitor's. Instructions are a target only against Bytes' own earlier builds, and a diagnostic across
  libraries (SHA-224: fewer instructions, slower). Where a hardware unit bounds every implementation, equal is the
  ceiling, shown with `Tools/counters`, not assumed. A row without a competitor isn't counted as won.
- **The reference is test data**: `Tools/test-data`'s `swift-crypto-boring`, swift-crypto 5.4.0 (5.2.0 until 2026-12-27) patched (BoringSSL
  linked on Darwin; the `canImport(CryptoKit)` and `canImport(CommonCrypto)` gates behind `CRYPTO_FORCE_BORINGSSL`;
  `CCryptoBoringSSL` a product; a `NoAsm` trait defining `OPENSSL_NO_ASM`). Unpatched, `Crypto` re-exports CryptoKit
  on Darwin, and its PBKDF2 used CommonCrypto and refuses under 210,000 rounds (the rows use `unsafeUncheckedRounds:`).
  `bench check-references` checks every product's undefined symbols (172 swift-crypto objects, no Apple crypto).
- **Flavors**: every Bytes build runs against BoringSSL's assembly; the portable builds also run against `NoAsm`, the
  bar they must beat (probed: `EVP_has_aes_hardware` 0, AES-128-GCM 1 MB 155 → 8,276 µs, P-256 sign 17 → 67 µs).
  CryptoKit, Security, and CommonCrypto keep the hardware's code in every build.
- **Machine code checked**: `Bytes/codegen-gates.tsv`, run by `Tools/codegen-gates Bytes` (here as `codegen.txt` and
  `codegen-check` until 2026-12-21), with the constant-time counts in `Bytes/ct-gates.tsv` (`Tools/ct-check --gates`):
  each hot loop's `Tools/loops --require`
  (`aese`/`aesmc` pairs, `pmull`, `sha256h`, `sha512h`, `sha1c`, vector arithmetic for ChaCha20 and Salsa20, `umulh`/`mul` with `adcs`)
  and `--forbid` (calls, retains, `swift_once`, unspecialized generics).
- **Constant time stays the rule**: new tables on secrets are read by scanning; new paths pass `Tools/ct-check` with a
  positive control and `Tools/calls --branches`, under DIT; variable time only on public data (verification, RSA's
  public exponent), documented at the site.
- **The C shims stay**: they're `always_inline`, so `Builtin` intrinsics would gain nothing, C stays for DIT anyway, and
  the `sha512h`/`eor3` builtins crash the compiler for iOS-family targets.
- **Out of scope**: AES-CBC decryption (Native7z's own code, not BytesCrypto); batch ECDSA verification (no algebraic
  batch for ECDSA).

## 2026-11-28: phase 0, the curves' 2.4× regression

Found before the baseline: P-256 ECDH 818 K → 1,943 K instructions between `ecc-final` and `api-before`, P-384
2.95 M → 7.91 M, HPKE open 849 K → 1,970 K, verification unchanged. No source change but access levels (`Residue` and
the moduli became `package` on 11-25): the ladder, with point doubling and addition inlined into it, grew past the
inliner's budget, and `InlineArray`'s index check (`specialized InlineArray<>._checkIndex`) stayed a call at 5,383
sites in `JacobianPoint.multiply`, so even constant-index checks didn't fold. `JacobianPoint.doubled` and
`addingDistinct(_:)` are `@inline(never)` now: each is small enough that its field arithmetic folds its checks;
`Tools/calls --callee _checkIndex` finds none in BytesCrypto. `CryptoTiming`, per operation: P-256 ECDH 1.94 M →
0.816 M instructions (488 K → 237 K cycles), P-384 ECDH 7.91 M → 2.95 M (1.62 M → 0.83 M cycles), P-256 signing
2.01 M → 0.89 M, P-384 signing 8.23 M → 3.24 M: back to `ecc-final`'s counts. `ct-check` (7 secrets): P-256 ECDH and
P-384 signing per key the same.

## 2026-11-28: the starting point (baseline `cmp-before-optimized`: optimized Bytes, BoringSSL with assembly)

Taken after phase 0 (the curves' 2.4× regression fixed). Medians; time per operation.

**Allocations and system calls**: Bytes makes none on every row but PEM parsing (3, the others 27–38) and scrypt on 4
lanes (7 mallocs, 6 system calls; no competitor). CryptoKit's AEADs allocate 26–32 times a message, swift-crypto's 4–9;
BoringSSL's X.509 parse 178–208; Security's key generation 24,000–36,000 mallocs and 45 system calls. Nothing to win
there: the work is time.

**Ahead already** (Bytes ÷ best other below 1): P-384 everything (ECDH 0.81, signing 0.86–0.88, verification 0.78,
key generation 0.84), PBKDF2 (0.73–0.80), scrypt (0.78–0.80), HKDF (0.67), HMAC and SHA-256/224 at 64 B (0.67–0.93),
ChaCha20-Poly1305 at 16 KB and 1 MB (0.80–0.89) and at 0 B, AES-128-GCM open at 1 MB and 16 KB (0.90–0.92), AES-CTR at
1 KB (0.97), X.509 parse (0.12–0.24, Security the next), P-256 key DER and PEM parsing (0.39, 0.09), X.509's P-384
self-signature (0.67).

**Behind**, by how far:

| Row | Bytes | Best other | Ratio | Instructions (Bytes / best) |
|---|---:|---:|---:|---|
| P-256 public key from private | 74 µs | BoringSSL 6.9 µs | 10.7 | 817 K / 89 K |
| P-256 key generation | 75 µs | BoringSSL 7.3 µs | 10.3 | 836 K / 90 K |
| P-256 sign | 83 µs | BoringSSL 16 µs | 5.2 | 916 K / 160 K |
| P-256 ECDH | 74 µs | BoringSSL 39 µs | 1.9 | 816 K / 477 K |
| P-256 verify | 69 µs | BoringSSL 41 µs | 1.7 | 828 K / 516 K |
| HPKE P-256 seal / open | 153 / 77 µs | BoringSSL 55 / 54 µs | 2.8 / 1.4 | |
| AES-GCM 0–1,373 B | 108–824 ns | BoringSSL 47–328 ns | 2.0–5.8 | 64 B: 2,867 / 1,037 |
| AES-GCM 16 KB, 1 MB | | BoringSSL | 0.92–1.19 | equal |
| ChaCha20-Poly1305 16–1,373 B | 315–1,522 ns | BoringSSL 221–1,222 ns | 1.08–1.56 | 64 B: 4,874 / 1,819 |
| RSA verify 2048/3072/4096 | 16 / 32 / 55 µs | BoringSSL 12 / 26 / 45 µs | 1.22–1.33 | 292 K / 190 K |
| RSA public key parse | 6.4–22 µs | BoringSSL 0.3 µs | 21–69 | Bytes computes R² mod n at parse; BoringSSL defers it to the first verification (cached in its key) |
| AES-CTR 1 MB | 90 / 131 µs | CommonCrypto 78 / 107 µs | 1.15 / 1.22 | 1.62 M / 1.67 M |
| SHA-1, SHA-224, SHA-256 1 MB (and their HMACs) | 461–474 µs | 423–429 µs | 1.08–1.12 | 1.64 M / 1.90 M |
| X.509 parse and check ACCVRAIZ1 (an RSA-4096 signature) | 78 µs | BoringSSL 59 µs | 1.32 | |

Where the gaps come from (to be confirmed per phase):

- **P-256**: BoringSSL's `ecp_nistz256` (assembly field arithmetic, and the generator's comb tables for key generation
  and signing). Our P-384, the same Swift, is ahead of everyone: the field code is competitive; P-256 needs the tables
  and a closer look at its 4-limb field.
- **Short AEAD messages**: per-block work runs one block at a time (the general `encrypt`, the counter's layout switch,
  a GHASH multiply and reduction per block); about 350 instructions a block against BoringSSL's ~70.
- **RSA**: 1.5× BoringSSL's instructions for the same 17 Montgomery products.
- **1 MB hashing and CTR**: fewer instructions than everyone, slower in time: scheduling against the instructions'
  latencies.

The harness (phases 1–2): `Contestants` (one method per implementation, buffers made once), 12 differential test
suites (every library agrees on every primitive and size, damaged signatures refused by all), about 850 rows, `bench`
(builds × reference flavor), `MATRIX.md`, `codegen.txt` and `codegen-check`, `Tools/bench-table --pivot IMPL`;
`package` APIs used here made public (signing, PSS, SHA-224, fixed-size key forms). Codegen at this baseline: every hot
loop has its instructions; verification's lazy generator table (`swift_once`) the one failure, for phase 3. The RSA
rows gained "parse and verify" (BoringSSL defers R² to its first verification).

## 2026-11-28: phase 3, the curves (baseline `cmp-phase3-curves`)

`CryptoTiming`, per operation (instructions, cycles), from phase 0's end:

| | before | after |
|---|---|---|
| P-256 public key | 817 K | 133 K (39.9 K cycles) |
| P-256 signing | 890 K | 206 K (64.6 K) |
| P-256 ECDH | 816 K (237 K cycles) | 513 K (156 K) |
| P-256 verification | 828 K | 572 K (169 K) |
| P-384 ECDH | 2.95 M (830 K cycles) | 2.79 M (789 K) |

What did it, in order: the generator's fixed-base comb (37 signed 7-bit windows × 64 affine entries, literal tables in
`ECGeneratorTables.swift` from `swift run CryptoTables`, a mixed addition per window, no doublings; the verification
table literal too, so no `swift_once`: an 18,944-entry literal compiles in 1.3 s into `__DATA,__const`); the comb's
table scan in NEON (128-bit loads ANDed with a `cmeq` mask, 14 instructions an entry); `P256Field`, P-256's field as its
own type (SOS product with p's shape, −p⁻¹ = 1); its subtraction's borrows as overflow-reporting subtractions (UInt128's
bit 127 compiled to five instructions a limb instead of one `sbcs`; −13% of ECDH's instructions); inversion by p − 2's
addition chain (255 squarings, 12 products, against the window power's ~78 products); the product in C for the
optimized build (`bytes_p256_multiply`, clang's carry builtins: −12% of ECDH's cycles; the portable builds keep the
Swift product; the C copy was removed 2026-12-12, when Swift's product on `Builtin`'s overflow intrinsics matched
it); the ladder on signed 5-bit windows (52 additions instead of 64: −5%); hedged signing's 32 random bytes in four 64-bit draws (32 single-byte draws took 1.27 µs, 7% of BoringSSL's whole
signature; four `UInt64` draws: 0.15 µs). Measured and rejected: a dedicated square in Swift and in C (fewer
instructions, more cycles: the doubling's shifts are serial), the reduction's carries folded into one chain or deferred
to the end, m·p₃ by shifts, CIOS in C (721 K instructions, 215 K cycles an ECDH). Tests: the comb against CryptoKit over
edge scalars; the ladder over the same for both curves (P-384's ~600 in a bulk suite); `P256Field` against the generic
`Residue` at the carry chains' edges (it caught a dropped carry the random-element test passed). `ct-check`: public
key, signing per key and per nonce, ECDH on both curves, the same for every secret. Codegen check: the comb's scan
added (`cmeq.2d`, `and.16b`, `orr.16b`, no calls); no `swift_once` left.

Time per operation in µs; Bytes ÷ best other.

| Row | Before | Bytes | BoringSSL | swift-crypto | CryptoKit | Security | Ratio |
|---|---:|---:|---:|---:|---:|---:|---:|
| P-256 key generation | 75 | 12 | 7.4 | 149 | 348 | 2,747 | 1.63 |
| P-256 public key from private | 74 | 12 | 6.9 | 12 | 120 | (6 µs: copied, not derived; row dropped) | 1.74 |
| P-256 sign digest / message | 83 | 21 / 20 | 16 / 16 | 17 / 17 | 122 | 123 | 1.31 / 1.25 |
| P-256 ECDH | 74 | 49 | 39 | 40 | 116 | 115 | 1.26 |
| P-256 verify digest / message | 69 | 50 / 50 | 41 / 41 | 42 / 43 | 112 | 114 | 1.22 |
| HPKE P-256 seal / open 32 B | 153 / 77 | 65 / 52 | 55 / 54 | 134 / 62 | 490 / 132 | — | 1.18 / 0.96 |
| P-384 ECDH | 259 | 249 | 336 | 337 | 317 | 320 | 0.79 |
| P-384 key generation | 258 | 254 | 319 | 2,694 | 965 | 5,279 | 0.80 |
| P-384 sign digest / message | 284 | 277 / 284 | 363 / 381 | 385 / 365 | 328 / 347 | 336 / 331 | 0.84 / 0.86 |
| P-384 verify digest / message | 247 / 251 | 245 / 252 | 367 / 360 | 359 / 364 | 327 / 330 | 317 / 322 | 0.77 / 0.78 |

P-256 went from 1.7–10.7× BoringSSL's assembly to 1.22–1.74×; P-384 stays ahead of everyone. HPKE open is ahead.
The rest of P-256's gap is the field product: about 35 cycles in C with clang's carry builtins (the optimized build;
Swift's own was 12% slower an ECDH) against `ecp_nistz256`'s hand-scheduled assembly. Allocations and system calls:
none, as before.

## 2026-11-28: phase 4, RSA (baseline `cmp-phase4-rsa-division`)

Time per operation in µs; Bytes ÷ best other (BoringSSL in every row; swift-crypto on BoringSSL next).

| Row | Before | Bytes | BoringSSL | swift-crypto | Security | Ratio |
|---|---:|---:|---:|---:|---:|---:|
| RSA-2048 / 3072 / 4096 public key parse | 6.4 / 13 / 22 | 0.124 / 0.133 / 0.145 | 0.295 / 0.302 / 0.322 | 2.3 | 6.9 / 11 / 17 | 0.42 / 0.44 / 0.45 |
| RSA-2048 / 3072 / 4096 verify PKCS #1 v1.5 | 16 / 32 / 55 | 16 / 33 / 59 | 13 / 26 / 45 | 13 / 27 / 45 | 184 / 416 / 651 | 1.23 / 1.27 / 1.31 |
| RSA-2048 / 3072 / 4096 verify PSS | 17 / 35 / 56 | 17 / 34 / 58 | 13 / 27 / 47 | 13 / 28 / 47 | 191 / 428 / 668 | 1.31 / 1.26 / 1.23 |
| RSA-2048 / 3072 / 4096 parse and verify | — | 16 / 34 / 58 | 15 / 31 / 52 | 17 / 33 / 54 | 28 / 56 / 92 | 1.07 / 1.10 / 1.12 |

Parsing no longer computes R² mod n (verification enters Montgomery form by division instead), so a key costs 0.12 µs
and parse-and-verify, the common case, is within 7–12% of BoringSSL. Verification's own gap is BoringSSL's assembly
Montgomery products: 189 K instructions against our 288 K at 2048 bits; our Swift product scanning is already twice
as fast as the same arithmetic in plain C.

Only public-key operations (e = 65537 is 16 squarings and one multiplication), so no branch-free subtraction is needed.
Keys hold no R² mod n: verification takes the signature into Montgomery form by long division
(`RSAModulus.toMontgomery`: normalized, a quotient digit per limb from Möller and Granlund's 2-by-1 with a reciprocal,
Knuth's D3 correction, add-back), costing what the Montgomery product with R² did; making a 2048-bit key from n and e
takes 891 instructions. The products are where the rest is: 7 instructions a product in the inner loops, and about 125
a column around them (the column state's register moves), 9.6 a product in all against BoringSSL's 6.2 (its
`armv8-mont` assembly). Measured and rejected: the square's cross and reduction products in one loop (7.7 a product,
the columns' work unchanged); CIOS in plain C (clang -O3: 5,474 cycles and 26 K instructions a 2048-bit product, twice
ours). `CryptoTiming` gained `rsa2048-public`, `rsa4096-public`, `rsa2048-key` (293 K instructions, 52.5 K cycles;
1.02 M, 186 K; 891, 132). Tests: the raw public operation (`RSA.PublicKey.publicOperation`, package) against
Security's `rsaEncryptionRaw` on normalized and unnormalized moduli, fewer significant limbs than the arithmetic's, and
values reaching the division's add-back (disabling it fails the test).

## 2026-11-28: phase 5, the hashes (measured; nothing to change without assembly)

SHA-256 over 1 MB takes 92.8 cycles a block (`CryptoTiming sha256-1mb`) against the libraries' ~82–83, with 100
instructions a block against BoringSSL's 116. `Tools/cpu-probe insn sha`: `sha256h` has 4 cycles of latency, one every
2 cycles. The difference is register assignment: LLVM ties the destructive `sha256h` to a fresh copy of abcd, so the
hash runs on a just-copied register every quad; BoringSSL copies abcd for `sha256h2`'s source and runs both in place. A
C probe with that assignment pinned by inline assembly: 85.1 cycles a block against 93.4 for the same C without it.
Reordering in Swift (BoringSSL's instruction order exactly, or `sha256h2` first) changed nothing. SHA-1 likewise (89
against ~82); SHA-384/512 at parity. The fix is a three-instruction inline-assembly helper in CBytesCrypto, which this
repository doesn't write: left for the user ("Left open" below). HMAC and the KDFs already lead.

## 2026-11-28: phase 6, the AEADs (baseline `cmp-phase6-aead`)

Time in µs; best other is BoringSSL in every row.

| Row | Before | Bytes | BoringSSL | Ratio |
|---|---:|---:|---:|---:|
| AES-128-GCM seal 0 / 16 / 64 B | 0.108–0.29 | 0.104 / 0.114 / 0.155 | 0.046 / 0.057 / 0.063 | 2.0–2.5 |
| AES-128-GCM seal 1,350 / 1,373 B | 0.82 | 0.416 / 0.432 | 0.262 / 0.269 | 1.59 / 1.61 |
| AES-128-GCM open 1,350 / 1,373 B | | 0.365 / 0.392 | 0.287 / 0.297 | 1.27 / 1.32 |
| AES-128-GCM 16 KB, 1 MB | | | | 0.90–1.14 (unchanged) |
| ChaCha20-Poly1305 seal 0 B | 0.183 | 0.12 (`CryptoTiming`) | 0.209 | 0.57 |
| ChaCha20-Poly1305 seal 64 B | 0.376 | 0.31 | 0.25 | 1.24 |
| ChaCha20-Poly1305 16 KB, 1 MB | | | | 0.84–0.90 |

GCM's short messages and tails: J₀ and the tail's counter blocks in one interleaved AES pass, the tail's GHASH and the
lengths block against H¹…H⁹ with one reduction, the TLS header read by overlapping loads. What's left below 64 bytes is
mispredicted loop exits (12.8% of cycles discarded): the AAD's and the tail's loops run different trip counts.
ChaCha20-Poly1305: one 4-block vector pass for the key and up to 192 bytes, a scalar key block for empty messages.

In detail: J₀ and the tail's counter blocks encrypted in one interleaved pass (2, 4, 6, or 9 blocks), GHASH over the
tail and the lengths block aggregated against H¹…H⁹ with one reduction, the AAD's remainder likewise, the tag from
vectors, J₀ built from two loads, and a partial block read by overlapping loads (a 13-byte TLS header was inserted into
a vector a byte at a time: a chain of lane inserts). ChaCha20-Poly1305: Poly1305's key, padded blocks, and tag without
byte loops; an empty message keeps a scalar key block (the vector pass's chain is longer than four scalar quarter
rounds); the tail under 256 bytes in one vector pass. 64-byte seal 0.376 → 0.31 µs (BoringSSL 0.25), instructions
4,874 → 2,350. AES-CTR at 1 MB (4.4 cycles a block against CommonCrypto's 3.8) not reached. Tests: GCM long AAD
(eight-block groups and the aggregated rest) with messages around the tail's sizes, against CryptoKit; ChaCha's
0–600-byte sweep covers the new boundaries. scrypt and phase 7's composites (HPKE, TLS, X.509, DER, PEM: allocation and
copy counts) had no recorded work in this round.

## 2026-11-28: phase 8, multi-core (baseline `cmp-phase8-lanes`, 8 lanes: the M1 Max's performance cores)

| Row | Serial | 8 lanes | Speed-up |
|---|---:|---:|---:|
| AES-128-GCM seal 1 MB / 16 MB | 171 µs / ~2,740 | 75 / 424 | 2.3 / 6.4 |
| AES-256-GCM seal 1 MB / 16 MB | 209 / ~3,340 | 82 / 499 | 2.5 / 6.7 |
| ChaCha20-Poly1305 seal 1 MB / 16 MB | 549 / ~8,780 | 162 / 1,214 | 3.4 / 7.2 |
| AES-128-CTR 1 MB / 16 MB | 90 / ~1,440 | 60 / 255 | 1.5 / 5.6 |

(16 MB serial times are 16 × the 1 MB rows.) No other library has a multi-core form; every one's serial 1 MB time is
above Bytes' 8-lane one, by 1.3× (CommonCrypto's AES-128-CTR, 78 µs against 60) to about 10× (CryptoKit's
ChaCha20-Poly1305). (Corrected 2026-11-29: this said 2–11×.) The open rows include each run's restoring copy of the ciphertext (16 MB of it),
which every open row pays.

The design (`ParallelCiphers.swift`): `AES.counterMode(_:counter:lanes:)`, `AESGCM.seal/open(…, lanes:)`,
`ChaCha20Poly1305.seal/open(…, lanes:)`, `ParallelCiphers.defaultLanes` (the performance cores), at most 32 lanes, at
least 64 KiB a lane (shorter messages run serially). One chunk per lane, whole batches but the last; each lane runs the
serial stitched code with its counter advanced (`AES.Counter.advance(by:)`, every layout; GCM's 32-bit wrap and its
2³⁶−32-byte limit checked once) and its MAC from zero; the partial MACs combine in order: GHASH y ← y·Hᴸ ⊕ g, Poly1305
h ← h·rᴸ + g mod 2¹³⁰ − 5 (a general product in 26-bit limbs, `Poly1305.multiply`, since rᴸ isn't clamped). A forged
tag restores the whole ciphertext on the lanes, and nothing is released before the check. Tests
(`ParallelCiphersTests`, bulk to 4 MB and 32 lanes): every form against its serial one, ciphertext, tag, and the
counter state left (every layout from just below its wrap, then continued), forged tags restoring the ciphertext, and
`Poly1305.multiply` against schoolbook arithmetic at the limbs' extremes (the whole-message tests missed a dropped carry
that this caught). Not done: batch hashing across messages and PBKDF2's blocks in parallel ("Left open").

## 2026-11-28: phase 9, the portable builds (portable Bytes against BoringSSL's portable C, `NoAsm`)

Baselines `cmp-portable-noasm` (before), `cmp-portable-noasm-aes2` and `-sha` (after). Time per operation; BoringSSL
`NoAsm` is the bar (CommonCrypto and CryptoKit keep their assembly in every row).

| Row | Before | Bytes | BoringSSL NoAsm | Ratio |
|---|---:|---:|---:|---:|
| AES-128-CTR 1 MB | 85 ms | 4.3 ms | 5.7 ms | 0.76 |
| AES-128-GCM seal 1 MB | 94 ms | 5.7 ms | 7.9 ms | 0.73 |
| AES-128-GCM seal 64 B | 7.4 µs | 0.74 µs | 1.07 µs | 0.69 |
| AES-256-GCM seal 1 MB | | 7.4 ms | 10 ms | 0.74 |
| ChaCha20-Poly1305 seal 1 MB | | 555 µs | 3,099 µs | 0.18 |
| P-256 ECDH / sign / public key | | 55 / 27 / 14 µs | 75 / 65 / 33 | 0.73 / 0.42 / 0.42 |
| RSA-2048 verify | | 16 µs | 20 µs | 0.80 |
| SHA-1 1 MB | 2,163 µs | 1,858 | 1,542 | 1.20 |
| SHA-256 1 MB | 3,195 µs | 3,131 | 2,904 | 1.08 |
| SHA-512 1 MB | | 1,890 | 1,795 | 1.05 |

Portable AES is BearSSL's `aes_ct64` bitsliced cipher, GHASH its `ghash_ctmul64`; the hashes are the remaining gap
(Swift's codegen of the unrolled rounds against BoringSSL's C).

The curves, RSA, ChaCha20-Poly1305 and HKDF were already ahead. AES was 14.5× behind (field inversion per byte on 16
lanes, 85 ms a megabyte): now `AESBitsliced.swift`, four blocks in eight 64-bit planes with Boyar and Peralta's S-box
circuit, the round keys bitsliced once in the key, counter mode four blocks at a time. (The first version held the
planes in an `InlineArray` and ran 22 ms: 33 `memcpy` calls a batch; as a struct's fields they stay in registers.)
GHASH: `FieldElement.multiplyByIntegerProducts` instead of the bit-serial product. SHA-1 and SHA-256: rounds renamed
rather than shifted (five and eight at a time), SHA-256's schedule in a first pass of 16 and three of 16 with constant
indices. Tests: the bitsliced cipher against FIPS 197 in each block position and against the field-arithmetic one on
600 random keys and blocks; the integer-product GHASH against the bit-serial one, random and every single-bit input;
both portable builds' full crypto suites (142).

## 2026-11-28: the final run (baseline `cmp-final-optimized`: optimized Bytes, BoringSSL with assembly)

After three adversarial reviews (BytesCrypto, its tests, the benchmarks) and their fixes: contests poisoned before
each run, BoringSSL's harness mallocs out of its CTR and HPKE rows, `bench optimized` keeping the default traits, RSA
keys' `==`, GCM's message limit, key candidates wiped, `codegen-check`'s `none` verdicts, MATRIX.md's claims. Bytes ÷
best other, time per operation.

**Allocations and system calls**: none on every Bytes row but PEM parsing (3; CryptoKit 27) and the threaded rows (no
allocation rows). Every competitor allocates somewhere Bytes doesn't: BoringSSL's X.509 178–236, RSA 5–27, HPKE 43–53;
CryptoKit's AEADs 26–32 a message and swift-crypto's 4–9; CryptoKit's and swift-crypto's HPKE 137–151. No Bytes row
makes a system call; Security's key generation makes 45 (P-256 and P-384).

**Ahead** (below 1): P-384 everything (0.71–0.83), PBKDF2 (0.73–0.76), scrypt (0.77–0.78), HKDF (0.65), HMAC at 64 B
(0.64–0.78), SHA-1/224/256 at 64 B (0.90–0.98), ChaCha20-Poly1305 at 0 B, 16 KB, and 1 MB (0.67–0.90), AES-128-GCM
open at 16 KB and 1 MB (0.91–0.94), X.509 parse (0.12–0.25) and its checks (0.67–0.89), key parsing (RSA 0.41–0.45,
P-256 DER 0.38, PEM 0.09), SHA-384/512 and their HMACs at 1 MB (0.99–1.00).

**Behind**:

| Row | Bytes | Best other | Ratio | Where it comes from |
|---|---:|---:|---:|---|
| P-256 sign | 21 µs | BoringSSL 16 | 1.31 | the field product: assembly against C (`bytes_p256_multiply`) |
| P-256 ECDH / verify | 49 µs | BoringSSL 39 / 42 | 1.17–1.26 | the same |
| P-256 key generation, public key | 12 µs | BoringSSL 11 | 1.09 | the same |
| HPKE seal / open | 65 / 53 µs | BoringSSL 56 / 44 | 1.16 / 1.20 | P-256 |
| RSA verify | 16 / 33 / 58 µs | BoringSSL 12 / 26 / 45 | 1.26–1.33 | Montgomery products (C against assembly); with parse 1.07–1.12 |
| AES-GCM 0–64 B | 102–169 ns | BoringSSL 45–68 | 1.8–2.6 | mispredicted loop exits, fixed setup |
| AES-GCM 1,350 B | 369–481 ns | BoringSSL 271–320 | 1.27–1.69 | seal more than open |
| AES-GCM seal 16 KB, 1 MB | | BoringSSL | 1.10–1.20 | AES-256 open 1.03–1.07 |
| ChaCha20-Poly1305 16–1,373 B | 313–1,436 ns | BoringSSL 228–1,232 | 1.03–1.38 | the vector passes' latency |
| AES-CTR 1 KB | 252 / 349 ns | BoringSSL 97 / 132 | 2.6 | new: BoringSSL's row lost its harness mallocs (was 263 ns). 1.24× the instructions, 2.6× the time: about 170 ns fixed a call, front-end bound (37% delivery, 13.5% discarded) |
| AES-CTR 1 MB | 88 / 129 µs | CommonCrypto 78 / 107 | 1.13 / 1.21 | 4.4 cycles a block against 3.8 |
| SHA-1/224/256 1 MB (and HMACs) | 455–476 µs | 423–436 | 1.07–1.13 | `sha256h`'s register assignment (inline asm) |
| SHA-384/512 64 B | 103–105 ns | BoringSSL 99–102 | 1.03–1.04 | |

The 8-lane rows match phase 8's but the 16 MB ones, which swing up to 2× between runs (AES-128-GCM open 16 MB 738 →
1,412 µs, AES-256-CTR 330 → 516): scheduling across cores and memory bandwidth, not the code.

## 2026-11-29: round 2 (baseline `cmp-round2-optimized`: optimized Bytes, BoringSSL with assembly)

Per-step counts and the review's findings: "Round 2 in detail" below. The leads came from writing and reviewing
`Bytes/CRYPTO-OPTIMIZATION.md`:
- **Round keys and GHASH powers read at constant indices.** `AES.encryptBlocks` (every short GCM message's keystream
  pass), `AES.encrypt(_:)`, and `AESGCM.absorbAggregated` indexed a stored `InlineArray` with a variable, and the
  release object copied the whole array to the stack around every round or every block hashed.
- **Counter mode's tail in one pass** of 1, 2, 4, or 8 blocks.
- **ChaCha20-Poly1305's fixed calls inlined**: `Poly1305.blocks`, `lengths`, `tag`, and `blocks4`'s capturing `place`.
- **DIT through Apple's API**: `timingsafe_enable_if_supported()`, with its speculation barrier. It costs nothing
  measurable on signing.

CryptoTiming, per operation, before → after, alternated: the 64-byte AES-128-GCM seal goes from 1,238 to 769
instructions and from 411 to 141 cycles. Cycles fell far more than instructions: the copies' stack round trips stalled
on store-to-load forwarding every round. AES-128-CTR over 1 KiB goes from 2,801 to 1,827 instructions and from 786 to
299 cycles.

Time per operation, this run (the final run's values for comparison):

| Row | Final run | Round 2 | BoringSSL | Bytes ÷ best other |
|---|---:|---:|---:|---:|
| AES-128-CTR 1 KB | 252 ns | 99 | 99 | 1.00 (was 2.60) |
| AES-256-CTR 1 KB | 349 ns | 139 | 135 | 1.03 (was 2.64) |
| AES-128-GCM seal 0 / 16 / 64 B | 102 / 114 / 154 ns | 67 / 80 / 82 | 46 / 58 / 62 | 1.46 / 1.38 / 1.32 |
| AES-128-GCM open 0 / 16 / 64 B | 107 / 112 / 153 ns | 70 / 71 / 71 | 54 / 64 / 65 | 1.30 / 1.11 / 1.09 |
| AES-256-GCM seal 0 / 64 B | 118 / 169 ns | 65 / 86 | 45 / 67 | 1.44 / 1.28 |
| AES-256-GCM open 0 / 64 B | 122 / 167 ns | 67 / 72 | 54 / 67 | 1.24 / 1.07 |
| AES-128-GCM seal / open 1,350 B | 445 / 369 ns | 354 / 287 | 259 / 288 | 1.37 / 1.00 |
| AES-256-GCM seal / open 1,350 B | 469 / 426 ns | 381 / 322 | 300 / 313 | 1.27 / 1.03 |
| ChaCha20-Poly1305 seal / open 64 B | 339 / 360 ns | 314 / 313 | 250 / 252 | 1.26 / 1.24 |
| ChaCha20-Poly1305 seal / open 0 B | 146 / 150 ns | 137 / 137 | 209 / 237 | 0.66 / 0.58 |

Every other row is within the 5–10% that separates runs (curves, RSA, hashes, KDFs, 1 MB ciphers, lanes).

**Poly1305's carries without branches** (the round's code review): the release object branched on carries of the
Poly1305 accumulator, which depends on the secret r. The whole-block loop had done so since before this round; the
round's inlining of `lengths` and `tag` added three more branches. `Poly1305.absorb` and `tag` now take every carry as a
128-bit sum's top word, and `Tools/calls --branches` on `ChaCha20Poly1305.seal`/`open` and `ChaCha20.seal`/`open`
shows no branch fed by an accumulator's `adds`: each remaining `b.lo`/`b.hs` tests a length or an offset. ChaCha rows
after it (baseline `cmp-round2-chacha`, this run; Bytes ÷ BoringSSL): seal 0 / 16 / 64 / 1,350 B 0.75 / 1.26 / 1.18 /
1.31 (157 / 278 / 305 / 1,358 ns), open 0.61 / 1.20 / 1.23 / 1.01. The empty seal lost 20 ns (CryptoTiming: 378 → 448
cycles; the carry chains are serial where predicted branches let the core run ahead), and is still ahead.

**What's left, with the cause known:**
- **AES-GCM seal at 0–1,373 B (1.27–1.46×).** Open is level or near it at the same sizes, so the gap is seal's own
  fixed cost; not yet found.
- **ChaCha20-Poly1305 seal at 16–1,373 B (1.18–1.32× after the carry change), and open at 16 and 64 B (1.20,
  1.23).** Open at 1,350–1,373 B is level (1.01). The four-block vector pass's latency.
- **AES-CTR at 1 MB (1.15–1.25× CommonCrypto).** About 12.5–12.9 vector µops a block.
- **The P-256 and RSA products against assembly**, and SHA's register assignment, as before.

### Round 2 in detail

`CryptoTiming`, M1 Max, idle, 20,000 iterations, per operation; "before" is the binary built before round 2 (with
step 0's rows), "after" the tree after step 4, run alternately:

| Operation | Instructions before → after | Cycles before → after |
|---|---:|---:|
| ctr-1kb (AES-128-CTR, 1 KiB) | 2,801 → 1,827 | 786–795 → 299 |
| gcm-seal-0 | 850 → 546 | 255 → 100 |
| gcm-seal-64 | 1,238 → 769 | 411 → 141 |
| gcm-seal-1350 | 5,316 → 4,802 | 1,245 → 983 |
| chacha-seal-0 | 1,520 → 1,441 | 376 → 364 |
| chacha-seal-64 | 2,356 → 2,097 | 980 → 912 |
| chacha-seal-1350 | 13,957 → 13,707 | 4,432 → 4,354 |
| p256-sign (DIT by `timingsafe`, 5,000 iterations, two runs each) | 204,719 → 204,705 | 61,638–61,659 → 61,602–61,846 |

- **Step 0**: `CryptoTiming` gained `ctr-1kb`, `gcm-seal-1350`, `chacha-seal-1350`, `gcm-open-64`.
- **Step 1, constant-index keys and powers.** The review found the copies wider than first thought: `encryptBlocks`
  (every `tailKeystream` pass of short GCM) copied the round keys every round (7 `ldp` and 7 `stp`), and
  `absorbAggregated` copied both power tables for every block it hashed (17 `ldp`, 16 `stp`): about 320 extra loads and
  stores on a 64-byte seal. Only constant indices remove them: a local copy of the array is merged back by LLVM, and
  going through `.span` copies the struct with `memcpy`. `encryptBlocks` now reads the fifteen round keys at constant
  indices and switches on the round count (`AES.round`, `AES.lastRound`); `encrypt(_:)` is a one-block pass of it;
  `absorbAggregated` switches on the count into `aggregate(_:hash:of:)`, one specialization per count. Cycles fell much
  more than instructions (64-byte seal 411 → 141, a third): the copies' stack round trips were store-to-load forwarding
  on every round. `absorbTail` is now called out of line from `seal` (its body grew past the inliner's limit): one call
  a message.
- **Step 2, counter mode's tail in one pass.** `counterModeTail`: passes of eight while 128 bytes remain (only after a
  little-endian counter stopped the batches), then one pass of 1, 2, 4, or 8 blocks (`counterModePass`), the counter
  advanced once per block used, a partial block's rest kept pending. Tests: every pass size's edges alone and after a
  12-block batch (31–33, 47–49, 63–65, 97, 112–113, 207–209, 223–225, 257, 289, 305, 1,024) and splits inside a tail
  ([3, 37, 230]); breaking the pending count once failed them for every counter layout.
- **Step 3, ChaCha20-Poly1305's fixed costs.** The 2026-11-28 object's `seal` called `Poly1305.blocks` (three times),
  `lengths`, and `tag` out of line, and `blocks4`'s nested `place` captured `var blocks` (a `swift_beginAccess` on every
  1–511-byte message). Now `Poly1305.blocks` is `@inline(always)` without its capturing nested `process`, `lengths`
  and `tag` `@inline(__always)`, `place` a static function taking `inout`: `seal` and `open` call no Poly1305 function and no
  `swift_beginAccess`. −7% cycles at 64 bytes; the rest is the vector pass's latency.
- **Step 4, DIT as Apple describes it** ("Writing ARM64 code for Apple platforms", "Enable DIT for constant-time
  cryptographic operations"): `withDataIndependentTiming` calls `timingsafe_enable_if_supported()` and
  `timingsafe_restore_if_supported(_:)` (macOS 15.2, iOS 18.2; Bytes targets 27) through CBytesCrypto wrappers
  (`bytes_timingsafe_enable`/`restore`; `<timingsafe.h>` isn't in Swift's `Darwin` module): the CPU check, the
  speculation barrier, and nesting are Apple's. Before, it was a `sysctlbyname` check and a bare `msr` with no barrier.
  An enable/restore pair costs 37.7 ns, against 20.2 ns for the old inline `msr` pair and 29.3 with `sb`: noise on a
  ~20 µs signature (the table's last row), 30–37% of a 0-byte AEAD, so the symmetric ciphers stay without DIT (the
  user's decision). Measured without CryptoTiming's `--dit` (which nests signing's own scope inside the loop's). A new
  test, `dataIndependentTimingIsSetAndNests`, checks DIT set in a scope, kept after a nested scope's restore, and
  cleared after (the old test checked only the restore).
- **Step 5, the `sealBatches` peel: not done.** The stitched GCM loop tests `hashing` (nine `cbz`) every batch; peeling
  the first batch is about 10 of 450 instructions a batch (2%).
- **Step 6, P-256's out-of-line product: no change.** Nothing calls `P256Field`'s product witnesses directly
  (`Tools/calls --callee`); the rolled `optsize` copy is reached only through witness tables from unspecialized code,
  off every hot path.
- **The code review's fixes** (12 findings, no correctness or bounds bug): Poly1305's carries without branches (above;
  the empty seal +70 cycles, 378 → 448, and 64 and 1,350 bytes faster, 894 and 4,273 cycles); counter mode's test with
  guard bytes after every output and a split [1, 18, 35], run once under AddressSanitizer with the short forgeries and
  ChaCha suites (clean); `P256.PrivateKey.ditIsSetWhileSigning`; a forgery test across the short GCM path (0–127 bytes);
  the tail's unreachable eight-block loop replaced by a precondition; `warn_unused_result` on the enable wrapper.
- Also: `AESBitsliced.substitute` writes `y4 = y1 ^ x3` as BearSSL does (115 gates as written).

## 2026-12-05: the M3 Ultra benchmark pass (baselines `m3u-1205-before` → `m3u-1205-crypto` → `m3u-1205-after`)

Optimized Bytes, BoringSSL with assembly, every package at its latest version (swift-crypto, BoringSSL, and the rest:
the 2026-12-05 benchmark pass's dependency update). Other sessions kept the load at 12–27: instructions carry the
claims; wall times below are rough (one loaded run).

BytesCrypto's changes: AES-GCM, AES-CTR, and ChaCha20 partial blocks by one padded load and at most four stores, GHASH
fed from registers; GCM's tail counters by lane adds; TLS record protection's AEAD reached in place (it was copied, 560
bytes, three times a record); the AES key schedule's SubWord on `aese`; P-384's borrow chain in the `sbcs` form and
squares from copies, not zeroed arrays; RFC 6979 specialized per hash; scrypt's table not zeroed first. A review found
the borrow rewrite had put a secret-dependent `b.lo` into the scalar range check (RFC 6979's candidates, imported keys):
fixed, and `codegen-check` now asserts it (`nobranch`).

Instructions (Bytes rows, `m3u-1205-before` → `m3u-1205-after`; nothing rose but multi-lane rows, which a rerun put
back within 0.5%):

| Rows | change |
|---|---:|
| Every P-384 operation (key generation, ECDH, sign, verify, X.509 G3) | −15 to −17% |
| P-256 sign digest | −9.9% |
| AES-GCM 16–64 B, and 1,373 B (a tail) | −4 to −10% |
| AES-GCM 0 B and 1,350 B | −2 to −4% |
| CTR, ChaCha20-Poly1305, scrypt, RSA, hashes | within ±0.3% |

Where Bytes stands (wall clock, `Tools/bench-table . --pivot Bytes … m3u-1205-after`, Bytes ÷ the best other):
P-384 is now the fastest everywhere, 0.64–0.75 of the best other (CryptoKit or BoringSSL) for key generation, ECDH,
signing, and verification; X.509 G3 parse and check 0.58; scrypt 0.67–0.73. AES-GCM open of 64 B–1,373 B matches
BoringSSL (1.00–1.05); seal of 16 B–1,373 B is still 1.18–1.34 of it; P-256 ECDH 1.30 and signing 1.23 (BoringSSL's
P-256 is assembly).

## 2026-12-21: standards (wave 0)

Standards and tooling (M3 Ultra, Xcode 27.3, Swift 6.4.4).
No speed claims: what changed is checked by codegen and counts.

- **DIT without inline assembly** (S5): `bytes_dit_read`/`bytes_dit_write` are `__builtin_arm_rsr64`/`wsr64` on
  `S3_3_C4_C2_5`. The same one `mrs x, DIT`/`msr DIT, x` (a C probe of both forms at -O2: identical code; in
  CryptoTiming, `setRegister` is `mrs`, `mov`, `msr`, `ret` as before). Clang lowers the read to
  `llvm.read_volatile_register` (two reads stay two, an unused one stays) and the write to `llvm.write_register`, which
  LLVM treats as touching memory, as the old `"memory"` clobber did (a load after it isn't hoisted above it).
  `--dit` and the DIT tests pass.
- **`TLSRecordSealer` and `TLSRecordOpener` are `Sendable`**, checked (S3); `ByteBuffer` was already.
- **Tests** (S8): the opener fed a byte more each call under `.timeLimit` (plaintext released only at record ends);
  every cut of RSA (PKCS #1, SubjectPublicKeyInfo) and P-256/P-384 (SubjectPublicKeyInfo, SEC 1, PKCS #8) DER throws
  `insufficientData`; every cut of eight PEM blocks (seven key forms, and `PEM.decode`) throws (`insufficientData`
  before "-----BEGIN ", `invalidValue` after) until the end line is whole. BytesCryptoTests pass in the default,
  `Portable`, and no-C builds.
- **Spills as a gate**: `Tools/loops --forbid-operand REGEX` and `codegen-gates.tsv`'s optional sixth field. Stack
  operands (`\[sp`) in the innermost loops today: AES-CTR's batch loops (all nine `counterModeBatches12` bodies and
  `counterModeBatches`) and CBC decryption 0, now gated; `AESGCM.sealBatches` 13 in 450 instructions, `openBatches` 13
  in 408, `absorbBatches` 5 in 171 (#17's "before", not gated).

Constant time with the secret as the key and nonce (`CryptoTiming` `gcm-seal-key`, `gcm-open-key`, `chacha-seal-key`,
`chacha-open-key`: the cipher made from the secret each iteration, then 1,350 bytes with 13 of AAD sealed or opened;
`Tools/ct-check`, 5 repeats, 7 secrets: 1, 2, low-ones, top, random:1–3). Instructions per operation; #17's "before":

| Operation | Default build | spread | Portable build | spread |
|---|---:|---:|---:|---:|
| AES-128-GCM seal | 6,971.8 | 0.0 same | 119,183.9 | 0.3 same |
| AES-128-GCM open | 6,653.5 | 0.0 same | 119,820.5 | 0.5 same (tolerance 20) |
| ChaCha20-Poly1305 seal | 13,139.8 | 0.0 same | 13,427.8 | 0.2 same |
| ChaCha20-Poly1305 open | 13,131.7 | 0.1 same | 13,494.7 | 0.3 same |

The Portable GCM open's first run said `differs`: one secret's minimum was 11.7 instructions lower. Not the secret's:
the same secret run twelve times gives 119,808.7 once and 119,820.5 otherwise (a per-process mode, 0.01%), and a
rerun put every secret at 119,820.3–119,820.8. Seal's counts show the same rare outliers (above the minimum). The no-C
build runs the same portable BytesCrypto paths and wasn't run separately.

## 2026-12-21: PBKDF2 word loop and MD5

The hashes (PBKDF2, MD5, E3's sites in `Secrets.swift` and
`AESDecryption.swift`; M3 Ultra, Xcode 27.3, Swift 6.4.4). Counts from `CryptoTiming` (release), before and after
built side by side; wall times wait for the plan's quiet pass.

- **PBKDF2** (#14): `Chain.iterate` dispatches on `H.self` to `package` `SHA1.pbkdf2Iterate` and
  `SHA256.pbkdf2Iterate`: U and T as words, the HMAC's keyed inner and outer states as the two midstates, each block
  U's words then the padding as constant words, the inner digest's words the outer block's message. No HMAC copied,
  buffered, padded, or byte-swapped per iteration; T XORed as `SIMD4<UInt32>`. The byte paths and the word loops
  share one `@inline(__always)` block function each (`rounds`, four vectors of words; `portableRounds` for the
  portable builds). Other hashes keep the HMAC loop.
- **MD5**: the 64 rounds written out with literal constants, shifts, and word indices, the words read by constant
  index from the block's `bitCast` (no `InlineArray(repeating:)` closure call, no tables).
- **E3**: none of the five sites in these files is a value read (a bulk copy, `memset_s`, raw-pointer CBC batches,
  the bitsliced cipher's key pointer): each says so in its safety comment. No new `unsafe`.

Per PBKDF2 iteration (1,000-iteration chains, `pbkdf2-chain` and the new `pbkdf2-chain-sha1`) and per MB of MD5
(the new `md5-1mb`):

| Operation | Instructions before | after | | Cycles before | after | |
|---|---:|---:|---:|---:|---:|---:|
| PBKDF2-HMAC-SHA256, an iteration | 767 | 187.7 | −75.5% | 250 | 197.7 | −21% |
| PBKDF2-HMAC-SHA1, an iteration | 719 | 199.6 | −72% | 227 | 178.6 | −21% |
| MD5, 1 MB | 42.26 M | 10.15 M | −76% | 9.35 M | 5.05 M | −46% |

The plan expected 140–170 cycles for SHA-256: the loop is now at its block function's latency floor instead. The
byte path's `sha256-1mb` is 98.3 cycles a block (two blocks 196.6, the loop 197.7) and `sha1-1mb` 89.1 (178.3 against
178.6). That is about 6.2 cycles for each of an iteration's 32 SHA-256 quads, on the chain of dependent `sha256h`
(and 4.5 for each of SHA-1's 40 `sha1c`/`sha1p`/`sha1m` groups): an iteration's two blocks depend on each other and
each iteration on the last, so the instructions saved don't shorten the chain. Below it, one chain needs the `sha256h`
register copy fixed (#15, "considered separately": inline assembly); otherwise only interleaved chains go further
(several output blocks, or several passwords, in flight at once: the two-chain follow-on, not built). The SHA-256
loop is 186 instructions with 2 reloads from the stack (16 round-constant vectors, both midstates, U, T: 34 live
vectors), the SHA-1 loop 198 with none. MD5's block loop is 619 instructions (2,580 before); MD5 1 MB matches
CryptoKit's `Insecure.MD5` (10 M instructions, 1.29 ms each in one run) and at 64 B retires 2,965 instructions to its
5,471 (792 ns against 1,125, one run beside other agents' builds).

Unchanged by the shared block functions: `Tools/loops` gives the byte paths' loops the same instruction counts
(`SHA1.compressWithInstructions` 107, `SHA256.compressWithInstructions` 100 and the two-stream 201), and `sha1-1mb`
and `sha256-1mb` retire the same instructions within 0.02%. The portable SHA-256 block function lost 9
`swift_beginAccess` calls (its schedule passed `inout` rather than captured by the nested functions: 1,962 → 1,926
instructions a block). In the portable builds the word loops cost two blocks or less (SHA-256 3,605 instructions an
iteration against 2 × 1,926, the padding's constant words folded).

Portable SHA-1 (review fix): its rounds were a loop over 16 groups of five, choosing the round function and indexing
the circular schedule at run time. Written out (16 groups with constant round numbers, so the functions, constants, and
schedule slots fold, as SHA-256's portable rounds do), Portable build:

| Operation | Instructions before | after | | Cycles before | after | |
|---|---:|---:|---:|---:|---:|---:|
| PBKDF2-HMAC-SHA1 (portable), an iteration | 5,283 | 1,867 | −65% | 701 | 391 | −44% |
| SHA-1 (portable), 1 MB | 43.3 M | 16.6 M | −62% | 5.81 M | 3.14 M | −46% |

The byte path's block loop is 1,013 instructions (one loop, no inner round loop); PBKDF2's loop 1,863 for its two
blocks. `SHA1.portableRounds` is `@inline(always)` (the SIL inliner declined `__always` with two calls in PBKDF2's
loop). `--branches` on the portable `SHA1.pbkdf2Iterate` is now only the loop's count, `count == 0`, the negative-count
check, and the stack guard; `--loads` only 4 constant-table loads (the 25 `indexed` schedule loads are gone).
`ct-check` in the Portable build gives SHA-1's chain `same` with 5 repeats; some runs say `differs` with a spread of
100–265 instructions in 20,000 iterations (0.013 an iteration) when the noise estimate is small, and the old binary
does the same (spread 100, noise 25). The gap doesn't grow with the work: 57 instructions between the same two
secrets at 80 chains. It's per-process noise, not the secret's.

Constant time: `Tools/ct-check` (default build 5 repeats, 50 chains of 1,000 iterations a run; Portable 3 repeats, 20
chains; secrets 1, 2, low-ones, top, random:1–3): `same` for both hashes in both builds (spreads 0.0–0.3 instructions
an iteration). `Tools/calls --branches` on both `pbkdf2Iterate`s: the loop's count, the `count == 0` and negative-count
checks, the stack guard; `--loads`: constant tables only, no `table indexed`. Gates (`codegen-gates.tsv`, all passing): `SHA1.pbkdf2Iterate` requires the SHA-1 instructions and forbids
`bl` and stack operands; `SHA256.pbkdf2Iterate` (its specialization: the plain name is a thunk) requires the SHA-256
instructions and forbids `bl`; `MD5.compress` requires `scalar,ldp,ror,orn` in its innermost loop, which the old rolled
round loop fails. `MD5 1 MB`/`64 B` rows (Bytes and CryptoKit) are in `BytesBenchmarks`, with a zero-malloc gate
(`Allocations:MD5_1MB_and_64B`, passing).

Tests: the chain against an HMAC-per-iteration reference (the old loop, through the public HMAC API) at every count
from 1 to 65 with `iterate(0)` at each, then to 1,000, for passwords of 0–200 bytes (past a block: hashed) and salts
around the padding's boundaries, SHA-512 alongside; every salt length 0–200 at 1–3 iterations, block indices 1, 2 and
2³² − 1; SHA-1 resumed at N, N + 16, N + 32; MD5 at offsets 1, 3, 5, 7 for every length 0–200, in one update and in
two. RFC 6070, RFC 7914 and the CommonCrypto differentials already there pass. A wrong length word in the SHA-256 loop
failed the CommonCrypto and HMAC-chain differentials. BytesCrypto's suites pass in the default, `Portable`, and no-C builds; NativeZipArchive's
`FormatTests`/`ExtractionTests` (WinZip AES) and NativeRar's `EncryptionTests` pass against it.

## 2026-12-21: P-256 order and field products

The elliptic curves (P-256's order product in two steps, its field's square; M3 Ultra, Xcode
27.3, Swift 6.4.4). `CryptoTiming` (release), each operation's minimum of 5 runs alternated with the "before" binary
(wave 0 merged), per operation; other agents were building, so cycles carry about ±1%.

- **#16, step 1: `Residue`'s CIOS row** as two `Builtin` carry chains per half (the products' halves summed into a
  (limbs + 1)-word multiple, then added to t), no `UInt128` carries. LLVM separates the chains. One `mrs`/`msr` pair a
  row remained: the first half's top carry, added to the second half's, became a `cinc` on flags saved through the
  reduction; ORed (they can't both be set) it's a register. P-256 order's `power` 24 → 0 `mrs`/`msr`; P-384's 72 → 56
  (the rest are its 6-limb square's). A first form with the halves in `InlineArray` temporaries left 3,643
  `_checkIndex` calls in P-384's `power` (signing 4.6× the instructions).
- **Decision 10's rule** after step 1: signing fell 195.4 K → 189.4 K instructions, about 19 fewer for each of its
  ~312 order products, so about 195 a product. (195 − 125) × 312 ≈ 21.8 K, 11.5% of signing: step 2 built.
- **#16, step 2: `P256Scalar`** (`P256Curve.Scalar`), shaped like `P256Field`: four limbs as properties, CIOS rows
  with m·n₂ + m·n₃·2⁶⁴ = (m·2⁶⁴ + m·2¹²⁸) − (m + m·2⁹⁶) by one borrow chain (only m·n₀, m·n₁ multiply), `reduceOnce`,
  and k⁻¹ by an addition chain: n − 2's top 128 bits (32 ones, 32 zeros, 64 ones) from x₂…x₃₂, its low 128 bits by
  4-bit windows over self¹…self¹⁵ (53 products and 253 squarings against the window power's 69 and 252). A squaring
  in the inversion's loops is 153–156 instructions. The plan's 120–130 assumed the separated form (the 512-bit product,
  then four reduction rounds over a rolling window), which took 0.8% fewer instructions a signature and 1.8% more
  cycles: each round's m needs a multiplication here (−n⁻¹ ≠ 1), and four dependent rounds have nothing to overlap
  with. The window loop as `stride(from:through:by:)` left an out-of-line iterator call (1.3% of signing's
  instructions); it is a counted loop. For P-256's order the row's fifth word can't carry out (n(2⁶⁴ + 1) < 2³²⁰), so
  there is no overflow word.
- **#13b, variant B** (m·p₃ by a borrow chain, the low half reduced in a rolling window, the upper half added once):
  ECDH 505.1 K → 510.0 K instructions, cycles unchanged (132.6 K both). Not kept; the reason is in `P256Field.reduce`.
- **#13b, BoringSSL's dedicated square**: the six cross products in three chains, doubled as x + x by `adds`/`adcs`,
  the diagonal added in one chain, then the existing reduction. Kept: 102 instructions a squaring in the inversion's
  loop (109 before), ECDH −3.8% instructions and −2.0% cycles against the product as square (interleaved, 7 rounds).
  (Earlier dedicated squares lost with `UInt128` carries, or doubled by shifts in C.)
- **Tried for P-384, not kept**: `Residue`'s 6-limb square with the same two-chain rows (cross products and
  reduction steps): ECDH +31% instructions, +15% cycles (`power` 2,098 → 2,654 instructions).

| Operation | Instructions before | after | | Cycles before | after | |
|---|---:|---:|---:|---:|---:|---:|
| P-256 sign (nonce given) | 195.4 K | 176.2 K | −9.8% | 53.1 K | 49.0 K | −7.7% |
| P-256 sign (RFC 6979) | 204.1 K | 184.9 K | −9.4% | 55.8 K | 51.7 K | −7.5% |
| P-256 ECDH | 505.1 K | 485.8 K | −3.8% | 132.3 K | 130.1 K | −1.6% |
| P-256 public key | 131.3 K | 128.1 K | −2.4% | 32.7 K | 32.2 K | −1.7% |
| P-384 sign (nonce given) | 2.462 M | 2.114 M | −14.1% | 621.9 K | 538.5 K | −13.4% |
| P-384 sign (RFC 6979) | 2.483 M | 2.135 M | −14.0% | 629.8 K | 546.5 K | −13.2% |
| P-384 ECDH | 2.290 M | 1.953 M | −14.7% | 567.0 K | 487.2 K | −14.1% |
| P-384 public key | 2.290 M | 1.953 M | −14.7% | 567.0 K | 487.3 K | −14.1% |

P-256 signing by step: step 1 189.4 K instructions and 50.6 K cycles; `P256Scalar` 186.2 K and 50.1 K; the dedicated
square 183.2 K and 49.3 K; the counted window loop 180.1–180.3 K; the window table read through a span 176.2 K and
49.0 K (the review's fix, below). P-384 is step 1 alone.

The review's per-process mode: the inversion passed its 16-entry table (512 bytes) to the window function by value,
and LLVM copied it with `memcpy` at every window step, 32 copies an inversion, whose cost followed the stack's
alignment: the same secret ran at 180,104 or 180,296 instructions a signature by the environment's size (`PADX=` of 0–88
bytes), a ~192-instruction mode that sat in ct-check's noise (189), where it could have hidden a leak about three times
as large. Read through `table.span`, no copy and no call is left (`Tools/calls`: only the stack guard), and the eight
paddings give 176,212.3–176,212.5. The table is an array literal: `InlineArray(repeating: .one)` called its closure
out of line (`P256Field.power`, which works on public data, the same).

Constant time after the fix: `Tools/ct-check`, 3 repeats, secrets n−1, n−2, low-ones, top, random:1, per operation:
`same` for all eight operations in the default and `Portable` builds, noise 0.1–32 instructions an operation (189
before); three rows that said `differs` at 3 repeats (spreads 6–36 instructions of 128 K–2.2 M, in operations without
`P256Scalar`) said `same` at 7.
`Tools/calls --branches` on `P256Scalar.inverted`, `P256Field.inverted`, the out-of-line `squared` getters and
`Residue.power`'s specializations: loop back-edges, the stack guard, and in `Residue.power` its exponent's nibbles
(public); `reduceOnce` compiles to `csel`s. `--loads`: no `table indexed`; `Residue.power`'s 3 `indexed` loads are
its table read by the public exponent's nibbles. No `swift_allocObject` in `P256Scalar` or `P256Field`.

Gates (`Bytes/codegen-gates.tsv`, all 28 passing): `P256Scalar.inverted` and `P256Field.inverted` require `umulh,adcs`
in a squaring loop and forbid `mrs`, `msr`, `bl` and stack operands; `P256Scalar.inverted` also forbids `mrs`, `msr`
and `bl` in every loop, the window loops included (it fails on the binary with the copies: `bl` in both). The
out-of-line `squared` getters have 0 `mrs`/`msr`.

Tests (`ECMontgomeryTests`): the old `Residue` product (CIOS with `UInt128` carries) kept as the reference, against
`P256Scalar`, `P256Field`, and `Residue` at P-256's field and order and P-384's field and order: every pair of about
190 (4 limbs) or 300 (6 limbs) values below the modulus (0, 1, 2, 3; a single limb of 1, so rows see m = 0, as
b = 2⁶⁴ does; each limb all ones; all ones below the top limb; the top bit; m − k for k from 1 to 2⁶⁴ − 1; each with
bits flipped every 37; random), squares, a·a⁻¹ = 1; `P256Scalar`'s sum, difference, negation, inversion and canonical
form against `Residue<4, P256OrderModulus>`. Against a plain big-integer model (shift-and-subtract reduction, no
Montgomery code; the review's probe, smaller), products whose b forces every row's reduction factor to 0, 2⁶⁴ − 1, 1,
2⁶³, or random values (`forcedRows`, 0.22 s in debug; 20,000 a modulus in `ECMontgomeryBulkTests`). Removing
`Residue`'s overflow word failed P-384's field test; dropping `P256Scalar`'s top carry failed its tests, `forcedRows`
included. CryptoKit's ECDSA and ECDH (`ECCCryptoKitTests`), RFC 6979
(`ECDSASigningTests`), the comb and Wycheproof's ECDSA and ECDH sets pass; BytesCryptoTests pass in the default,
`Portable`, and no-C builds, with no warnings.

Left: P-384's 6-limb square still saves the flags (56 `mrs`/`msr` in its `power`), and the two-chain form didn't fix
it; P-384 has no dedicated field or order type. The point routines' register allocation stays "considered
separately" (inline assembly).

**Against BoringSSL, quiet** (same day; `CryptoComparisonBenchmarks`, baseline `quiet-1221`, one run with the machine
idle, load under 3; p50 wall, the ratio of the minimums in parentheses; BoringSSL with its assembly):

| Row | Bytes | BoringSSL | Bytes ÷ BoringSSL | Instructions ÷ BoringSSL's | 2026-12-05 (loaded) |
|---|---:|---:|---:|---:|---:|
| P-256 ECDH | 32 µs | 26 µs | 1.23 (1.22) | 1.02 | 1.30 |
| P-256 sign digest | 13 µs | 11 µs | 1.18 (1.17) | 1.17 | 1.23 |
| P-256 sign message | 13 µs | 11 µs | 1.18 (1.17) | 1.17 | 1.23 |
| P-384 sign digest | 135 µs | 267 µs | 0.51 (0.51); CryptoKit 232 µs: 0.58 | 0.37 | 0.72 (CryptoKit) |
| P-384 sign message | 137 µs | 266 µs | 0.52 (0.51); CryptoKit 232 µs: 0.59 | 0.37 | 0.75 (CryptoKit) |

P-256 is still 1.17–1.22× BoringSSL's assembly (ECDH at 1.02× its instructions: register allocation and scheduling,
not work); P-384 stays the fastest of every library, now 0.58 of CryptoKit.

## 2026-12-21: RSA Montgomery products

RSA's Montgomery products (M3 Ultra, Xcode 27.3, Swift
6.4.4). `RSAModulus`' product scanning (a column of a·b + q·n at a time, 7.9–9.5 instructions a product) replaced by
operand scanning in blocks of four limbs, every kernel at once (the square with the multiply, `reduce` too):

- **The block**: `row` adds (x₀…x₃)·y plus its own carry limb into a four-limb window held in registers: the row's
  five limbs x·y + carry in one `adds`/`adcs` chain, then their sum into the window in a second, the top limb carried
  to the row's next window (it can't overflow). A row a limb higher reads x a limb lower, so every row of a block
  lands in the same window: 16 products a window, 84–85 instructions, 5.3 a product, no stack operands. `Builtin`
  carries (`addWithCarry`/`subtractWithBorrow`), no `UInt128`.
- **`multiply`**: CIOS two limbs of b a pass (rows of a·bᵢ, a·bᵢ₊₁, n·m₀, n·m₁), the multipliers chosen in a peeled
  first window, t shifted down two limbs as it's written back; the window loop walks pointers (the indexed form kept
  two reloads from the stack). **`square`**: the cross products aᵢaⱼ (i < j) four rows to a window, doubled with the
  diagonal added in one chain, then **`reduceWide`**, four rows of n a pass, m₀…m₃ from a peeled first window, its
  carry out kept for the next pass. **`reduce`** is `reduceWide` over y and zeros. All three may write over their
  operand (the exponentiation runs in place, no swap), and `finish` subtracts n once into the result.
- **`toMontgomery`** (the one long division a verify does, sR mod n): x·2⁶⁴ − q·n′ four limbs at a time (one product
  chain, one borrow chain) over m rounded up to a multiple of 4 (n′'s and x's limbs there are 0).
- Limb counts are multiples of 4 (16, 24, 32, 48, 64 already were): a `precondition` per specialization in
  `withWorkspace`, no remainder loops.
- Tried and replaced: a two-row reduction (48-instruction window, 6.0 a product), two-row cross-product pairs (square
  9,692 instructions at 2048 bits against 9,073 with four rows).

Per verify (`CryptoTiming`, release, 1,000 public operations a run, e = 65537, minimum of 5 runs alternated with the
"before" binary; other agents were building, load 14):

| Operation | Instructions before | after | | Cycles before | after | |
|---|---:|---:|---:|---:|---:|---:|
| RSA-2048 public operation | 293.4 K | 185.2 K | −36.9% | 45.4 K | 37.4 K | −17.6% |
| RSA-4096 public operation | 1,019.3 K | 682.7 K | −33.0% | 156.1 K | 136.4 K | −12.6% |

Per function (a probe with the old and new kernels in one binary, each `@inline(never)`, minimum of 5 runs; L = 32
is 2048 bits, 64 is 4096):

| Function | L = 32 instructions | cycles | L = 64 instructions | cycles |
|---|---:|---:|---:|---:|
| `multiply` | 17,702 → 11,687 (−34%) | 2,694 → 2,160 (−20%) | 65,066 → 45,904 (−29%) | 9,961 → 8,580 (−14%) |
| `square` | 14,788 → 9,073 (−39%) | 2,140 → 1,747 (−18%) | 51,840 → 34,510 (−33%) | 7,600 → 6,756 (−11%) |
| `reduce` | 9,327 → 5,859 (−37%) | 1,454 → 1,173 (−19%) | 33,443 → 22,695 (−32%) | 5,142 → 4,527 (−12%) |
| `toMontgomery` | 17,859 → 10,801 (−40%) | 3,693 → 2,914 (−21%) | 65,415 → 36,949 (−44%) | 13,031 → 9,404 (−28%) |

`multiply` is 5.7 (L = 32) and 5.6 (L = 64) instructions a product, was 8.6 and 7.9; `square` at 2048 bits 5.85, was
9.5. Cycles fell less than instructions because the products now run at 1.05–1.13 cycles each, the bound of the two
multipliers (a product is a `mul` and a `umulh`, two a cycle each): the old code ran about 1.3. The plan's −20–25%
cycles a verify isn't reached for that reason (−18%, −13%); more needs fewer multiplications (Karatsuba at 4096 bits,
or NEON `umull` for part of each row), not explored. `toMontgomery` stays latency-bound (its quotient digits are
serial): 9.4 K cycles at 4096 bits, 7% of a verify.

Gates (`Bytes/codegen-gates.tsv`): `RSAModulus.multiply`, `square`, `reduce` require `umulh,adcs,cinc` (only the
windows have `cinc`, 8 each: with `umulh,adcs` alone `square`'s doubling loop met the gate, and an `@inline(never)`
`row` passed it; with `cinc` it fails), `toMontgomery` `umulh,adcs,sbcs` (only its four-limb step); all forbid `bl`
and `brk` and stack operands in the loops that meet them (`\[sp`: 0 in every window loop of every specialization; the
pass loops around them have 6–8, once a pass, `toMontgomery`'s digit loop 4). `Tools/calls`: no `_checkIndex`,
`swift_allocObject`, `malloc`, or `swift_retain` in any `RSAModulus` function; `memmove`, `bzero` and `__udivti3` (the
division's reciprocal) are called outside the window loops.

Tests (`RSAMontgomeryTests`): `multiply`, `square`, `reduce` through `RSALimbs.montgomery` (package: the
specializations verification runs, scratch filled with garbage, in place and not) against the old product scanning
kept in the tests and against big numbers (r·R ≡ a·b mod n), at 1024, 1088, 1280, 1536, 2048, 2049, 2560, 3072, 3584,
4096 bits (each limb count's own and padded into the next), moduli with a random, all-ones, or 1 top limb, operands 0,
1, n − 1, all-ones limbs, random; the public operation at the same moduli ((n − 1)^e = n − 1, 1^e = 1, n rejected, s³
against big numbers). The bulk suite (`RSAMontgomeryBulkTests`, 24 random operands, every product against big
numbers) passes in release. Broken on purpose, each failed tests: the square's last-quad tail row, `multiply`'s top
limb t[L] dropped (RSAMontgomery and RSATests), `toMontgomery`'s add-back of 0 (publicOperation,
publicOperationMatchesSecurity, Wycheproof). RSATests, RSAPSS, X.509 and Wycheproof's RSA sets pass; BytesCryptoTests
pass in the default, `Portable`, and no-C builds, with no warnings.

After review (no blockers; an ASan big-integer differential with exact-size buffers at 32 modulus sizes found nothing):
`RSAHostileModulusTests` adds the review's generator for `toMontgomery`'s rare paths, structured moduli (lower limbs
all ones or tiny, d₂ all ones under a small d, an all-ones or single-bit top limb, random) with signatures q·(d·2⁶⁴ +
d₂)·2^(64(m−3)) for q of 1, 2, random, and near 2⁶⁴ − 1, n − k, and random, against the old product scanning (fast:
1024, 1100, 2049, 3073, 4096 bits, e = 3; bulk: 32 sizes, 9 moduli each, e = 3, 65537 and a 64-bit one, and every
product at each modulus). A broken `top == d` digit (r̂ = next) and a dropped add-back carry each failed it. The raw-pointer
kernels are all `@unsafe`, and the test shim checks a < n and b < n.

**Against BoringSSL, quiet** (same day; baseline `quiet-1221`, one run, idle machine; p50 wall, the ratio of the
minimums in parentheses):

| Row | Bytes | BoringSSL | Bytes ÷ BoringSSL | Instructions ÷ BoringSSL's | 2026-12-05 (loaded) |
|---|---:|---:|---:|---:|---:|
| RSA-2048 verify PKCS #1 v1.5 SHA-256 | 8.888 µs | 9.175 µs | 0.97 (0.97) | 0.95 | 1.20 |
| RSA-2048 verify PSS SHA-256 | 9.224 µs | 9.503 µs | 0.97 (0.97) | 0.97 | 1.18 |
| RSA-4096 verify PKCS #1 v1.5 SHA-256 | 33 µs | 34 µs | 0.97 (0.98) | 0.98 | 1.13 |
| RSA-4096 verify PSS SHA-256 | 35 µs | 34 µs | 1.03 (1.03) | 0.99 | 1.10 |

RSA verification now ties BoringSSL's assembly (within 5% at both sizes; Security is 14–15× slower). A lead: at
4096 bits PSS costs Bytes about 2 µs more than PKCS #1 v1.5 (35 against 33 µs; BoringSSL 34 and 34), for 15 K more
instructions, against 0.34 µs at 2048 bits (BoringSSL's 0.32); a second run of the four 4096-bit rows repeated it.
PSS's encoding check at 4096 bits (MGF1 over a 511-byte mask) is where to look; not profiled.

## 2026-12-21: AES-GCM batch loops

AES-GCM's batches (M3 Ultra, Xcode 27.3, Swift 6.4.4): `AESGCM.sealBatches`,
`openBatches`, and `absorbBatches`. Judged by instructions (other agents were building); cycles are the minimum of 3
runs, before and after binaries alternated, a few percent of noise.

- **Cost 1, sealing's `hashing` test**: group 0 is encrypted alone (peeled), each later group's rounds hash the one
  before it unconditionally, and the last group is hashed after the loop. AES-128's loop has no `cbz` (9 before), no
  `csinc` or trapping increment.
- **Cost 2, Karatsuba's middle factor**: blocks hashed in pairs, `zip1`/`zip2`/`eor` giving each lane one block's halves
  XORed, multiplied by `pmull` and `pmull2` against the power sums packed two to a register (`powerSums` element k
  now holds Hᵏ's sum in lane 1; lane 0 unchanged, which `aggregate` still reads). Plain Swift wasn't enough: LLVM's
  `pmull` takes 64-bit scalars, so an XOR tree feeding one lane is split into general-register XORs; the zipped form
  alone gave open's loop 29 `fmov` and 23 `mov.d`, more than before. The sums and the reduction's XORs go through a new
  one-instruction wrapper, `bytes_eor3` (`CBytesCrypto.h`, gated on `__ARM_FEATURE_SHA3` as CBytesCRC's is), which LLVM
  doesn't look through, and `reduceInVectors` moves lanes by `ext`. `fmov` a loop 25 (seal) and 35 (open) → 2: the
  reduction constant moved over from a general register, and one carry, `(0, l₀ ≫ 63)` (shifting before the `ext`, and
  the constant through `eor3`, made the loop 310 instructions: not kept). `mov.d` 13 and 12 → 7 (vector-to-vector
  lane inserts, `zip1`'s other form). So the plan's `fmov`/`mov.d` forbid isn't a gate.
- **The hash's chain**: blocks are added 2…7, then 0 and 1, so block 0, which carries the running hash, enters the sums
  last. In order 0…7, with `eor3` (which LLVM can't reassociate), the whole chain of sums lay on the hash's path from
  group to group, and sealing, whose hashing waits on the previous group's encryption, took 697.6 K cycles a MB (85 a
  group) against 453.8 K before.
- **Cost 3, a body per round count** (`sealGroups`, `openGroups`, `@inline(__always)`, `rounds` constant where it's
  inlined). Weighed: sealing with AES-128's body plus one shared AES-192/256 body (rounds tested in the loop) against
  three bodies: `sealBatches` 5,868 bytes against 8,412, AES-128 the same (451 K cycles a MB both), AES-256 482 K against
  542 K, AES-192 445 K against 501 K: two kept. Opening: three bodies, AES-128 482 K against 493 K with the shared body
  (AES-192 536 K against 517 K, AES-256 570 K against 556 K): three kept, since AES-128 is TLS's suite.
- **`absorbBatches`** (AAD, and the hash of an open's message) uses the same `GroupSums`: 171 → 114 instructions, 5 → 0
  stack operands.

The loops (`Tools/loops`, stack operands by `--forbid-operand '\[sp'`; before, one loop held every key size's rounds,
and AES-128 ran about 360 of its 450 instructions a group: 2.95 M a MB over 8,192 groups; after, 300):

| Loop | Instructions before | after | Stack operands before | after |
|---|---:|---:|---:|---:|
| `sealBatches`, AES-128 | 450 (one loop) | 299 | 13 | 5 |
| `sealBatches`, AES-192/256 | 450 (one loop) | 367 | 13 | 11 |
| `openBatches`, AES-128 | 408 (one loop) | 300 | 13 | 12 |
| `openBatches`, AES-192 | 408 (one loop) | 367 | 13 | 8 |
| `openBatches`, AES-256 | 408 (one loop) | 371 | 13 | 19 |
| `absorbBatches` | 171 | 114 | 5 | 0 |

BytesCrypto's `__text`: 835,768 → 841,072 bytes (+5.3 KB; three sealing bodies were +7.8 KB): `sealBatches` 2,536 →
5,868, `openBatches` 2,060 → 5,004, `absorbBatches` 932 → 648. The stack protector stays (`___stack_chk_fail`, 2 call
sites): the spills keep a frame.

`CryptoTiming` per operation (new counting rows `gcm-seal-16kb`, `gcm-seal-1mb`, `gcm-open-16kb`, `gcm-open-1mb`, and
1 MB `gcm192-`/`gcm256-seal`/`open`; the open rows copy the ciphertext back each time, so their instructions carry a
1 MB copy and more kernel noise):

| Operation | Instructions before | after | | Cycles before | after | |
|---|---:|---:|---:|---:|---:|---:|
| AES-128-GCM seal 1,350 B | 4,581 | 4,097 | −10.6% | 824 | 808 | −1.9% |
| AES-128-GCM seal 16 KB | 46,757 | 38,963 | −16.7% | 7,330 | 7,164 | −2.3% |
| AES-128-GCM seal 1 MB | 2.953 M | 2.461 M | −16.7% | 457.2 K | 453.7 K | −0.8% |
| AES-128-GCM open 16 KB | 46,958 | 42,328 | −9.9% | 7,366 | 7,097 | −3.7% |
| AES-128-GCM open 1 MB | 3.274 M | 2.930 M | −10.5% | 518.2 K | 503.1 K | −2.9% |
| AES-192-GCM seal 1 MB | 3.248 M | 2.740 M | −15.6% | 512.8 K | 448.1 K | −12.6% |
| AES-192-GCM open 1 MB | 3.590 M | 3.506 M | −2.3% | 565.9 K | 560.9 K | −0.9% |
| AES-256-GCM seal 1 MB | 3.494 M | 3.019 M | −13.6% | 551.9 K | 484.5 K | −12.2% |
| AES-256-GCM open 1 MB | 3.877 M | 3.567 M | −8.0% | 602.2 K | 593.7 K | −1.4% |
| `gcm-seal-key` (key schedule + 1,350 B) | 6,954.5 | 6,437.5 | −7.4% | 1,657 | 1,565 | −5.6% |
| `gcm-open-key` | 6,629.9 | 6,468.6 | −2.4% | 1,452 | 1,491 | +2.6% (1,474 after the tail's `eor3` sums; not fixed: below) |

AES-128 sealing barely moves in cycles: about 55 a group before and after, so the loop wasn't bound by its
instructions; the plan's −3–6% at 16 KB–1 MB holds for opening and the longer keys, not for AES-128 sealing.

**Quiet re-measure** (same day, the machine idle: load under 3, no other agent; `b3` (HEAD-equivalent) and `final3`
(this change) from the agent's scratch, alternated per operation, 9 rounds, minimum per operation; 100,000 operations
a run at 64 B, 20,000 at 1,350 B, 4,000 at 16 KB, 100 at 1 MB). A release build of the current tree read within 0.3%
of `final3` on every row (cycles and instructions). The rows' setup (and the open rows' ciphertext copy) is counted
with the loop, so instructions depend on the operations a run: they differ from the loaded table above, whose runs
were shorter; the changes agree.

| Operation | Instructions before | after | | Cycles before | after | |
|---|---:|---:|---:|---:|---:|---:|
| AES-128-GCM seal 64 B | 637 | 626 | −1.7% | 99.5 | 93.7 | −5.8% |
| AES-128-GCM open 64 B | 1,818 | 1,807 | −0.6% | 407.2 | 384.6 | −5.5% |
| AES-128-GCM seal 1,350 B | 4,574 | 4,059 | −11.3% | 826.2 | 802.5 | −2.9% |
| AES-128-GCM open 1,350 B | 4,557 | 4,402 | −3.4% | 727.3 | 806.0 | **+10.8%** |
| AES-128-GCM seal 16 KB | 46,656 | 38,868 | −16.7% | 7,478 | 7,117 | −4.8% |
| AES-128-GCM open 16 KB | 46,714 | 42,102 | −9.9% | 7,307 | 7,029 | −3.8% |
| AES-128-GCM seal 1 MB | 2.943 M | 2.451 M | −16.7% | 456.4 K | 447.4 K | −2.0% |
| AES-128-GCM open 1 MB | 2.982 M | 2.683 M | −10.0% | 467.7 K | 453.5 K | −3.0% |
| AES-192-GCM seal 1 MB | 3.238 M | 2.730 M | −15.7% | 510.7 K | 439.4 K | −14.0% |
| AES-192-GCM open 1 MB | 3.272 M | 3.234 M | −1.2% | 503.9 K | 504.2 K | 0.0% |
| AES-256-GCM seal 1 MB | 3.484 M | 3.008 M | −13.6% | 548.6 K | 471.4 K | −14.1% |
| AES-256-GCM open 1 MB | 3.537 M | 3.270 M | −7.6% | 539.6 K | 537.9 K | −0.3% |

The loaded run's picture holds, with two corrections: AES-128 sealing gained more at 16 KB (−4.8%, not −2.3%), and
the longer keys' opening gained nothing in cycles (AES-192 0.0%, AES-256 −0.3%; loaded −0.9% and −1.4%). The
1,350-byte open is the one regression, +10.8% quiet (+13% loaded: below). A first 5-round run (fewer operations a
run) agreed within 1.5% on every row.

**Against BoringSSL** (`CryptoComparisonBenchmarks`, baseline `quiet-1221`, one run on the idle machine; p50 wall,
with the ratio of the minimums in parentheses; BoringSSL with its assembly):

| Row | Bytes | BoringSSL | Bytes ÷ BoringSSL | Best other | 2026-12-05 (loaded) |
|---|---:|---:|---:|---|---:|
| AES-128-GCM seal 16 KB | 1.836 µs | 1.873 µs | 0.98 (0.96) | BoringSSL | 1.00 |
| AES-128-GCM seal 1 MB | 111 µs | 119 µs | 0.93 (0.95) | CryptoKit 116 µs: 0.96 | 1.17 |
| AES-128-GCM open 16 KB | 1.757 µs | 2.146 µs | 0.82 (0.82) | BoringSSL | 0.85 |
| AES-128-GCM open 1 MB | 112 µs | 137 µs | 0.82 (0.82) | BoringSSL | 0.84 |
| AES-256-GCM seal 16 KB | 1.937 µs | 2.040 µs | 0.95 (0.94) | BoringSSL | 1.14 |
| AES-256-GCM seal 1 MB | 119 µs | 128 µs | 0.93 (0.94) | BoringSSL | 1.12 |
| AES-256-GCM open 16 KB | 2.077 µs | 2.191 µs | 0.95 (0.95) | BoringSSL | 0.96 |
| AES-256-GCM open 1 MB | 135 µs | 143 µs | 0.94 (0.95) | BoringSSL | 0.96 |

Bytes is now fastest at every size and key here; AES-128 sealing at 16 KB is a tie (within 5%), the rest wins.
Instructions are 0.84–0.90 of BoringSSL's on every row.

BytesCompression's `CompressionBenchmarks` (baselines `bc-17-before`, `bc-17-after`; instructions per iteration, 1 MB
in messages of each size; the wall times are from separate runs on a busy machine):

| Benchmark | Instructions before | after | |
|---|---:|---:|---:|
| AES-128-GCM seal 64 B (x16384) | 12.00 M | 12.00 M | 0% |
| AES-128-GCM seal 1 KB (x1024) | 3.762 M | 3.156 M | −16.1% |
| AES-128-GCM seal 1,500 B (x699) | 3.779 M | 3.236 M | −14.4% |
| AES-128-GCM seal 16 KB (x64) | 2.998 M | 2.499 M | −16.6% |
| AES-128-GCM seal 1 MB (x1) | 2.947 M | 2.456 M | −16.7% |
| AES-256-GCM seal 16 KB (x64) | 3.539 M | 3.060 M | −13.5% |
| AES-128-GCM open 1 KB (x1024) | 3.770 M | 3.482 M | −7.6% |
| AES-128-GCM open 16 KB (x64) | 3.006 M | 2.712 M | −9.8% |

Constant time (the key is the secret): `Tools/ct-check` with `gcm-seal-key` and `gcm-open-key`, secrets 1, 2,
low-ones, top, random:1–3: default build (5 repeats) `same`, spread 0.0 for both; Portable build (3 repeats,
`--tolerance 20`) `same`, spreads 0.1 and 1.3 (119,172 and 119,806 instructions: this code isn't in that build).
`Tools/calls --branches` on the three functions: the group loops' counters, the batch-count guard, the round-count
dispatch and the shared AES-192/256 body's `rounds == 14` test (the key's size, public), the stack guard. `--loads`:
constant tables only (18 in sealing, 29 in opening), no `table indexed`; no `swift_allocObject`.

Gates (`codegen-gates.tsv`, passing; every new row fails on the old code): all three require `zip1` and `zip2` (the
paired blocks) and `eor3`, and forbid `extr` (lane moves through general registers); `eor3` alone proved nothing, since
LLVM fused the old XORs into it too. `sealBatches` also forbids `cbz` (the old loop's `hashing` test). Those rows check
one loop per function, so a forbid-only row, `AESGCM\.(seal|open)Batches\(` against `bl,extr`, checks every body.
`absorbBatches` forbids stack operands. The stitched loops' spills are recorded above, not gated (decision 7).

**TLS-record-sized opening: narrowed, not fixed.** `gcm-open-key` (AES-128's key schedule, then opening 1,350 bytes)
was 1,449 → 1,490 cycles (+2.8%), while opening 16 KB went 7,356 → 7,066 (−3.9%). A new counting row without the key
schedule, `gcm-open-1350`, showed it bigger: 731 → 826 cycles (+13%). The batch loop isn't the cause. Opening other
sizes (`gcm-open-16kb`'s driver at other lengths, old binary against new, interleaved) is faster at every length
tried but those whose tail after the groups is 65–80 bytes (five blocks, and the lengths block: six to hash at once):

| Bytes (tail) | 1,280 (0) | 1,296 (16) | 1,328 (48) | 1,344 (64) | 1,349 (69) | 1,350 (70) | 1,360 (80) | 1,376 (96) | 1,408 (0) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Cycles before | 694 | 705 | 701 | 707 | 725 | 723 | 711 | 863 | 743 |
| after | 662 | 666 | 677 | 685 | 815 | 812 | 806 | 834 | 716 |

So it's the tail's six-block `aggregate` (one specialization of it, inlined into `open`), or the five-block
keystream beside it. Neither was changed here, but `reduceInVectors`, which `aggregate` ends with, now works in
vectors. `aggregate`'s sums were plain XORs feeding `pmull`'s one lane, which LLVM keeps in general registers. Moving
them to `eor3`, and the swap to `ext`, as `GroupSums` does (kept) brings these results:
- `gcm-open-1350`: 826 → 810.
- `gcm-open-key`: 1,491 → 1,474. That is +1.5% against the old 1,452.
- `gcm-open-64`: 405 → 387. The old code took 410.
- `gcm-seal-64`: 102.5 → 96.6. The old code took 101.5.
- `gcm-seal-1350`: 807 → 802. The old code took 824.
- The batch rows don't move: open 16 KB 7,068 and 1 MB 476.3 K, AES-192 526.8 K, AES-256 561.1 K (the old code: 7,347,
  490.1 K, 530.5 K, 566.4 K). `Tools/ct-check --gates Bytes/ct-gates.tsv` on the six `gcm*-key` rows: all `same`.

The six-block case is still about 80 cycles slower than before: the cause isn't found yet. Making `aggregate` take the
hash last, as the loops do, made every tail slower (`gcm-seal-64` 212); `Tools/profile` puts the time in `aggregate`.
Earlier attempts on the batch loop's prologue, measured against the old binary, before this isolation:
- The powers passed through `eor3` once before the loop, to keep them vectors: 1,566 cycles, worse.
- The powers stored as vectors at the key's setup, in case of a store-forwarding stall: 1,489, no change.
- Two opening bodies, as sealing has: 1,500 cycles. AES-128 1 MB took 491 K cycles against 479 K, though AES-192 took
  513 K against 530 K and AES-256 554 K against 565 K.
- Hashing the group in the order 0…7: 830, no help.

Three bodies were kept.

Tests: `batchBoundariesMatchCryptoKit` (all three key sizes): 1, 2, 3, 8, and 33 groups, each 128n − 16, − 1, + 0, + 1,
+ 16 bytes, AAD of 0, 13, 127, 128, 129, and 300 bytes, against CryptoKit's ciphertext and tag, opened back, and a bit
flipped in the first byte, the last byte, and the tag rejected with the ciphertext left as it was. Reading the pair's
sums at the odd block's power instead of the even one's failed it and `longAdditionalDataMatchesCryptoKit`. The
existing GCM sweeps (CryptoKit at every length 0–300 and beyond, tails in place, the vector reduction against the scalar
one), `AESGCMOpenTests` and `ParallelCiphersTests` pass in the default, `Portable`, and no-C builds; BytesCryptoTests
(224 tests) pass in the default build.

Left: the 2 `fmov` and the spills (AES-128 opening's 12 is more than sealing's 5 for the same work: register
allocation, not budget); the six-block tail's ~80 cycles (above: 1,349–1,360-byte opens,
TLS's 1,350 among them, +10.8% on the quiet machine; read `open`'s inlined `aggregate(of: 6)` and the five-block
keystream in the machine code); the stack protector; BoringSSL's twisted H (powers premultiplied by x, so the reduction
skips the shift by one, about 6 instructions a group) changes `powers` for every user and wasn't tried. The BoringSSL
ratio and the quiet cycles are above ("Quiet re-measure", "Against BoringSSL").

## 2026-12-23: AES-GCM past the assembly

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 3–5. Not measured on the M3 Ultra of the sections around this one.
Probes: `~/Scratch/swurl-m1.noindex/gcm.noindex`. The best layouts in assembly alone took 40.5 cycles a group for sealing (39 with 16 blocks) and 40.6 for opening; the prototype in Swift 41.4 and 40.2. Hashing the group just written costs 2 to 3 cycles more than the one before it, as its stores are still in flight.

`sealBatches`, `openBatches`, and `absorbBatches` from what BoringSSL's assembly (`aes_gcm_…_kernel_eor3`) showed, and two things it doesn't do:

- **Products fused with their sums.** `pmull` and an `eor` right after it that overwrites its result are one µop here. So four products a block (schoolbook), not
  Karatsuba's three: 32 µops a group for GHASH, about 51 before.
- **The interleaving kept.** LLVM's scheduler had put each block's ten rounds in a row; empty `asm` statements with the states and sums as operands hold the order.
- Powers of H stored times x and with their halves in both orders: no shift by one, no `ext` a block. Sealing hashes two groups behind, not one.

Cycles a 128-byte group, AES-128: sealing 63.9 → 41, opening 56.2 → 41; BoringSSL's kernel 49.1 and 47.1.

Against BoringSSL and CryptoKit (wall time, the least of three runs' medians, the libraries in turn):

| | Bytes | BoringSSL | CryptoKit | Bytes ÷ BoringSSL |
|---|---:|---:|---:|---:|
| AES-128 seal 64 B | 61.2 ns | 60.8 ns | 2,171 ns | 1.01 |
| AES-128 seal 1,350 B | 198 ns | 254 ns | 2,392 ns | 0.78 |
| AES-128 seal 16 KB | 1.68 µs | 2.38 µs | 4.63 µs | 0.71 |
| AES-128 seal 1 MB | 104 µs | 149 µs | 168 µs | 0.70 |
| AES-128 open 64 B | 58.0 ns | 64.0 ns | 2,257 ns | 0.91 |
| AES-128 open 1,350 B | 208 ns | 285 ns | 2,484 ns | 0.73 |
| AES-128 open 16 KB | 1.89 µs | 2.72 µs | 5.14 µs | 0.70 |
| AES-128 open 1 MB | 122 µs | 172 µs | 223 µs | 0.71 |
| AES-256 seal 64 B | 66.4 ns | 65.1 ns | 2,220 ns | 1.02 |
| AES-256 seal 1,350 B | 233 ns | 300 ns | 2,472 ns | 0.77 |
| AES-256 seal 16 KB | 2.09 µs | 2.86 µs | 5.17 µs | 0.73 |
| AES-256 seal 1 MB | 130 µs | 180 µs | 199 µs | 0.72 |
| AES-256 open 64 B | 60.4 ns | 65.9 ns | 2,304 ns | 0.92 |
| AES-256 open 1,350 B | 242 ns | 313 ns | 2,564 ns | 0.77 |
| AES-256 open 16 KB | 2.29 µs | 3.00 µs | 5.60 µs | 0.76 |
| AES-256 open 1 MB | 144 µs | 191 µs | 248 µs | 0.75 |

`CryptoTiming`, cycles per operation, old and new programs in turn (instructions within −7 to +1.3%):

| | Before | Now |
|---|---:|---:|
| `gcm-seal-16kb` | 8,246 | 5,214 |
| `gcm-open-16kb` | 7,989 | 5,913 |
| `gcm-seal-1mb` | 522,715 | 327,972 |
| `gcm-open-1mb` | 516,636 | 382,708 |
| `gcm-256-seal-1mb` | 537,795 | 409,959 |
| `gcm-256-open-1mb` | 657,266 | 459,823 |

By size, AES-128 sealing: 0 B 74 → 67 cycles, 128 B 164 → 141, 512 B 354 → 267, 4 KB 2,137 → 1,386. Setting up a key costs what it did (779 → 771).

TLS records are sealed and opened from one buffer into the other (`seal(copying:to:…)`, `open(copying:to:…)`), without the copy that came first. A forged record's
plaintext is overwritten with zeros before `open` throws.

Checks: every counter value around a wrap at every place in a group (breaking the limit by one fails 12 cases), forgeries, one buffer to another at every length, `ct-check` on every
GCM and AES key row ("same"), a review with 25,000 differential cases against the previous code and CryptoKit. The gates now forbid what costs time, `unfused-pmull`, `unfused-aese`, and
`chained-aese`; without the ordering statements the last one fails.

## 2026-12-21: gates (G1, G2)

Gates (M3 Ultra, Xcode 27.3, Swift 6.4.4): BytesCrypto's machine-code
gates in one file, and its constant-time count checks as a list that fails.

**G1: `Bytes/codegen-gates.tsv`.** `Tools/codegen-gates` takes two kinds of row that check whole functions through
`Tools/calls`: a require of `none` (no call to a callee matching the forbid regex) and `nobranch` (no conditional branch
whose mnemonic matches it). This file's `codegen.txt` and `codegen-check` are retired; their rows that weren't already
gates came over (ChaCha20's open, `combSelect`, the `_checkIndex` and `swift_allocObject|swift_once` rows, widened to
`P256Scalar`, `Poly1305`, and `BLAKE2`; `Residue.init(canonicalWords:)`'s `nobranch`), and so did their stricter
requirements beside the existing rows (`eor3` in `counterModeBatches12`, `rev32` in `ChaCha20.xor`, `mul` and `adds` in
RSA's products, `blr` forbidden in the GCM and SHA loops). New rows for kernels nobody gated:

| Rows | Gate |
|---|---|
| Poly1305's absorb (in `ChaCha20.seal`/`open`) | `mul`, `umulh`, `adcs`; no calls, no stack operands |
| `Poly1305.tag()` (final reduction) | `nobranch .*` (`package` now, for CryptoTiming, so it has an out-of-line body) |
| `Scrypt.romix` (BlockMix and Salsa20/8 inlined) | `add`, `eor`; no calls, no stack operands |
| `BLAKE2sNode.compress` | `none` of runtime calls, copies, `_checkIndex`; `nobranch` but the stack guard |
| `AESBitsliced.encrypt`/`decrypt`, `SHA*.compressPortably` | the portable builds' bodies (compiled in every build): scalar, no calls |
| `constantTimeEquals` | vector `eor`/`orr`, no calls; `nobranch cbnz\|tbn?z` |
| `P256Field.select`, `P256Scalar.select` | `nobranch .*` |

Each new row matches real symbols and was seen failing on a broken copy (probe objects of the same functions):
an early-exit `constantTimeEquals` (`b.ne`, not vectorized) fails the loop row, a `tbnz` on the running difference both;
a branchy `tag()` fails its row; `nobranch .*` on `Residue.select` fails; the allocation row on
`Scrypt.deriveKey(…into:)` (which allocates) fails. The `_checkIndex` row matches 229 functions and today's object has
no `_checkIndex` call anywhere. Not added: `absorbAggregated` (inlined, no symbol); Residue's selects (only the
unspecialized generic is out of line, and its branches test the limb count; the specialized copies are inlined into
the ladders, which the P-384 count rows cover); own `@inline(never)` names for BLAKE2s compress (already out of line)
and Salsa (ROMix's innermost loop, gated there), so no source change and no cost. `Tools/codegen-gates Bytes`: every
row ok.

**G2: `Bytes/ct-gates.tsv` and `Tools/ct-check --gates`.** One row an operation: variants, operations a run, an
optional tolerance; `{op}`/`{per}` in the arguments; exit 1 when any row differs. CryptoTiming gained drivers keyed by
the secret for Poly1305, HMAC-SHA256, HKDF-SHA256, scrypt (N 64, r 2), keyed BLAKE2s and BLAKE2sp, AES-256's key
schedule, AES-256-CTR, TLS 1.3's key schedule (SHA-256 and SHA-384 suites), the tag compare, and AES-192/256-GCM
seal and open (24 + 12 and 32 + 12 bytes of secret). Per operation, default build: Poly1305 (1,350 B) 2,855, HMAC 1,397,
HKDF 3,565, scrypt 203 K, BLAKE2s 30.9 K, BLAKE2sp 32.6 K, AES key schedule and a block 1,977, CTR 1 KiB 4,505, TLS
17,460 and 39,090, tag compare 48, GCM-192/256 seal 7,005 and 7,788, open 7,322 and 7,819.

Four artifacts of the harness, each first read as "differs", none the code's:

- **zsh**: `{per} > file` is a redirection naming a file descriptor, so the argument vanished ("Missing value for
  --iterations"). Quote the placeholders.
- **Argument length**: TLS-384's schedule differed by 26–40 instructions with the secret's *name* (`low-ones` against
  its hex form matched the baseline; padding the environment moved it too). Arguments sit at the top of the stack, so
  the name's length moved the driver's buffers and changed what libSystem's `memset_s`/`bzero`/`memcpy` retired.
  `ct-check` now sets `CT_CHECK_PAD` so every variant's arguments have one length: spread 0.8.
- **`dc zva`**: the counting rows' setup is counted with their loop, and `memset` fills zeros 64 bytes an instruction
  (`dc zva`) against 32 for any other byte; secrets `1` and `2` (first byte 0) filled 1 MiB with zeros and read ~16.5 K
  instructions a run fewer than `top` or `random` (`md5-1mb`, `sha256-1mb`, `gcm*-1mb` alike). The fill is now the
  secret's first byte XOR 0xA5 (`fillByte`). A `.map` fill instead added ~1 M an operation (counted setup).
- **The tag compare's driver**: `sink ^= equal ? 1 : 0` compiled to a `tbnz` on the result, one instruction for the
  equal secret; the out-of-line wrapper returns a `UInt8` (`cset`): 48.0 for every secret.

Results (5 repeats; the Portable build at 9):

| Build | Rows | Verdict |
|---|---:|---|
| default | 39 | all `same` (BLAKE2sp read 1.2 against 0.3 once at 5 repeats, `same` at 9) |
| Portable | 39 | all `same` at 9 repeats; at 5, `poly1305-key` (0.5), `aes-key` (1.1), `gcm192-seal-1mb` (2,659 of 85 M) and once `pbkdf2-chain-sha1` (115) differed with the variants' order changing from run to run |

Tolerances: GCM keyed rows 20 (the Portable open's per-process mode), PBKDF2 200 (a leak in the word loop would be ≥
1,000 a chain), GCM 1 MiB rows 5,000 and MD5 2,000 (a step once a block shows 16–65 K times). The 1-instruction rows
keep none: a tolerance would hide a single branch.

**Portable object, statically** (`Tools/calls --loads --callee 'table indexed'` and `--branches` on
`.build-portable`'s BytesCrypto.o): no table-indexed load in AES, GHASH, AES-GCM, Poly1305, ChaCha20, HMAC, HKDF, TLS,
scrypt, BLAKE2, SHA, MD5, `constantTimeEquals`, or the curves; the only `indexed` loads are two each in
`AESGCM.seal`/`open(…lanes:)` (lane offsets, public). Branches: `AESBitsliced` only its round loops; `Poly1305.tag` and
the P-256 selects none; BLAKE2s compress only the stack guard; `HMAC.init` on the key's length and bounds traps;
`constantTimeEquals` on the length.

Left: none of the G1/G2 items. RSA's private operations aren't in the count list (verification and its public
modulus only).

## 2026-12-21: API surface

M3 Ultra, Xcode's Swift 6.4, other agents building: instruction counts only, no times.

**A1, narrowing.** BytesCrypto's symbol graph had 630 public symbols; 423 are left, 207 narrowed to `package` (31
of them enum cases of `TLSAlert`/`TLSContentType` and synthesized members). The real surface came from the symbol
graph against the sources of every client: the archive packages, SocketStream, HTTPBytes, MQTT, Unwrap, this package,
BytesCompression's tests and benchmarks, and Bytes' `CryptoBenchmarks` and `CryptoTiming`. What no other package
uses became `package`: `ASN1Tag`, `ASN1Element`, `DERLength` and the DER reader extension (the DER parsing works
in BytesCrypto only; X.509's types stay public, reached through `X509Certificate`), `BLAKE2s` (`BLAKE2sp`, which RAR5
and BLAKE2 users call, stays public), `TLSSecret`, `TLSTranscript`, `TLSContentType`, `TLSAlert`, and most of the
TLS records' and key schedule's members. Also 21 rarely used `ASN1ObjectIdentifier` constants, RSA public keys'
modulus accessors, P-256/P-384's compressed forms, HPKE's `exportSecret`, `ParallelCiphers`' limits, the AEADs'
`maximumMessageByteCount`, and five `X509Certificate` accessors. Kept public: what a public API takes or returns, and
what a client reads (`TLSRecordProtection.sequence` from BytesCompression's pipeline benchmarks,
`TLSTrafficKeys.init(trafficSecret:)` from its pipeline tests, `X509KeyUsage.digitalSignature`/`keyCertSign` from
NativeAEA). The narrowed members lost `@inlinable`/`@export(implementation)`/`@frozen`. `package` access allows
`@inlinable` (SE-0386), but nothing outside the package inlines them now, and BytesCrypto's own callers are in the
same module. The DocC links to narrowed symbols are now in code voice. After review, `X509Certificate.signature` and
`RSA.PublicKey.init(modulus:publicExponent:)` became `package` too: no client uses them, and `signature` is no use
without the (package) TBS. Public docs that showed or promised package API were rewritten: X.509's example uses
`isSigned(by:)`, `TLSKeySchedule`'s handshake example moved to its package `init`, and the TLS record stages' docs
promise `BytesError` and `.finished` instead of `alert`.

| CryptoTiming, instructions per op (min of 3) | before | after A1 |
|---|---:|---:|
| gcm-seal-0 | 526.4 | 527.4 |
| gcm-seal-64 | 662.7 | 657.2 |
| gcm-seal-1350 | 4,105.5 | 4,106.6 |
| gcm-open-64 | 1,835.3 | 1,836.0 |
| chacha-seal-0 | 1,431.4 | 1,431.7 |
| chacha-seal-64 | 2,068.9 | 2,069.5 |
| chacha-seal-1350 | 12,791.5 | 12,791.9 |
| ctr-1kb | 1,856.0 | 1,853.0 |
| poly1305-key | 2,903.6 | 2,901.3 |
| hmac-key | 1,413.3 | 1,406.8 |
| hkdf-key | 3,575.8 | 3,576.2 |
| blake2s-key | 30,978.5 | 30,992.5 |
| blake2sp-key | 32,635.6 | 32,631.6 |
| tls-key-schedule | 17,466.9 | 17,467.1 |
| sha256-1mb | 1,649,629.0 | 1,649,641.8 |
| sha512-1mb | 3,796,454.2 | 3,796,470.9 |
| sha1-1mb | 1,764,279.6 | 1,764,291.4 |
| md5-1mb | 10,154,009.7 | 10,154,027.7 |

Every row is within ±0.8%. `CryptoBenchmarks` baselines `a1-before` → `a1-after`: AEAD seal 64 B, SHA-256 and HMAC
64 B, HKDF, PEM P-256 parse, both X.509 parse rows (G3 8,618 and 8,618) and both parse-and-read rows unchanged.
BLAKE2s 64 B −2.1% (jitter); ECDSA verify P-256 +0.2%. `__text`: `CryptoBenchmarks` 2,510,776 → 2,511,340 bytes
(+564), `CryptoTiming` 1,615,904 → 1,616,624 (+720).

**S1** (the five ASN.1 reader members from `@inlinable` to `@export(implementation)`): superseded. A1 made them
`package` members with neither attribute: `@export(implementation)` matters only to other modules, and none calls
them. The X.509 parse counts are unchanged (above), and `__text` grew 0.02–0.04%
for all of A1.

**A2, `@inlinable` on small-message entry points.** `SHA256.hash` and `AES.Counter`'s initializers were already
`@inlinable`, and `HMAC` was already `@export(implementation)`. Measured in a copy:

| CryptoTiming, instructions per op | not inlinable | inlinable |
|---|---:|---:|
| chacha-seal-0 | 1,431.5 | 1,442.8 |
| chacha-seal-64 | 2,069.4 | 2,079.6 |
| chacha-seal-1350 | 12,791.8 | 12,802 |
| chacha-seal-key | 13,141.1 | 13,137.3 |
| chacha-open-key | 13,149.7 | 13,149.9 |
| ctr-1kb (`counterMode` over a `@usableFromInline` body) | 1,852.97 | 1,850.45 |
| ctr-key | 4,547.68 | 4,549.23 |

ChaCha20-Poly1305 was inlined with everything it calls, and a seal took about 10 instructions more. CTR's results
were noise. Neither was marked; their entry points carry the comment "not inlinable: measured, per-key or per-message
work". AES-GCM's `seal`/`open` (the GCM work was still landing) carry the same comment but weren't measured.

## 2026-12-21: wave 3 gate fixes

Two rows of wave 3's final `Tools/ct-check --gates` run said `differs`; neither was the secret's, and no BytesCrypto
source changed. Both were kernel work billed to the process, which `proc_pid_rusage`'s instruction count includes.

**Portable `tag-compare`** (2,000,000 compares a run): 48.0 instructions for every secret, noise 0 (each variant's two
smallest runs equal), yet `differs`: `random:1`'s minimum was 96,009,696 against 96,009,721 for the rest, 25 instructions
in a run of 96 M. With noise 0 the limit was 0. `ct-check` now takes `--floor F` (default 300), a whole run's difference
always accepted: the limit is max(T, 3 × noise, F / per), and stderr names the term that set it. A dependence inside
the operation repeats with every operation, so it shows as at least 1 an operation; F / per is at most 1 for every row
of `Bytes/ct-gates.tsv` with 300 operations a run or more, 1.5 for the P-384 rows (of 2.1 M an operation), and 15 and
30 for MD5's and GCM's megabyte rows, whose tolerances (2,000 and 5,000) are larger.

**Default `p384-sign`**: `random:1` 33.3 instructions an operation above six secrets that agreed within 0.4 (6,660 a run
of 200); the caller's rerun moved the step to `1` and `top`. Not the code:

- `Tools/runtime-count` at 2 and 6 iterations: `memcpy`/`_platform_memmove`, `_platform_memset`, `_platform_bzero`,
  `memset_s`, `__chkstk_darwin` don't grow with iterations: the harness's three static `memcpy` call sites aren't in
  its loop's path, and `Residue.power`'s out-of-line `InlineArray(repeating:)` closure fills the table with stores,
  no library call whose cost follows an address.
- `CT_CHECK_PAD` of 0–96 spaces (13 sizes, 3 runs each), secret `1`: minimums 422,772,101–422,772,173 a run
  (2,113,860.5–2,113,860.9 an operation), where P-256's stack-aligned copy swung 192 an operation.
- In time, all secrets together: about 70 processes over several minutes all sat at 2,113,860–2,113,861, above the
  gate run's 2,113,828 (which the code can't exceed: billing only adds). `p384-ecdh`'s same secrets read 1,961,126.3,
  1,961,158.6, 1,961,145.0, and 1,961,126.8 in four whole reruns. A per-process (stack or ASLR) mode would mix within
  a rerun's 35 processes; these levels held for a rerun's whole length and changed between them.
- Floors at 50, 200, and 800 operations a run don't fit a line (2,113,882 / 2,113,860.5 / 2,113,846 an operation), and
  16 runs at 50 stepped by 25 instructions above their minimum.

Run variant by variant, a drift during the row landed on the variants run last (`random:1` is the list's last).
`ct-check` now runs round-robin, every variant's first run and then every second, so each variant's minimum is taken
over the same minutes; `Tools/tests/ct-check.sh` checks it with a stand-in whose count steps up halfway (the old order:
1.0 an operation apart, `differs`; round-robin: `same`) and the floor with equal-noise variants 25 apart in a run.

Gates after the change, the wave's release builds (unchanged sources), beside other agents' builds (noise 2–10× the
first run's): default, 5 repeats, all 39 rows `same` (P-384: spreads 80–129, noise 68–115 an operation of 2 M;
`tag-compare` 0.0 and 0.0, limit set by the floor); Portable, 9 repeats, all 39 `same` (P-384: spreads 20–68, noise
17–96; `tag-compare` 0.0 and 0.0). A loaded machine's noise widens every row's limit: judge a gate on a quiet one
(three P-384-only reruns between other agents' builds had spreads of 0.6–51).

**On a quiet machine** (same day, nothing else running, load under 3; release builds of the current tree in their own
scratch paths, default and `--traits Portable`; `Tools/ct-check --gates Bytes/ct-gates.tsv`):

| Build | Repeats | First run | Reruns of the rows that differed |
|---|---:|---|---|
| default | 5 | 38 of 39 `same`; `chacha-open-key` `differs` | `same` 4 times (3 at 5 repeats, 1 at 9): spreads 0.0–0.2, noise 0.1–0.4 |
| Portable | 9 | 38 of 39 `same`; `p384-public-key` `differs` | `same` 3 times at 9 repeats (with `p384-ecdh`): spreads 0.5–13.5, noise 5.6–18.2 |

Neither is the secret's. `chacha-open-key` (13,095.5 instructions an operation for every secret): `random:2` read
13,095.6, about 0.1 an operation (≈2,000 a run of 20,000, over the 300 floor) above the rest, with noise 0.0 (each
variant's two smallest runs equal), so the limit was 3 × noise ≈ 0. `p384-public-key` (Portable): `random:1`
1,953,089.0 against 1,953,070.3–1,953,071.7 for the other six, 18.7 an operation (3,740 a run of 200), noise 0.8; in
the reruns every variant sat within 13.5. Both are the one-variant step of billed kernel work this section describes,
now on an idle machine and with round-robin order: a variant's minimum over 5–9 runs can carry a step of a few
thousand instructions a run when every run of that variant lands on it. Everything else: default P-384 spreads
11.8–24.3 (noise 16.6–21.0; 68–129 under load before), Portable 0.2–13.5 outside the one row; GCM's keyed rows 0.0–0.1
(default) and 0.5–1.7 (Portable); `tag-compare` 0.0 in both. The quiet run tightens every limit, which is what let a
single 0.1-an-operation step through: if it recurs, the floor (300 a run) is the term to revisit for the short rows,
not the code.

## Left open after the 2026-11-28 and 2026-11-29 rounds

Each with its measured reason; M1 Max unless said. (Later sections may have moved a row: the 2026-12-05 pass above.)

- **SHA-1/SHA-256 register assignment** (1 MB 1.07–1.13× the libraries): a three-instruction inline-assembly helper in
  CBytesCrypto pinning `sha256h`'s operands in place; the C probe took 93.4 → 85.1 cycles a block (−9%). Inline
  assembly is the user's decision (phase 5).
- **Multi-buffer (batch) hashing**: two to four messages interleaved on one core to hide the SHA instructions' latency,
  rows labelled "Bytes batch"; no competitor API, so it never helps a single-message row. Not started.
- **PBKDF2's output blocks in parallel**: helps only multi-block outputs (WinZip AES-256's 66 bytes: 4 SHA-1 blocks of
  1,000 iterations each). Not started.
- **An async form of the lane APIs** (over a task group): the lanes block their thread in `concurrentPerform`, and
  async callers offload the call (`BytesAsync`'s `offloaded(to:)`). Not started.
- **AES-GCM seal's fixed cost at 0–1,373 B** (1.27–1.46× BoringSSL after round 2; 1.18–1.34 on 2026-12-05): open is
  level, so it's seal's own; not found. Leads: the 7–9-block cases of `absorbAggregated` still copy the nine-entry
  tables to the stack (`Bytes/CRYPTO-OPTIMIZATION.md` §3.2.5); before round 2, 12.8% of short-message cycles were
  discarded to mispredicted loop exits (the AAD's and the tail's trip counts); round 2's step 6 (profile the rest,
  `Tools/counters` on `gcm-seal-0`/`-64`) wasn't run.
- **`sealBatches`' per-batch costs** (GCM seal 16 KB–1 MB 1.10–1.20×): peeling the first batch to drop nine `cbz` on
  `hashing` (about 2% of a batch's instructions); Karatsuba's middle factor in general registers; seven constant reloads
  a batch. Done on 2026-12-21 ("AES-GCM batch loops"): on the quiet machine, sealing is 0.98 (AES-128, 16 KB, a tie),
  0.93–0.95 of BoringSSL (AES-128 1 MB, AES-256 16 KB–1 MB), and opening 0.82 (AES-128) and 0.94–0.95 (AES-256).
- **Round 2's code-review leads**: counter mode's tail keeps the counter in memory; the portable remainder's up to four
  passes; `encrypt(_:)`'s stack-protector check.
- **ChaCha20-Poly1305 at 16–1,373 B** (seal 1.18–1.32×, open 1.20–1.23× at 16–64 B): the four-block vector pass's
  latency; no change identified.
- **AES-CTR at 1 MB** (1.13–1.25× CommonCrypto): 4.4 cycles a block against 3.8, about 12.5–12.9 vector µops a block.
- **The P-256 field product and RSA's Montgomery products against assembly** (P-256 1.09–1.31×; RSA verify
  1.23–1.33×, 9.6 instructions a product against 6.2): register allocation at the assembly level. On 2026-12-21 RSA's
  products became CIOS in four-limb windows, 5.6–5.9 instructions a product at the two multipliers' bound (a verify
  −37%/−33% instructions, −18%/−13% cycles at 2048/4096 bits: "2026-12-21: RSA Montgomery products"); on the quiet
  machine RSA verification now ties BoringSSL: 0.97 at 2048 bits (both paddings), 0.97 and 1.03 at 4096 (PKCS #1 v1.5,
  PSS), so RSA verify is off this list. On 2026-12-21
  P-256 got the dedicated order type and square and lost every saved flag in its products (signing −9.8%
  instructions, −7.7% cycles; ECDH −3.8%, −1.6%: that section); quiet, P-256 signing is 1.17–1.18× BoringSSL and ECDH
  1.22–1.23× (ECDH at 1.02× its instructions), and what's left is register allocation, the inline-assembly question
  considered separately.
- **Portable hashes against BoringSSL `NoAsm`**: SHA-1 1.20×, SHA-256 1.08×, SHA-512 1.05× (Swift's codegen of the
  unrolled rounds).
- **DIT around the symmetric ciphers**: about 38 ns an enable and restore, 30–37% of a 0-byte AEAD; off today, the
  user's decision. The Linux DIT path (`HWCAP_DIT`/`HWCAP_SB` through `getauxval`) was dropped: CBytesCrypto.h declares
  nothing without `__ARM_FEATURE_AES`, and it was untestable here.
- **`Builtin` intrinsics instead of the C shims**: optional, last; no speed expected (the shims are `always_inline`),
  and never for `sha512h` or `eor3`.
- **scrypt, and the composites' allocations and copies** (HPKE, TLS, X.509, DER, PEM): planned, not worked in these
  rounds (TLS record protection's copies went on 2026-12-05).
- **AES-CBC decryption** (Native7z's own code) has no comparison row.

## 2026-12-24: every other method (keys, curves, RSA signing, ChaCha20, short GCM, CTR, CBC, hashes)

**Apple M1 Max (8P+2E, 64 GB)**, macOS 27.3.1 (26C91), Swift 6.4.4, **under load** (other builds ran: 11–27): the least median of the rounds, each library in turn, so the ratios say more than the times. "Best
other" is the fastest of BoringSSL with its assembly, swift-crypto on it, CryptoKit, Security, and CommonCrypto; below 1.00 Bytes is faster, and within 0.05 of it is a tie ("Method").

| | Bytes | best other | ratio |
|---|--:|--:|--:|
| X25519 public key | 7.02 µs | 11.6 | **0.60** |
| X25519 shared secret | 21.8 µs | 31.5 | **0.69** |
| Ed25519 sign (BoringSSL's deterministic too), verify 64 B | 7.27, 23.0 µs | 12.2, 37.2 | **0.59, 0.62** |
| ML-KEM-768 generate, encapsulate, decapsulate | 6.86, 6.58, 3.59 µs | 27.2, 17.6, 21.1 | **0.25, 0.37, 0.17** |
| P-256 generate, public key | 10.1, 9.89 µs | 11.3, 11.0 | **0.89, 0.90** |
| P-256 sign digest, message | 13.0, 13.0 µs | 16.8, 16.8 | **0.78, 0.78** |
| P-256 ECDH | 40.2 µs | 41.6 | 0.97, a tie |
| P-256 verify digest, message | 42.1, 42.7 µs | 42.1, 42.1 | 1.00, 1.01, ties |
| P-384 generate, ECDH, sign, verify | 166, 168, 185, 158 µs | 353, 322, 337, 330 | **0.47, 0.52, 0.55, 0.48** |
| P-521 public key, ECDH, sign, verify | 245, 245, 346, 407 µs | 872, 897, 974, 940 | **0.28, 0.27, 0.35, 0.43** |
| RSA verify PKCS #1, 2048, 3072, 4096 | 11.9, 25.5, 43.8 µs | 13.0, 27.5, 46.8 | **0.92, 0.93, 0.94** |
| HPKE P-256 AES-256-GCM seal, open 32 B | 52.3, 44.3 µs | 57.1, 45.5 | **0.92**, 0.97 |
| ChaCha20-Poly1305, 0 B to 1 MB | | | **0.54–0.75** |
| AES-GCM, every key size, 0 B to 1 MB | | | **0.52–0.85** |
| AES-CTR 1 KB, 1 MB, 128 and 256 | | | **0.79–0.93** |
| AES-CBC decrypt 1 KB, 1 MB | | | **0.73–0.95** |
| QUIC header masks: AES-128, AES-256, ChaCha20 | | | **0.86, 0.86**, 0.97 |
| SHA-1, 224, 256 of 1 MB, and their HMACs | 0.44–0.45 ms | 0.43–0.45 | 1.00–1.04, ties |
| SHA-384, SHA-512 of 1 MB | 0.76 ms | 0.76 | 1.00, ties |
| SHA-224, SHA-256 64 B; HMACs of SHA-1, 224, 256 | | | **0.80–0.88** |
| SHA3-256, SHA3-512, 64 B; 1 MB | | | **0.46–0.47; 0.93–0.94** |
| MD5 64 B, 1 MB | | | **0.90, 0.95** |
| HKDF-SHA-256; PBKDF2-HMAC-SHA-1, SHA-256 | | | **0.87; 0.68, 0.73** |
| X.509 parse, P-384 and RSA-4096; P-256 key from DER, PEM | | | **0.24, 0.12; 0.42, 0.09** |

RSA signing and SHA-384/512 of 64 bytes are in the next section. A long hash is bounded by the hash instructions' latency, a chain nobody can shorten: every library takes the same cycles there.

- **Curves, 2026-12-24.** P-256's products are written as pairs that don't depend on each other, next to one another, so that two carry chains are in flight. The instruction counts didn't change; cycles did:
  doubling 367 → 335 (BoringSSL 306), full addition 608 → 566 (532), mixed addition 431 (402), five doublings in a row 315 each (307). `CryptoTiming`: ECDH 142.6 K → 138.4 K → 124.5 K cycles over two
  rounds, verify 151.6 K → 148.6 K → 131.9 K, sign 38.0 K → 35.9 K, public key 32.0 K → 29.9 K, P-384 ECDH 560 K → 515 K. The product is 40 cycles to BoringSSL's 55, the square 36 to 39: it's ahead there and
  behind in the point formulas, and the two cancel out.
  *Rejected*: lazy reduction (four limbs leave no headroom), five doublings inlined, δ = Z² computed earlier, the pairs out of line, an affine table for ECDH, a wider window for G (width 8: 4–6 KB for 1.1%), Q
  at width 5, a NEON scan of ECDH's table.
- **X25519's public key comes from Ed25519's table** of the base point's multiples (u = (1 + y)/(1 − y)), as BoringSSL's does: 18.9 → 7.0 µs. The ladder it replaces took 1.62 times BoringSSL's time.
- **P-521 is nine limbs of 58 bits**, its products written out (the carries are still loops of nine). With rolled loops ECDH took 4.7 times as long. No table for the base point yet.
- **RSA signing** is CRT with windows of 5 bits read by masks, and the public key's check against a fault. *Not done*: blinding, a cheaper way into Montgomery's form (7–8% of a verification).
- **ML-KEM** holds secrets in storage a class owns: `.span` of an `InlineArray` stored in a class can copy the whole array to the stack, secrets included. ML-KEM-1024 isn't there.
- **ChaCha20** rotates by `xar` where the CPU has SHA-3's instructions; the `usra` form stays for builds without them. *Rejected*: `xar` not tied to its first operand, the end's test inside the loop.
- **GCM of a few blocks** hashes what's in registers. Reading a group back for GHASH right after storing it took 222 or 269 cycles for 192 bytes, depending on where the stack was. *Rejected*: the last group with
  the tag at every multiple of 128 bytes.
- **CTR with 16 blocks in flight** was no clear gain over 12: 9% fewer cycles for 1 MB with AES-128, as many with AES-256, and it reloads keys from the stack.
- **Hashes**: SHA-256 of 1 MB 1,522 K → 1,365 K cycles, SHA-1 1,463 K → 1,380 K, MD5 5.07 M → 4.83 M, SHA3-256 3.74 M. *Rejected*: another order for SHA's schedule, Keccak's rounds interleaved with their spills,
  BoringSSL's rolling reduction.

## 2026-12-24: RSA signing and short SHA-512

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load about 23: the ratios are Bytes ÷ the best other library of the same run, least p50 of three rounds. The rows that the section before left
behind; no row loses to another library now.

| | Time before | Time now | Instructions before | Now |
|---|---:|---:|---:|---:|
| SHA-512 64 B | 1.06 | **0.87** | 1.14 | 0.95 |
| SHA-384 64 B | 1.07 | **0.88** | 1.14 | 0.96 |
| HMAC-SHA-512, 384 64 B | 1.04, 1.06 | **0.92, 0.92** | 1.03, 1.01 | 0.86, 0.85 |
| RSA-2048 sign, PKCS #1 | 0.98 | **0.84** | 1.06 | 0.96 |
| RSA-3072 sign, PKCS #1; PSS | 1.03; 1.02 | **0.89; 0.90** | 1.11 | 1.00 |
| RSA-4096 sign, PKCS #1; PSS | 1.05; 1.02 | **0.94; 0.94** | 1.09 | 1.03 |
| SHA-384, SHA-512 1 MB | 1.00 | 0.99, a tie | 0.87 | 0.86 |
| RSA verify, all sizes | 0.90–0.96 | 0.92–0.94 | 0.93–0.96 | 0.93–0.97 |

`CryptoTiming`, old and new, least of seven: SHA-512 of 64 bytes 332 → 304 cycles (908 → 758 instructions), an RSA-2048 signature 1.721 M → 1.487 M, RSA-4096 10.95 M → 10.02 M; long hashes, HMAC-SHA-256 and the
public operation the same.

- **SHA-512's constants were loaded before the first block**, all 40 vectors, and most spilled to the stack: 120 instructions of each call, whatever its length. They're read inside the loop now, at an index
  LLVM can't see through (`bytes_opaque_index`, an empty `asm`). The gate forbids stack operands there. Padding writes 16 bytes at a time, in every hash; SHA-512's digest is stored two words at once.
- **The products of an RSA exponentiation stay below R, not below the prime**: one masked subtraction instead of two passes, and the last reduction brings the value below the prime. The argument is at
  `RSALimbs.Finish`. The low product that Montgomery's multiplier cancels isn't computed; the table's masked read keeps its sums in vector registers; even entries of the table are squares; `s^q mod p` for the
  check takes two products, not a table.
- *Rejected*: windows of 6 bits (+2.7% cycles for 2048 bits, −0.15% for 4096); the constants through a span's pointer (copies the 640-byte table in each call); padding that rewrites the whole block
  (HMAC-SHA-256 3% slower); wide digest stores for SHA-1 and SHA-256 (HMAC 4%, HKDF 6% slower); Karatsuba, by arithmetic only (a 32-limb square is about 574 cycles, three of 16 limbs and their sums over 600).

## 2026-12-27: swift-crypto 5.4.0, whose BoringSSL has a new P-384

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, no other builds running. The reference went from swift-crypto 5.2.0 (BoringSSL 0226f30) to 5.4.0 (d6467d0). The old BoringSSL's times are
`cmp-round2-optimized`'s, on the same Mac model; the P-256 rows, which didn't change, show that the two compare (39, 16, 42 µs in both). p50, µs:

| | BoringSSL, 5.2.0 | BoringSSL, 5.4.0 | Bytes | CryptoKit | Bytes ÷ best other | Cycles, BoringSSL | Cycles, Bytes |
|---|---:|---:|---:|---:|---:|---:|---:|
| P-384 key generation | 347 | 26 | 160 | 959 | **6.15** | 81 K | 516 K |
| P-384 public key from private | 339 | 25 | 164 | 326 | **6.56** | 80 K | 514 K |
| P-384 sign digest | 364 | 29 | 179 | 328 | **6.17** | 93 K | 576 K |
| P-384 ECDH | 347 | 124 | 160 | 317 | **1.29** | 399 K | 514 K |
| P-384 verify digest | 364 | 145 | 154 | 313 | 1.06 | 454 K | 483 K |
| P-256 sign digest | 16 | 16 | 12 | 122 | 0.75 | | |
| P-256 ECDH, verify digest | 39, 42 | 39, 42 | 39, 42 | 117, 112 | 1.00, ties | | |

**P-384 was ours in every row, and isn't in any now** (sections above that say so are about 5.2.0). What BoringSSL has now that Bytes doesn't: a table for the base point (a signed multi-comb, 196 KB of source), which
the three rows with a factor of 6 are; an inversion by divsteps instead of an exponentiation; and the field and the point operations in ARM assembly, which is what's left in ECDH (1.29). Bytes' P-384 is still
`Residue`, the generic field, with the ladder for the base point too, where P-256 has its own field and table.

- The names changed: BoringSSL renames its symbols at link time now (`#pragma redefine_extname`), so Swift sees `EC_KEY_oct2priv`, not `CCryptoBoringSSL_EC_KEY_oct2priv`. The generator's substitutions all still apply.

**Everything else sampled** (100 rows, `bssl-540-others`, Bytes against BoringSSL only): no other method lost its place. Bytes ÷ BoringSSL: AES-GCM sealing 0.71–0.83, ChaCha20-Poly1305 0.62–0.73, AES-CTR 0.79, CBC 0.66,
Ed25519 0.62 and 0.59, X25519 0.64 and 0.70, P-521 0.28–0.36, ML-KEM-768 0.36–0.61, HPKE 0.86 and 0.88, RSA-2048 signing 0.93 and 0.98, verification 0.92, HKDF 0.93, PBKDF2 0.73, scrypt 0.96 (a tie), long SHA-2 ties. A
P-384 certificate parsed and its signature checked was 0.67 and is 1.02, a tie. BoringSSL is faster than in November's run in more than P-384: PBKDF2 93 → 74 µs, HKDF 0.39 → 0.31, HMAC-SHA-256 of 64 bytes 0.21 → 0.17,
X.509 parsing 13 → 7.5. Not run: BoringSSL's portable C (`--reference noasm`), whose P-384 is the old one (the new code needs the assembly).

## 2026-12-28: P-384 ahead again, P-521 and P-256 with the same comb

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, no other builds running. Baseline `curves-1228`, one interleaved run against BoringSSL (swift-crypto 5.4.0's, with its assembly) and CryptoKit; how it's done: `Bytes/Benchmarks/RESULTS-ecc.md`. p50, µs:

| | Bytes before (2026-12-27) | Bytes | BoringSSL | CryptoKit | Bytes ÷ best other |
|---|---:|---:|---:|---:|---:|
| P-384 key generation | 160 | 21 | 25 | 984 | 0.84 |
| P-384 public key from private | 164 | 21 | 25 | 317 | 0.84 |
| P-384 sign digest | 179 | 27 | 29 | 337 | 0.93 |
| P-384 ECDH | 160 | 99 | 128 | 316 | 0.77 |
| P-384 verify digest | 154 | 108 | 144 | 323 | 0.75 |
| P-521 public key from private | 245 | 52 | 879 | 949 | 0.06 |
| P-521 sign digest | 346 | 60 | 942 | 957 | 0.06 |
| P-521 ECDH | 245 | 212 | 869 | 913 | 0.24 |
| P-521 verify digest | 407 | 262 | 1,112 | 931 | 0.28 |
| P-256 key generation | | 9.4 | 11 | 354 | 0.85 |
| P-256 public key from private | | 9.4 | 11 | 118 | 0.86 |
| P-256 sign digest | 12 | 12 | 16 | 121 | 0.75 |
| P-256 ECDH, verify digest | 39, 42 | 40, 42 | 40, 41 | 117, 114 | 1.00, 1.02, ties |
| HPKE P-256 AES-256-GCM, seal and open 32 B | | 51, 41 | 58, 46 | 494, 132 | 0.88, 0.89 |
| X.509, P-384 self-signature checked | | 109 | 154 | | 0.71 |

P-521's "before" is from the section that added it. P-384's signing, at 0.93, is the closest row: BoringSSL needs 93 K cycles and Bytes 77 K by `CryptoTiming`, but this row also has what's around the arithmetic.

## 2026-12-31: AES key schedules in vector registers (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

`Tools/bench-rivals CryptoComparison CryptoComparisonBenchmarks 'AES-.*-CTR 1 KB.*'`. Cycles a key are the difference of the rows with a new key and with one kept.

| | Before | Now | Fastest other |
|---|---:|---:|---:|
| AES-128 key | 276 cycles | **74** | |
| AES-256 key | 930 cycles | **98** | |
| AES-128-CTR, 1 KB, new key | 1.60 of BoringSSL's cycles | **0.96** | BoringSSL |
| AES-256-CTR, 1 KB, new key | 3.10 | 1.01, a tie | BoringSSL |

A round key at a time (`tbl`, `aese`, two `ext`, XORs) in place of words in memory; 192-bit keys and the portable builds keep the loop. LLVM takes a shuffle apart that's XORed with something, into moves of single bytes through general registers (366 cycles
for a 256-bit key; hiding the zeros from it instead: 636): each result passes `bytes_in_register`, an empty `asm`. `Tools/ct-check`: all 18 AES rows the same; `SecretScan --strict` finds what it found before.

## 2026-12-31: the curves against AWS-LC (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

`Tools/bench-rivals --rounds 3 CryptoComparison CryptoComparisonBenchmarks`, others building: thousands of cycles of one core.

| | Bytes before | Bytes | AWS-LC | BoringSSL | Bytes ÷ the faster of the two |
|---|---:|---:|---:|---:|---:|
| X25519 public key from private | 20.5 | **15.7** | 16.8 | 31.6 | 0.94 |
| X25519 shared secret | 64.1 | 62.7 | **57.1** | 88.7 | 1.10 |
| Ed25519 sign 64 B | 22.0 | **17.1** | 18.5 | 33.5 | 0.93 |
| Ed25519 verify 64 B | 65.4 | **64.0** | 83.9 | 106.8 | 0.76 |
| P-256 key generation | 26.4 | **23.5** | 36.6 | 29.3 | 0.80 |
| P-256 public key from private | 25.9 | 23.1 | **22.8** | 29.0 | 1.01 |
| P-256 sign digest | 34.8 | **30.6** | 53.1 | 44.9 | 0.68 |
| P-256 ECDH | 106.1 | **94.2** | 96.1 | 107.0 | 0.98 |
| P-256 verify digest | 115.0 | **109.5** | 114.5 | 112.5 | 0.97 |

A faster inversion for every curve, a signed comb for Ed25519 and X25519's public key, and a shorter reduction and runs of doublings for P-256. What was measured, what was rejected, and what's left of the shared secret's gap:
`Bytes/Benchmarks/RESULTS-ecc.md`, the section of the same day.

## 2026-12-31, evening: every row on the final code (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 3)

`Tools/bench-rivals CryptoComparison CryptoComparisonBenchmarks`: 741 rows in processes of their own, three rounds in turn, medians. One pass, everyone in turn, nothing else running; raw output `~/Scratch/comparisons-1231.noindex/first`. Each of the 154 things compared by the cycles of our best form against the best of CryptoKit, Security, CommonCrypto, BoringSSL, swift-crypto, and AWS-LC. **Ahead in 136, level in 9,
behind in 9**, of which only the X25519 shared secret by more than 3%, and only it by time too.

| | Rows | Ahead | Level | Behind | Our cycles, best other = 1 |
|---|--:|--:|--:|--:|---|
| SHA-1 | 2 | 1 | 1 | 0 | 0.95 to 1.00 |
| HMAC | 10 | 5 | 3 | 2 | 0.81 to 1.03 |
| SHA-224 | 2 | 0 | 2 | 0 | 0.99 to 1.00 |
| SHA-256 | 2 | 0 | 2 | 0 | 0.99 to 1.00 |
| SHA-384 | 2 | 2 | 0 | 0 | 0.97 to 0.99 |
| SHA-512 | 2 | 2 | 0 | 0 | 0.96 to 0.99 |
| SHA3 | 4 | 4 | 0 | 0 | 0.54 to 0.95 |
| MD5 | 2 | 2 | 0 | 0 | 0.95 to 0.96 |
| HKDF | 1 | 1 | 0 | 0 | 0.92 |
| PBKDF2 | 3 | 3 | 0 | 0 | 0.69 to 0.71 |
| AES-128-CTR | 4 | 4 | 0 | 0 | 0.90 to 0.96 |
| AES-256-CTR | 4 | 3 | 1 | 0 | 0.91 to 1.01 |
| AES-128-CBC | 2 | 2 | 0 | 0 | 0.89 to 0.98 |
| QUIC | 3 | 3 | 0 | 0 | 0.85 to 0.89 |
| AES-256-CBC | 2 | 2 | 0 | 0 | 0.91 to 0.92 |
| AES-128-GCM | 14 | 14 | 0 | 0 | 0.41 to 0.88 |
| AES-192-GCM | 14 | 14 | 0 | 0 | 0.42 to 0.88 |
| AES-256-GCM | 14 | 14 | 0 | 0 | 0.44 to 0.89 |
| ChaCha20-Poly1305 | 14 | 14 | 0 | 0 | 0.47 to 0.76 |
| scrypt | 2 | 2 | 0 | 0 | 0.98 to 0.98 |
| P-256 | 9 | 8 | 0 | 1 | 0.09 to 1.02 |
| P-384 | 7 | 7 | 0 | 0 | 0.78 to 0.90 |
| X25519 | 2 | 1 | 0 | 1 | 0.94 to 1.10 |
| Ed25519 | 2 | 2 | 0 | 0 | 0.76 to 0.94 |
| RSA-2048 | 6 | 4 | 0 | 2 | 0.50 to 1.03 |
| RSA-3072 | 6 | 5 | 0 | 1 | 0.53 to 1.01 |
| RSA-4096 | 6 | 4 | 0 | 2 | 0.56 to 1.02 |
| P-521 | 4 | 4 | 0 | 0 | 0.06 to 0.31 |
| HPKE | 2 | 2 | 0 | 0 | 0.78 to 0.78 |
| ML-KEM-768 | 3 | 3 | 0 | 0 | 0.41 to 0.64 |
| X.509 | 4 | 4 | 0 | 0 | 0.12 to 0.74 |
| **all** | **154** | **136** | **9** | **9** | |

| Behind | Cycles | Time | Against |
|---|--:|--:|---|
| X25519 shared secret | 1.10 | 1.12 | AWS-LC |
| RSA-2048 sign PKCS #1 v1.5 SHA-256 | 1.03 | 1.06 (level) | AWS-LC |
| HMAC-SHA-384 64 B | 1.03 | 1.05 (level) | BoringSSL |
| HMAC-SHA-512 64 B | 1.03 | 1.03 (level) | BoringSSL |
| RSA-2048 sign PSS SHA-256 | 1.03 | 1.00 (level) | AWS-LC |
| P-256 public key from private | 1.02 | 1.02 (level) | AWS-LC |
| RSA-4096 sign PKCS #1 v1.5 SHA-256 | 1.02 | 1.01 (level) | AWS-LC |
| RSA-4096 sign PSS SHA-256 | 1.02 | 1.02 (level) | AWS-LC |
| RSA-3072 sign PKCS #1 v1.5 SHA-256 | 1.01 | 1.01 (level) | BoringSSL |

The hashes of 64 bytes and 1 MB that are level (SHA-1, SHA-224, SHA-256) are bound by the same instructions of the CPU. RSA signing and the two HMACs were left at that before (`../Writeups/Comparisons-Plan-2026-12-30.md`).

## 2027-01-01: X25519 and RSA signing on both sets of multipliers (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

`Tools/bench-rivals --rounds 3 CryptoComparison CryptoComparisonBenchmarks`, others building: thousands of cycles of one core. "Before" is our ratio in the section before this one, measured the same way.

| | Bytes | AWS-LC | BoringSSL | CryptoKit or Security | Bytes ÷ the best other | Before |
|---|---:|---:|---:|---:|---:|---:|
| X25519 shared secret | **46.3** | 57.2 | 88.7 | 99.9 | **0.81** | 1.10 |
| RSA-2048 sign PKCS #1 v1.5 SHA-256 | **1,296** | 1,327 | 1,443 | 3,289 | **0.98** | 1.03 |
| RSA-2048 sign PSS SHA-256 | **1,300** | 1,340 | 1,446 | 3,310 | **0.97** | 1.03 |
| RSA-3072 sign PKCS #1 v1.5 SHA-256 | **3,832** | 4,354 | 4,276 | 9,208 | **0.90** | 1.01 |
| RSA-3072 sign PSS SHA-256 | **4,182** | 4,379 | 4,284 | 9,241 | **0.98** | |
| RSA-4096 sign PKCS #1 v1.5 SHA-256 | **8,421** | 9,355 | 9,568 | 20,677 | **0.90** | 1.02 |
| RSA-4096 sign PSS SHA-256 | **8,823** | 9,388 | 9,568 | 20,660 | **0.94** | 1.02 |

Ahead in all seven by cycles. By time too but for RSA-2048 (0.96 and 0.97) and RSA-3072 PSS (0.97), where the difference is within the runs' spread: level. Still behind: HMAC-SHA-384 and HMAC-SHA-512 of 64 bytes (1.03) and P-256's public key (1.02), not looked at this time.

PSS takes 350,000 to 400,000 cycles more than PKCS #1 v1.5 with the longer keys, for the same exponentiations and as many instructions. Where the workspace lies on the stack is the likely reason; it wasn't looked into.


How it's done, and what was tried: `Bytes/Benchmarks/RESULTS-ecc.md` and `RESULTS-rsa.md`, the sections of the same day.
