# CryptoComparison: BytesCrypto against CryptoKit, Security, CommonCrypto, BoringSSL, and swift-crypto

M1 Max, macOS 27.2, Xcode 27.3 (Swift 6.4.4), idle machine, unless a section says otherwise. How rows are judged:
"Method" below; what each phase changed: its section. Which implementations each row has: `MATRIX.md`. Read a
baseline as one line per row with `Tools/bench-table CryptoComparison --pivot Bytes --metric 'wall clock' --filter '^(?!Allocations)' NAME`
(the last column is Bytes ÷ the best other: below 1 is a win).

```sh
Tools/test-data fetch swift-crypto-boring     # swift-crypto 5.2.0 patched onto BoringSSL (once)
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
- **The reference is test data**: `Tools/test-data`'s `swift-crypto-boring`, swift-crypto 5.2.0 patched (BoringSSL
  linked on Darwin; the `canImport(CryptoKit)` and `canImport(CommonCrypto)` gates behind `CRYPTO_FORCE_BORINGSSL`;
  `CCryptoBoringSSL` a product; a `NoAsm` trait defining `OPENSSL_NO_ASM`). Unpatched, `Crypto` re-exports CryptoKit
  on Darwin, and its PBKDF2 used CommonCrypto and refuses under 210,000 rounds (the rows use `unsafeUncheckedRounds:`).
  `bench check-references` checks every product's undefined symbols (172 swift-crypto objects, no Apple crypto).
- **Flavors**: every Bytes build runs against BoringSSL's assembly; the portable builds also run against `NoAsm`, the
  bar they must beat (probed: `EVP_has_aes_hardware` 0, AES-128-GCM 1 MB 155 → 8,276 µs, P-256 sign 17 → 67 µs).
  CryptoKit, Security, and CommonCrypto keep the hardware's code in every build.
- **Machine code checked**: `codegen.txt`, run by `codegen-check`: each hot loop's `Tools/loops --require`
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
  a batch.
- **Round 2's code-review leads**: counter mode's tail keeps the counter in memory; the portable remainder's up to four
  passes; `encrypt(_:)`'s stack-protector check.
- **ChaCha20-Poly1305 at 16–1,373 B** (seal 1.18–1.32×, open 1.20–1.23× at 16–64 B): the four-block vector pass's
  latency; no change identified.
- **AES-CTR at 1 MB** (1.13–1.25× CommonCrypto): 4.4 cycles a block against 3.8, about 12.5–12.9 vector µops a block.
- **The P-256 field product and RSA's Montgomery products against assembly** (P-256 1.09–1.31×; RSA verify
  1.23–1.33×, 9.6 instructions a product against 6.2): register allocation at the assembly level.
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
