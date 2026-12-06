# CryptoComparison: BytesCrypto against CryptoKit, Security, CommonCrypto, BoringSSL, and swift-crypto

M1 Max, macOS 27.2, Xcode 27.3 (Swift 6.4.4), idle machine. Plan, review, and progress:
`Writeups/Crypto-Performance-Plan-2026-11-28.md`. Which implementations each row has: `MATRIX.md`. Read a baseline as one
line per row with `Tools/bench-table CryptoComparison --pivot Bytes --metric 'wall clock' --filter '^(?!Allocations)' NAME`
(the last column is Bytes ÷ the best other: below 1 is a win).

```sh
Tools/test-data fetch swift-crypto-boring     # swift-crypto 5.2.0 patched onto BoringSSL (once)
CryptoComparison/bench baseline update NAME --no-progress                 # optimized Bytes, BoringSSL's assembly
CryptoComparison/bench portable --reference noasm baseline update NAME …  # portable Bytes, BoringSSL's portable C
CryptoComparison/bench check-references                                   # swift-crypto calls no Apple crypto
```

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

## 2026-11-28: phase 3, the curves (baseline `cmp-phase3-curves`)

Time per operation in µs; Bytes ÷ best other. What changed: `Writeups/Crypto-Performance-Plan-2026-11-28.md`,
progress, phase 3.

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

## 2026-11-28: the final run (baseline `cmp-final-optimized`: optimized Bytes, BoringSSL with assembly)

After the review's fixes (the contests' poisoning and harness changes included). Bytes ÷ best other, time per operation.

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

Plan, review, and per-step counts: `Writeups/Crypto-Performance-Round2-2026-11-29.md`. The leads came from writing and
reviewing `Bytes/CRYPTO-OPTIMIZATION.md`:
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

## 2026-12-05: the M3 Ultra benchmark pass (baselines `m3u-1205-before` → `m3u-1205-crypto` → `m3u-1205-after`)

Optimized Bytes, BoringSSL with assembly, every package at its latest version (swift-crypto, BoringSSL, and the rest:
`Writeups/Perf-Pass-Plan-2026-12-05.md`, phase 1). Other sessions kept the load at 12–27: instructions carry the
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
