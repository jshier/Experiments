# Elliptic curves in BytesCrypto: P-256, P-384, HPKE (2026-11-18)

P-256 and P-384 in Swift (no C, no assembly): field and group arithmetic, ECDSA verification, ECDH, key formats
(X9.63, SEC 1, PKCS #8, SubjectPublicKeyInfo, PEM), strict DER reading, and HPKE (RFC 9180) base mode with
DHKEM(P-256, HKDF-SHA256). (Since 2026-11-19 keys read DER through the same parser as X.509, `AlignedBytesReader.
readASN1Contents(_:)` and `ASN1DER.swift`, in place of their own `DERReader`; keys and signatures also write DER and
PEM, `derRepresentation`/`pemRepresentation`; HPKE's `Sender` and `Recipient` are `~Copyable`: Bytes' RESULTS.md.) Benchmarked against CryptoKit (corecrypto). Results of the CompressionBenchmarks target's
`ECCBenchmarks.swift`: one operation per iteration, keys parsed beforehand, a 64-byte message (hashed in both).

## Results

Baseline `ecc-final`, run under the shared benchmark lock (p50; times in µs, instructions in thousands, mallocs per
operation):

| Operation | Bytes µs | CryptoKit µs | Bytes instr. | CryptoKit instr. | Bytes mallocs | CryptoKit mallocs |
|---|---|---|---|---|---|---|
| ECDSA verify P-256 (SHA-256, 64 B) | 54 | 91 | 812 | 1,757 | 0 | 3 |
| ECDSA verify P-256, DER parsed each time | 51 | | 819 | | 0 | |
| ECDSA verify P-384 (SHA-384, 64 B) | 206 | 227 | 2,818 | 4,211 | 0 | 3 |
| ECDH P-256 | 52 | 89 | 818 | 1,826 | 0 | 2 |
| ECDH P-384 | 189 | 244 | 2,951 | 4,317 | 0 | 2 |
| HPKE open, P-256 + AES-256-GCM, 32 B (context setup + open) | 61 | 105 | 849 | 2,101 | 0 | 150 |

Bytes is ahead of CryptoKit on every operation here: 1.7x on P-256, 1.1–1.3x on P-384, with half the instructions on
P-256. (CryptoKit's numbers include its API's costs, `Data` and key objects, which a 50 µs operation hardly notices;
where its time goes inside corecrypto wasn't investigated.) None of the Bytes operations allocates (thresholds at 0 in `Thresholds/CompressionBenchmarks.Allocations:*`); CryptoKit's
allocate 2–3 times per ECDSA or ECDH call and 150 times per HPKE context.

## Correctness

- Wycheproof (pinned in `Tools/test-data`), every vector, valid and invalid:
  - ECDSA: P-256/SHA-256 DER 484 (174 valid, 310 invalid), P1363 262 (173, 89); P-384/SHA-384 DER 504 (194, 310),
    P1363 280 (193, 87). DER reading rejects every BER form (long-form lengths that fit the short form,
    leading zeros, indefinite lengths, trailing bytes); r and s outside [1, n − 1]; signatures of the wrong size.
  - ECDH: P-256 SubjectPublicKeyInfo 612 (330 valid, 52 invalid, 230 acceptable), X9.63 points 355 (330, 24, 1),
    P-384 SubjectPublicKeyInfo 1047 (771, 46, 230). Of the acceptable ones, compressed points are accepted (with the
    right secret); BER encodings and explicit curve parameters are rejected.
- CryptoKit, both curves: random keys and signatures (DER, raw, digest), public keys from private ones, shared
  secrets, PEM/DER/X9.63 private keys, compressed points; a P-384 key verifying a SHA-256 digest.
- OpenSSL: `openssl ecparam -genkey` SEC 1 PEM (with its "EC PARAMETERS" block), P-256 and P-384.
- HPKE: RFC 9180's vectors for DHKEM(P-256, HKDF-SHA256)/HKDF-SHA256 with AES-128-GCM, AES-256-GCM, and
  ChaCha20-Poly1305 (`Tools/test-data fetch rfc9180`): DeriveKeyPair, enc, the key schedule, all 257 encryptions,
  and the exports. CryptoKit both ways for each AEAD. A vector made with CryptoKit as Apple's firmware archives wrap
  their keys. And a real iOS `.dmg.aea`: its `com.apple.wkms.fcs-response` opened with the key from Apple's server
  gave the expected archive key (`AEA_FCS_SAMPLE=dir swift test --filter realArchive`; the material isn't checked
  in).
- The field: random values checked for x·x⁻¹ = 1 (Fermat and binary inversions agree), x² = x·x, and the encoding
  round trip, for all four moduli; the moduli's constants checked against each other.

Run the tests in release when iterating: `swift test -c release -Xswiftc -enable-testing --filter 'ECC|HPKE'`
takes under a second; the debug build takes about four and a half minutes (Wycheproof's P-384 ECDH vectors alone,
four).

## Optimization log

Instructions per operation (thousands), each step against the previous; time is only indicative (other agents were
building and benchmarking).

| Step | P-256 verify | P-384 verify | P-256 ECDH | P-384 ECDH | HPKE open |
|---|---|---|---|---|---|
| v1: complete projective formulas everywhere, generic CIOS Montgomery, Fermat inversions | 1,422 | 5,308 | 1,138 | 4,395 | 1,168 |
| v2: P-256's special reduction (m·2⁹⁶ + m·c·2¹⁹²) | +5% | 0 | +7% | 0 | +7% |
| v3: rows as LLVM wide integers (i384/i512 adds) | +6% | +16% | +10% | +15% | +10% |
| v4: verification in Jacobian coordinates, width-7 NAF of u₁ over a static table of G's odd multiples, width-4 NAF of u₂ | 890 (−37%) | 3,314 (−38%) | | | |
| v5: dedicated Montgomery squaring | +5% | −4% | +2% | −2% | +2% |
| v6: constant-time ladder in Jacobian coordinates | | | 820 (−28%) | 3,160 (−28%) | 851 (−27%) |
| v7: s⁻¹ by binary extended Euclid (variable time; s is public) | 825 (−8%) | 2,984 (−8%) | | | |
| v8: Montgomery rows written out for 4 and 6 limbs | 0 | −2% | 0 | −3% | 0 |
| v9: the square's reduction written out (6 limbs) | +1% | −3% | 0 | −4% | 0 |
| v10: the dedicated square for P-256 too, its reduction written out | +3% | 0 | +5% | 0 | +5% |
| final (v9) | 812 | 2,818 | 818 | 2,951 | 849 |

From v1 to final: verification −43% (P-256) and −47% (P-384), ECDH −28% and −33%, HPKE −27%.
v2, v3, v10 and v5's P-256 square were reverted. Kept: v4, v6, v7, v8, v9, and the square for P-384 only.

## What worked, what didn't

- **Jacobian coordinates over complete formulas, also in constant time.** Renes–Costello–Batina's complete
  formulas have no special cases, so the first ladder was branch-free by construction, but a doubling costs 8M + 3S
  against Jacobian's 3M + 5S. In the fixed-window ladder only two special cases can occur (the accumulator still at
  the identity during leading zero windows, and a zero window): for k < n, the accumulator before window j's
  addition is 16k'·P with 16k' + d ≤ k < n, so 16k' = ±d (mod n) only when k' = 0. Computing the addition anyway and
  choosing among sum, entry, and accumulator with masks removed 28% of ECDH's instructions.
- **Verification is all public:** NAFs (width 7 for u₁ over 64 precomputed affine multiples of G, mixed additions;
  width 4 for u₂ over 8 Jacobian multiples of Q), comparing r·Z² with X instead of inverting Z, and inverting s by
  binary extended Euclid instead of Fermat: −42% together.
- **Written-out Montgomery rows.** LLVM kept the row loop rolled even with a constant trip count, so `t` lived in
  memory (loads and stores in every row). Calling an `@inline(__always)` row function four or six times by hand
  kept it in registers: P-384 −3 to −4% instructions per step, and −13 to −15% time, as loads and stores went.
- **What didn't:** P-256's shift-and-one-product reduction (the trick OpenSSL's assembly uses) cost 7% more
  instructions: LLVM already turns the products by its constant limbs into cheap sequences, and the special form
  needs extra carry handling. Sums of LLVM wide integers (`Builtin.Int384`, one adds/adcs chain per row instead of
  materialized carries) cut a standalone multiply from 284 to 185 instructions but cost 10–16% inlined into the
  point formulas (register pressure); a microbenchmark of the multiply alone didn't predict either. A dedicated
  square (cross products once) only paid off for 6 limbs, once its loops were written out.
- **Not tried, or left out:** Booth-recoded signed windows for the ladder (about 6% fewer additions, but signed digits
  bring partial values near n and the special-case argument above would need redoing); addition chains for the
  Fermat inversions (about 50 multiplications of ~3,500); a fixed-base comb for deriving public keys (key parsing
  isn't measured); ECDSA signing.

## Constant time

- Constant-time in the private key: ECDH and deriving a public key (`JacobianPoint.multiply`, then a Fermat
  inversion). Every window does four doublings and one addition; the table entry is read by visiting all 15 entries
  under masks (compiled to `csel`), and the addition's special cases are resolved with masks. Field arithmetic has
  no data-dependent branches (carries by arithmetic, the final subtraction by mask). In the compiled ladder every
  conditional branch tests a loop counter, a public table index's parity while building the table, or the stack
  guard (checked with objdump).
- Not constant-time: verification (public inputs), the binary inversion (used only for s), parsing (whether a key is
  well formed, including its range check and the comparison of an embedded public key).

## Lessons (for AGENTS.md)

- **Elliptic curves: Jacobian coordinates with masked special cases beat complete formulas for constant-time ladders**
  (−28% ECDH instructions). Prove which cases can arise for scalars below n, compute the addition anyway, and select.
- **Write out fixed-count outer loops of multi-limb arithmetic.** LLVM didn't unroll Montgomery's row loop even with a
  constant trip count; four or six explicit calls of an `@inline(__always)` row kept the accumulator in registers
  (P-384 −13% time, −3% instructions). Check with `Tools/loops`: the point formulas should show no loops.
- **A standalone microbenchmark of a field multiply doesn't predict it inlined into point formulas:** wide-integer
  rows (i384) and P-256's special reduction both won alone and lost in context. Measure the whole operation.
- **Public scalars take variable-time algorithms:** NAFs and binary inversion for ECDSA verification (−8% for s⁻¹
  alone), constant-time code only where a secret is involved.
- **`#expect` can't take spans as arguments of the call it checks** (`#expect(key.isValid(sig, for: bytes.span.bytes))`
  fails to compile): wrap with array-taking helpers. Nested `#require` inside `#require` doesn't compile either.
- **Fast iteration on crypto tests:** `swift test -c release -Xswiftc -enable-testing` keeps `@testable` working;
  EC arithmetic in debug builds is several hundred times slower (Wycheproof's ECC files: 0.6 s against 260 s).

## X25519 (2026-12-23)

Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4. Baseline `x25519` (p50; one operation, the peer's 32 bytes
parsed each time), other work running beside it. Cycles from a probe that ran both in one process.

| Operation | Bytes µs | CryptoKit µs | Bytes instr. | CryptoKit instr. | Bytes cycles | CryptoKit cycles |
|---|---|---|---|---|---|---|
| X25519 shared secret | 19 | 29 | 247 K | 460 K | 66 K | 99 K |
| X25519 public key from a private one | 17 | 29 | 229 K | 462 K | 59 K | |
| P-256 ECDH, the same run | 37 | 92 | 489 K | 1,828 K | | |

No mallocs or system calls (`Allocations:ECDH_X25519`: a key from its bytes, then the secret with a peer's bytes).

- **Four 64-bit limbs, not five of 51 bits**: 65.7 K cycles and 243.8 K instructions a secret against 75.5 K and 325 K, the same
  ladder over both in one probe. A product is 16 `mul`/`umulh` pairs and 4 for the fold, against 25.
- **Carries dropped by a bound**: a product folds everything from bit 255 up, so it's below 2²⁵⁵ + 2²⁴, and the sum of two such
  values needs no second carry chain, only 38 added to its lowest limb (`Curve25519Field`'s "tight" and "loose").
- **No conditional swap**: swapping the two points only changes the sign of a difference that's squared, so the scalar's bit
  chooses which point is doubled (67.5 K → 65.7 K cycles).
- **Order within a step**: the two cross products first, then the doubling's squares; the squares first was 68.4 K cycles, the
  whole addition first 71.4 K.
- A step is 885 instructions and about 227 cycles, 330 of them multiplications: 165 cycles if the two multipliers were never
  idle. The inversion (Fermat, 254 squarings, each waiting for the last) is 7.8 K cycles, 12%.
- The 512-bit product and square moved from `P256Field` to `WideProduct`, which both fields use: P-256's instruction counts are
  unchanged (ECDH 485.8 K, a public key 128.1 K, a signature 184.9 K before and after).
- Not done: public keys by a comb on the Edwards form (P-256's comb makes one in 32 K cycles, the ladder here takes 59 K), and an
  inversion by divsteps.

Correct: RFC 7748's vectors (5.2 with 1 and 1,000 iterations, 6.1), all 518 of Wycheproof's (31 give an all-zero secret, refused
with `BytesError.invalidValue`), 1,000 random key pairs against CryptoKit, and the field at its limbs' extremes against schoolbook
arithmetic. The Portable and no-C builds ran the fast set (one Wycheproof vector of each class, one iteration, 8 random pairs).

Constant time (`Tools/ct-check --gates`, seven keys): 245,064 instructions a secret and 226,413 a public key, spread 10 and 6 against
noise of 14 and 19, the same. The ladder's only conditional branches are its bit counter's and the stack guard's (a `nobranch` row
of `codegen-gates.tsv`), and no load depends on a secret (`Tools/calls --loads`).

## P-384's own field, and a signed comb for every NIST curve (2026-12-28)

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4. `CryptoTiming`, the committed code (`5d5003c`) and the new one interleaved, per operation (thousands; cycles in the last three columns). Against other libraries: `CryptoComparison/RESULTS.md`, the same day.

| Operation | Instructions before | after | | Cycles before | after | |
|---|---:|---:|---:|---:|---:|---:|
| P-384 public key | 1,851 | 254 | −86.3% | 514 | 67.9 | −86.8% |
| P-384 sign | 2,010 | 287 | −85.7% | 567 | 77.1 | −86.4% |
| P-384 ECDH | 1,853 | 1,119 | −39.6% | 515 | 315 | −38.9% |
| P-521 public key | 2,696 | 588 | −78.2% | 766 | 156 | −79.6% |
| P-521 sign | 3,645 | 648 | −82.2% | 1,034 | 173 | −83.3% |
| P-521 ECDH | 2,696 | 2,418 | −10.3% | 765 | 688 | −10.2% |
| P-521 verify | 4,300 | 2,877 | −33.1% | 1,234 | 818 | −33.7% |
| P-256 public key | 117.8 | 111.9 | −5.0% | 30.4 | 29.3 | −3.5% |
| P-256 sign | 137.7 | 131.8 | −4.3% | 35.8 | 34.9 | −2.6% |
| P-256 ECDH | 453.2 | 450.2 | −0.7% | 125.0 | 124.7 | −0.3% |

X25519, its public key, and Ed25519's signing don't change. The portable build, the same way: P-256 public key 118.1 -> 117.2 K instructions, P-384 1,851 -> 266 K and ECDH 1,853 -> 1,119 K, P-521 2,696 -> 612 K and ECDH 2,696 -> 2,434 K.

- **The comb** (Hamburg's signed multi-comb, `SignedCombShape`): k, or n − k, is made odd and written with digits of ±1 only; a block's entry is chosen by its teeth's digits, and `spacing` passes share the blocks.

| | teeth, spacing, blocks (the top one's teeth) | Digits | Entries | Table |
|---|---|---:|---:|---:|
| P-256 | 6, 4, 11 (4) | 256 | 328 | 21 KB (151 KB of 7-bit windows before) |
| P-384 | 6, 4, 16 (6) | 384 | 512 | 48 KB |
| P-521 | 6, 8, 11 (5) | 520 | 336 | 48 KB |

  No addition in it can meet equal or opposite points or the identity (the argument is at `signedCombMultiply`; `checkP256Comb` and its siblings look for it in the tests, and the review simulated it over the integers), so it's the plain mixed addition.
- **`P384Field` holds plain values**, reduced by folding with 2³⁸⁴ ≡ 2¹²⁸ + 2⁹⁶ − 2³² + 1 twice and one conditional subtraction. The order keeps Montgomery's form (`P384Scalar`).
- **Inversions by divsteps for any number of limbs** (`WideSafeGCD`, over the rounds that P-256's have): 15 rounds of 59 steps for 384 bits, 21 for 521, in constant time, and a variable-time form for public values. Fermat's had 450 products and more.
- **The ladders of P-384 and P-521 have their table in affine coordinates**, made with one inversion (variable-time: the point is the peer's), so that every addition is a mixed one. Verification on P-521 has a static table of G's odd multiples.
- **Not taken** (until 2026-12-31, below): a comb of this kind for Ed25519 and X25519's public key. 51 or 52 additions instead of 64 save about 85 products, and reading 320 to 900 more entries costs as much.

Correct: all of Wycheproof's vectors for the three curves, CryptoKit both ways, the combs against the ladders on every edge scalar, both inversions against Fermat's, the tables against what the arithmetic makes (93 tests in the bulk set). Constant time: `ct-gates.tsv`'s rows for
the curves are `same` in the default, portable, and no-C builds, now with (n − 1)/2 and its neighbours, where k turns into n − k, among the secrets; `nobranch` rows for the recoding and the inversions; `SecretScan --strict` as before. An independent review, with probes of
its own (428,800 products at the reduction's edges, 35,000 scalars, 60,000 inversions), found no defect.

## 2026-12-31: every curve's inversion, P-256's reduction, and a comb for Ed25519

Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, others building: cycles of one core. `Tools/bench-rivals --rounds 3 CryptoComparison CryptoComparisonBenchmarks`, before and after in runs of their own, thousands an operation. The last column
is our cycles over AWS-LC's (Homebrew's, with s2n-bignum's assembly) in the same run.

| Operation | Cycles before | after | Instructions before | after | ÷ AWS-LC before | after |
|---|---:|---:|---:|---:|---:|---:|
| X25519 public key | 20.5 | 15.7 | 85.7 | 68.4 | 1.22 | **0.94** |
| X25519 shared secret | 64.1 | 62.7 | 250.1 | 241.3 | 1.12 | 1.10 |
| Ed25519 sign, 64 B | 22.0 | 17.1 | 88.3 | 71.0 | 1.19 | **0.93** |
| Ed25519 verify, 64 B | 65.4 | 64.0 | 256.5 | 247.7 | 0.78 | 0.76 |
| P-256 key generation | 26.4 | 23.5 | 114.1 | 99.5 | 0.72 | 0.64 |
| P-256 public key | 25.9 | 23.1 | 112.1 | 97.4 | 1.13 | 1.01 |
| P-256 sign digest | 34.8 | 30.6 | 143.7 | 120.4 | 0.66 | 0.58 |
| P-256 ECDH | 106.1 | 94.2 | 450.0 | 408.0 | 1.11 | **0.98** |
| P-256 verify digest | 115.0 | 109.5 | 489.1 | 468.5 | 1.01 | **0.96** |

The "after" run still read the NIST combs' entries ahead; the code as it is doesn't. `CryptoTiming`, which compared the two, found no difference (P-256 public key 23.2 K and 23.3 K cycles). By the same tool, before the reduction's change and that one, P-384's
ECDH went from 273.0 K to 263.0 K cycles.

What changed (cycles of the pieces are from a probe with the same sources):

- **Divsteps twenty at a time** (`Divsteps.Batch`): 20 bits of f share a word with f's row of the matrix, g's likewise, so that one addition does what took three. A round takes 310 cycles and 793 instructions, from 438 and 1,679; an inversion
  modulo 2²⁵⁵ − 19 3,608 cycles, from 4,963. s2n-bignum's for P-256 takes 3,312. Every curve's inversion uses it.
- **Ed25519's signed comb** (five teeth, spacing 4, 13 blocks; 200 entries, 19 KB): 51 additions and 3 doublings in place of 64 and 4, and each entry read before the addition of the one before it. [k]B went from 14.4 K cycles to 12.7 K by reading ahead with the
  old windows and a cheaper scan and sign, and to 11.2 K with the comb. The section above turned the comb down because the reading costs as much as the additions saved. Alone it does; beside an addition, whose units it doesn't use, it nearly doesn't.
- **P-256's reduction in a window of four words**: a round no longer carries on through the words above it, and the product's upper half is added once at the end. 7 instructions fewer a product; five doublings 1,245 → 1,168 cycles, a mixed addition 349 → 325.
- **Runs of doublings in modified Jacobian coordinates** (`doubled(times:)`, the ladders of P-256 and P-384): as many products, three deep and not four. Five doublings of P-256 1,325 → 1,245 cycles, before the reduction's change.
- **The ladder's table read in vectors**, before the doublings; a comb row's digits moved together at once and not one by one.

Tried and rejected:

| Variant | Result |
|---|---|
| Divsteps written with `?:` | branches on the secret (their 189 cycles a round were the branch predictor's) |
| The next steps' values computed ahead, by masks | 320 to 372 cycles a round against 310 |
| f and g in words apart from the matrix's, two batches of 30 and 29 | 306 cycles a round, for 1,097 instructions against 793; an inversion 1.2% faster |
| Ed25519's comb with six teeth | 3% fewer cycles for a table of 31 KB and not 19 |
| Ed25519: two sums side by side | 14.0 K cycles against 14.4 K: an addition's products already fill the multipliers |
| P-256's comb: the entries read ahead, as Ed25519's | no difference |
| P-256's comb: the scan spread through the addition | a public key 24.7 K → 26.1 K cycles, P-384's 58.3 K → 64.1 K |
| P-256: m·p₃ by a borrow chain, in the new window | five doublings 1,168 → 1,230 cycles |
| Curve25519: 38 times a low half by shifts and additions | the ladder 57.8 K → 66.2 K cycles (times 19 alone: 59.0 K) |
| Curve25519: s2n-bignum's fold, two high halves added in the last chain | the ladder 57.8 K → 58.6 K |
| LLVM's scheduling options, for the ladder | no better than ±0.1%, or worse |

Left: X25519's ladder, about 226 cycles a step against about 211 for s2n-bignum's (its total less its inversion), with fewer instructions. And P-256's public key: two sums side by side made a pair of additions 549 cycles against 2 × 325 in a probe, but the comb would
then end in a full addition without branches, and one scalar would need a doubling there.

Correct: the 127 tests of the curves in the default, portable, and no-C builds (the portable ones before the NIST combs went back to reading in turn), with new ones for each round's matrix against steps done one by one and for Ed25519's comb against verification's
arithmetic. An independent review, over 3 billion cases, found no defect in results, constant time, or erasure. Constant time: all 16 curve rows of `ct-gates.tsv` are `same`. `SecretScan --strict` finds what it found before. New rows of `codegen-gates.tsv` look
for saved flags, calls, and branches in the runs of doublings and for calls in the point formulas.

## 2027-01-01: X25519's ladder in the general and the vector registers at once

Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, others building: cycles of one core. `CryptoTiming`, old and new in turn, three runs of each within 0.2%.

| Operation | Cycles before | after | Instructions before | after |
|---|---:|---:|---:|---:|
| X25519 shared secret | 62.3 K | **46.0 K** (−26%) | 240.0 K | 257.5 K |
| a step of the ladder | 226 | 165 | 894 | 960 |

The general registers' two multipliers were busy 165 of a step's 226 cycles, and no order of the same work got below about 211 (s2n-bignum's). The four vector units did nothing meanwhile, and they make eight 32-bit products a cycle. So:

- **The doubling stays in the general registers** (two squares, two products, a small one: 149 of the 330 multiplications). **The addition is in vectors** (`Curve25519Pair.swift`): its two products side by side, its two squares side by side, and the product by u with both
  lanes on one number. Ten signed limbs of 26 and 25 bits; 100 `smlal` for two products, 55 for two squares, 50 for the last.
- **The sides meet in limbs of 51 bits**, twice a step: sums and differences need no carries there, and a limb is two of the vectors' limbs.
- **Short chains.** A column is two sums of five products and not one of ten (`smlal` waits three cycles for its sum), and the carries run in four chains at once, 12 cycles deep and not 24. Two products took 61 cycles one after the other, then 50; two squares 46, then 37.
- **Taking turns.** The two computations are written in turns of 40 to 80 instructions. LLVM's scheduler gathered each side's again; an empty `asm` with values of both sides in it (`inOrder`) keeps the turns. 212 → 187 cycles a step from the first ones, 165 in the end.

What a step took on the way: 366 (columns beginning with the carry from the one before: LLVM's doing), 223 (each column whole first), 212 (short chains), 187, 181, 174 (constants and packed limbs kept whole, which LLVM took apart into single lanes), 167 (the turns' places), 165.

Tried and rejected:

| Variant | Cycles a step (against 165 to 168) |
|---|---:|
| limbs of 26 bits split and joined in the general registers | 173 (`extr` and `bfi`: one a cycle) |
| both squares of the doubling before the addition's products | 178 |
| both squares after the first 40 products | 174 |
| the last product of the doubling before the product by u | 174 |
| 121,666 aa − 121,665 bb in place of aa + 121,665 (aa − bb), which waits for the difference | 170 |
| `sqdmlal` for the doubled products of odd limbs | 0.5% better, but it isn't among the instructions whose time Arm says doesn't depend on the data |
| the borrow of e = aa − bb kept in the flags by a zero LLVM can't see | 0.4% better; left out |

Left: the vector side alone takes 140 cycles a step, and that's latency, three operations in a row. A model of the core (ports, latencies measured here, a window of 668) gives 134 for the step as it is, so up to 30 cycles are lost where the two sides wait for each other.

Correct: both ladders agree on 40,000 random and edge values, the vector field against schoolbook arithmetic at its limbs' extremes and on 20,000 random limbs, RFC 7748's vectors, all of Wycheproof's, CryptoKit's. The builds without the vector instructions keep the old ladder.
Constant time: `ct-gates.tsv`'s rows are `same` (0.8 instructions between secrets, noise 6.4); `nobranch` for both ladders.
