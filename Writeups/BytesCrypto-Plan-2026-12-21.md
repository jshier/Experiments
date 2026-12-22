# BytesCrypto improvements and standards, SE-0525 (plan, 2026-12-21)

The user asked for:
- `Open-Work-2026-12-20.md` rows 13, 14, 15, 16 and 17;
- SE-0525 adopted;
- BytesCrypto brought up to the standards the other Bytes libraries follow.

No inline assembly: anything that needs it is listed under "Considered separately" and isn't built. After this plan
lands: a second pass at row 4 (R3), the plan and then the implementation.

Research came from three read-only agents on 2026-12-21; their probes are in `~/Scratch/bytescrypto-plan.noindex/`.
Machine: M3 Ultra, Xcode 27.3, Swift 6.4.4 (`sysctl` before recording).

Baselines (CryptoTiming, release, per operation):

| Operation | Instructions | Cycles |
|---|---:|---:|
| P-256 ECDH | 505 K | 134 K |
| P-256 sign | 195 K | 53.3 K |
| P-256 public key | 131 K | 32.8 K |
| RSA-2048 public | 293 K | 46 K |
| RSA-4096 public | 1,017 K | 156 K |
| PBKDF2-SHA-256, per iteration | 767 | 250 |

## Rules for every item

- AGENTS.md binds every agent. In particular:
  - Edit/Write only;
  - COW clones for parallel agents, each owning its files, copying back with Edit;
  - `-j 8`, test workers ≤ 8, at most three build-heavy agents;
  - no warnings in the three builds: default, `--traits Portable`, and `--disable-default-traits`, each with its own
    scratch path.
- Measure before and after. Each item gets a baseline (`bc-ITEM-before`/`-after`) or CryptoTiming counts. Record the
  numbers in `CryptoComparison/RESULTS.md` or `Bytes/Benchmarks/RESULTS.md` under 2026-12-21. Wall times come from the
  quiet pass at the end.
- Each new or restructured hot loop gets a `codegen-gates.tsv` row, and new hot code gets `Tools/calls --callee
  swift_allocObject`.
- Secret-handling code gets:
  - `Tools/ct-check` with its CryptoTiming driver, all variants;
  - `Tools/calls --branches` and `--loads` on the default build and, where the code differs, the portable build.
- Tests:
  - a differential against the current code (kept as the reference in tests where it is replaced) and against
    CryptoKit, BoringSSL or CommonCrypto;
  - edge values;
  - the portable builds' suites.
- A **review** mark means a separate read-only adversarial reviewer, given the changed files and the reason. Each
  finding is either confirmed by a probe and fixed, or rejected with a reason.

## Waves

The plan as amended after review: "Decisions after review" below takes precedence over the item text further down.

| Status | Wave | Agent | Items | Files owned |
|---|---|---|---|---|
| [x] | 0 | Standards and tooling | S3, S5–S8, the `- Throws:` docs, S4 for code wave 1 doesn't rewrite (`AES.swift`), the AES-GCM and ChaCha20-Poly1305 secret-key CryptoTiming drivers, `Tools/loops`' operand forbid | `TLSRecord.swift`, `CBytesCrypto.h` (DIT), `NISTCurves.swift:222, 507` and `Secrets.swift:66` docs only, `X509Certificate.swift`, `AES.swift` comments, DocC catalog, `Package.swift` comment, CryptoTiming, `Tools/loops`, new tests |
| [x] one site (CRC-32 register loop); Adler-32 measured and kept unchecked; shuffles can't | 0 | SE-0525 in Bytes | E2 and E3 for Bytes' core | `Bytes/Sources/Bytes` (not BytesCrypto), its tests and gates |
| [x] three builds clean, tests pass, 25 gates | — | merge check | Gates and counts on the merged tree; wave 1's "before" baselines taken here | — |
| [x] P-256 sign −7.7% cycles, ECDH −1.6%, P-384 −13–14%; variant B rejected | 1 | Elliptic curves | #16 (with P-384), #13b | `ECField.swift`, `P256Field.swift`, `Residue`, `ECCurve.swift`, `NISTCurves.swift` (code), new `P256Scalar` |
| [x] verify −33–37% instructions, −13–18% cycles (multiplier-bound) | 1 | RSA | #13a: square, multiply, and reduce | `RSA.swift` |
| [x] PBKDF2 −75% instructions, −20% cycles an iteration (latency floor); MD5 −76%/−46%; portable SHA-1 unrolled | 1 | Hashes | #14, MD5, E3's BytesCrypto sites | `KeyDerivation.swift`, `SHA.swift`, `MD5.swift`, `Secrets.swift`, `AESDecryption.swift` |
| [x] −10–17% instructions, AES-192/256 seal −12% cycles, open 16 KB −4%, +5.3 KB; reviewed; left: tails of 65–80 B (6-block `aggregate`) ~80 cycles slower: quiet, open 1,350 B 727 → 806 cycles (+10.8%), so `gcm-open-key` +1.7%; binaries in `~/Scratch/gcm-1350.noindex` (`b3` HEAD-equivalent, `final3` current, `s3.sh`). Cause found later the same day: LLVM stopped unrolling `aggregate` at six blocks, so its tables are copied to the stack per block. A prototype brings 806 to 682; not applied (`Open-Work-2026-12-20.md`, finding 1) | 2 | GCM | #17 | `AESGCM.swift` |
| [x] 56 codegen rows, 39 ct rows; `CryptoBenchmarks` target (26 thresholds, all 0 malloc/syscall but PEM parse 3 and ParallelCiphers' dispatch) | 2 | Gates and benchmarks | G1–G4 | `Tools/codegen-gates`, `Tools/ct-check` (a gates file), CryptoTiming, the new `CryptoBenchmarks` target, `Thresholds/`, the crypto rows moved from BytesCompression, `codegen.txt`'s references |
| [x] 209 public symbols narrowed (630 → ~421), counts ±0.8%; S1 moot (now `package`); A2: nothing gained; E5: Brotli `isTrivial` checked, `WordReads` kept unsafe; reviewed, docs fixed | 2 | API surface | A1, then S1 (measured), A2, E5 | access and `@inlinable` across BytesCrypto; SE-0525 in BytesCompression |
| [x] three builds clean, all tests pass (792/790/790), 57 + 24 codegen gates, 39 ct gates (ct-check's floor and rotation fixed); quiet ratios: GCM 0.82–0.98× BoringSSL (16 KB and 1 MB; smaller sizes weren't run), P-256 sign 1.17×, RSA verify 0.97–1.03× | 3 | Quiet pass, final checks | — | — |
| [x] form A built (`Writeups/R3-Second-Pass-Plan-2026-12-21.md`): decoders start as units arrive, in both decoders; zstd 1 MiB 236 → 56 mallocs, wall 227 → 186 µs; PBZ segments −8% cycles; three reviews | 4 | #4 (R3), second pass | plan, review, build | `BytesCompressionAsync` and the parts of BytesCompression the design needs |

Wave 0's two agents don't share files. Wave 1 starts after the merge check. Wave 2 comes after wave 1, because its
gates cover wave 1's new code.

Shared files: `Bytes/codegen-gates.tsv`, the RESULTS files, CryptoTiming's driver list, and `Thresholds/`. Read each one
immediately before editing it, and add only your own rows or section. Each agent adds the gate rows for its own code;
G1 adds only the gate kinds and the rows nobody else owns.

Every agent works in a COW clone and gets a time box in its prompt: 30–60 minutes, sized to its scope.

## Items

### S: standards, mechanical (wave 0)

- **S1.** The five `@inlinable` members on `GenericBytesReader` extensions (`ASN1DER.swift:110, 123, 145, 186`,
  `DER.swift:20`) become `@export(implementation)`. Check `__text` with `size`.
- **S2.** The 18 `_mutatingExtracting` calls become the public `extracting(_:)`, with instruction counts on the AEAD
  rows. Nothing may move.
- **S3.** `TLSRecordSealer` and `TLSRecordOpener` become `Sendable`: checked where `ByteBuffer` allows it, otherwise
  `@unchecked` with a reason.
- **S4.** `unsafe` without a safety comment (135 of 293 lines): one block comment per `unsafe` function, for the RSA
  limb loops and AES CTR/`finish` first. Line-level comments where a block comment can't say it.
- **S5.** DIT without inline assembly. `bytes_dit_read` and `bytes_dit_write` (`CBytesCrypto.h:256, 277`) become
  `__builtin_arm_rsr64("S3_3_C4_C2_5")` and `__builtin_arm_wsr64`: the same one `mrs`/`msr`, with no `__asm__`.
  - Check with `objdump` that the instruction is unchanged.
  - CryptoTiming `--dit` and the DIT test still pass.
- **S6.** DocC: curate `ParallelCiphers` and `SHA224`, unless A1 makes them `package`. CryptoComparison counts as a
  client (see Decisions), so they stay public. Run the docc analysis.
- **S7.** `Package.swift`'s BytesCrypto target comment.
- **S8.** Tests the rules ask for:
  - `TLSRecordOpener` fed a byte at a time under `.timeLimit`;
  - every-cut tests for PEM and for RSA and EC DER key parsing.

### E: SE-0525 safe loads (wave 0 for Bytes, wave 2 for BytesCompression)

SE-0525 shipped in Swift 6.4.4: `RawSpan.load(fromByteOffset:as:)` for `ConvertibleFromBytes`, `MutableRawSpan.storeBytes`
and `OutputRawSpan.append` for `ConvertibleToBytes`, plus `Span(viewing:)`, `bitCast` and the `ByteOrder` overloads.

- **E1.** Pure wins:
  - the one checked `unsafeLoadUnaligned(fromByteOffset:)` site;
  - `unsafe` span stores and appends of `ConvertibleToBytes` types.

  Identical code, minus `unsafe`.
- **E2.** Block loops read as typed views (`Span<T>(viewing:)`): Adler32, `Shuffle`/`GroupShuffle`, and
  ChaCha20-Poly1305's absorb (the hashes agent, wave 1). Each needs:
  - a `Tools/loops` gate showing the loop still vectorizes;
  - instruction counts at 16–64 bytes, where the view's setup (~20 instructions) could show.
- **E3.** `withUnsafeBytes` value reads become `bitCast`, or `RawSpan` via `.bytes`.
- **E4.** `Byte2`…`Byte16` get `@unchecked ConvertibleFromBytes`, so the stdlib's loads accept them.
- **E5** (wave 2). BytesCompression's span sites: `WordReads`, the one checked load. Its 290 raw-pointer sites are out
  of scope.
- **Not converted:** the cursors (`Load.native/little/group`, ~75 sites: +18–23% and lost vectorization),
  `AESGCM.loadPaddedWords` (49 → 81 instructions, 8 `brk`), and decoders' data-dependent pointers. Their comments say why.
- **Tests:** input ending exactly at the span's end, every remainder length, and the portable builds.

### #14 PBKDF2's per-iteration overhead (wave 1, hashes; review)

- **Today**, every iteration:
  - copies the keyed HMAC (two hash structs with 64-byte buffers);
  - buffers;
  - pads;
  - byte-swaps;
  - XORs T byte by byte.

  The result is 767 instructions and 250 cycles an iteration for SHA-256.
- **Change.** A word loop for SHA-1 and SHA-256 behind `PBKDF2.Chain.iterate`.
  - The inner block is U's state words with a constant pad tail; the outer block is the inner state with the same tail.
    There are no byte swaps or buffers, and only the two 5- or 8-word states are kept.
  - T is XORed as `SIMD4<UInt32>`.
  - `compressWithInstructions`' rounds are factored into a four-vector function, `@inline(__always)`, so the byte path's
    code is unchanged (checked with `Tools/loops`).
  - The portable path gets the same shape through a words form of `compressPortably`.
  - Other hashes keep the HMAC path.
- **Expected:** about 230 instructions an iteration (−65–70%); cycles 250 → 140–170, since the chain is latency-bound on
  `sha256h`/`sha1c`.
- **Gates:**
  - `Tools/ct-check` with `pbkdf2-chain`;
  - `--branches` and `--loads` on the loop;
  - a `codegen-gates` row (`sha256h`/`sha1c` required, `bl` forbidden).
- **Tests:**
  - RFC 6070 and RFC 7914 vectors;
  - a differential against the HMAC chain: iterations 1–64 and 1,000, salts of 0–200 bytes, passwords longer than a
    block;
  - `Chain` resumed at N, N+16 and N+32 equal to one-shot (RAR5's use);
  - the NativeZip and NativeRar AES suites.
- **Follow-on, only if time allows:** two chains interleaved for multi-block outputs (WinZip AES-256's 66 bytes are 4
  SHA-1 blocks), measured as its own row.

### #16 A dedicated P-256 order product (wave 1, elliptic curves; review)

- **Today.** `P256Curve.Scalar` is the generic `Residue<4, P256OrderModulus>`, CIOS with `UInt128` carries: 214
  instructions a product, including 2 `mrs` and 2 `msr` (NZCV saved through general registers). k⁻¹ is about 312
  products, roughly 67 K instructions: a third of signing.
- **Step 1 (S).** `Residue.montgomeryRow` rewritten with `Builtin` two-chain rows, as in `P256Field.row`. This helps
  P-384's field and order too (32 `mrs`/`msr` per outer loop today). Measure it first.
- **Step 2 (M).** A `P256Scalar` shaped like `P256Field`:
  - the 512-bit product with `Builtin` `adc`/`sbb`;
  - four reduction rounds, where m·n₂ (n₂ all ones) and m·n₃ (2⁶⁴ − 2³²) are shifts and subtractions, and only m·n₀
    and m·n₁ multiply;
  - `reduceOnce`;
  - a fixed addition chain for n − 2 (about 40 products and 256 squarings).

  Estimate: 120–130 instructions a product, so signing −13% instructions and −8–12% cycles. Build step 2 only if step 1
  leaves at least 3% of signing on the table.
- **Gates:**
  - `Tools/ct-check` `p256-sign` and `p256-sign-key` (n−1, n−2, low ones, random);
  - `--branches` and `--loads` on `*`, `inverted` and `reduceOnce`;
  - no `mrs`/`msr` in the product (`--forbid mrs,msr`).
- **Tests:**
  - a differential against `Residue<4, P256OrderModulus>`: random values; 0, 1, n−1, n−2; all-ones limbs; carries
    through every limb; a·a⁻¹ = 1;
  - ECDSA against CryptoKit, and the RFC 6979 vectors;
  - the portable and no-C builds (the Swift P-256 product is the only one there).

### #13b The P-256 field product (wave 1, elliptic curves, after #16; review with #16)

- **Today.** At parity with clang's C: 109 instructions a square.
- **Variant B** (the probe is in `~/Scratch/bytescrypto-plan.noindex/arith/p256/`): m·p₃ by `subs`/`sbc`, and the low
  256 bits reduced in a rolling window before the upper half is added in one chain. It has 16 against 20 `umulh` and 28
  against 35 `adcs`, and was −3% a square in a dependent chain.
- **Then** BoringSSL's dedicated square, with x+x doubling by `adds`/`adcs`, as a timed experiment kept only if it wins.
- **Expected:** ECDH −2–4% cycles.
- **Gates and tests:**
  - `ct-check` `p256-ecdh`, `p256-public-key` and `p256-sign`;
  - `--branches`;
  - the differential against `Residue<4, P256FieldModulus>`, with inputs that make each reduction window reach
    2²⁵⁶ − 1;
  - ECDH and ECDSA against CryptoKit.
- The rest of the gap is in "Considered separately".

### #13a RSA Montgomery products (wave 1, RSA; review)

- **Today.** Product scanning at 9.6 instructions a product: one-product remainder loops twice per column, and column
  loops of 145–281 instructions with 10–18 compares each. BoringSSL is about 6.2.
- **Change.** CIOS in blocks of 2 rows × 4 limbs with `Builtin` two-chain rows; the m multipliers of the 2 rows come from
  a peeled first block.
  - The probe gives 5.3 instructions a product, about 5.5–6 with each row's top carry.
  - 4 × 4 blocks spill (8.4).
  - Every supported size (16, 24, 32, 48 and 64 limbs) is a multiple of 4, so there are no remainder loops.
  - First multiply only, about −20% instructions. Then a block-form square (doubled cross products, then a separate
    reduction pass), about −40% in all.
  - Expected: verify about −20–25% cycles, roughly BoringSSL parity.
- **Constant time:** not required (public operands only).
- **Gates:**
  - `Tools/loops 'RSAModulus\.(multiply|square|reduce)\('` requiring `umulh,adcs` and forbidding `bl,brk,str`
    (forbidding `str` catches spills);
  - no `_checkIndex` and no allocation.
- **Tests:**
  - the NIST signature sets at every size;
  - a differential against the current `RSAModulus` (kept in tests) and against a BigInt a·b·R⁻¹ mod n, with random and
    hostile operands: 0, 1, n−1, all-ones limbs, moduli with all-ones top limbs, padded sizes (1536 in 24 limbs, 3072 in
    48);
  - a signature equal to n−1;
  - the PSS vectors.

### #17 AES-GCM `sealBatches` per-batch costs (wave 1, hashes and GCM; review)

The loop is 450 instructions a batch. Three costs, with their fixes:

1. **The `hashing` test:** 9 `cbz` a batch. Peel batch 0 (encrypt only), hash unconditionally in `1..<batches`, then hash
   the last group. That also removes the `csinc` and the trapping increment.
2. **Karatsuba's middle factor goes through general registers:** 32 `fmov`/`mov.d`/`eor` a batch. Use BoringSSL's
   layout instead: pair blocks with `zip1`/`zip2`, then `pmull` and `pmull2` against power sums packed two to a register.
3. **Constant reloads:** 8 `ldr q` from the stack a batch, plus the stack-protector check. The packed sums free 4
   registers. Specializing the loop per key size (the round count hoisted out, one `@inline(__always)` body per count)
   frees k11–k14 for AES-128.

- **Applies to** `openBatches` (408 instructions) too.
- **Expected:** about 400 instructions a batch. Seal at 16 KB–1 MB goes −3–6%, from 1.10–1.20× BoringSSL to about
  1.05–1.15×.
- **Gates:**
  - forbid `fmov` and `mov.d` in the loop;
  - `Tools/calls --callee ___stack_chk_fail` exits 1;
  - no `[sp` loads in the body;
  - `aese`/`pmull`/`pmull2` required.
- **Tests:**
  - the GCM sweeps against CryptoKit at 1, 2 and many batches, with lengths around multiples of 128;
  - `ParallelCiphersTests`;
  - a ct driver with a secret key (G2), run before and after.

### MD5 (wave 1, hashes)

- **Today.** `MD5.compress` builds `InlineArray(repeating:)` through a closure call every block, and its 64 rounds stay
  a scalar loop with a `switch` and a variable word index. There is no benchmark or gate. NativeAEA and NativeStuffIt use
  it.
- **Change:** load the words without `repeating:`, and unroll the four 16-round groups.
- **Bench:** a 1 MB row and a 64 B row, with a zero-malloc threshold.
- **Gate:** no `bl`, no loop over the rounds.
- **Tests:** the RFC 1321 vectors, and a differential against CommonCrypto at every length 0–200.

### G: gates and benchmarks (wave 2)

- **G1.** `Tools/codegen-gates` gets the kinds `CryptoComparison/codegen.txt` uses (`none` and `nobranch`), and its 17
  rows move into `Bytes/codegen-gates.tsv`. `codegen.txt` and its script go, if nothing else uses them.
  - New rows: Poly1305 absorb (`mul`, `umulh`, `adcs`; forbid `bl`), MD5, scrypt's BlockMix/Salsa, the Montgomery
    products, the PBKDF2 chain, `absorbAggregated`, and the portable AES and SHA.
  - Kernels that inlining hides (BLAKE2s/b compress, scrypt Salsa) get their own `@inline(never)` names, but only where
    measurement shows no cost.
  - `nobranch` rows: `constantTimeEquals`, the `P256Field`/`Residue` selects, Poly1305's final reduction.
- **G2.** CryptoTiming drivers with a secret key:
  - AES-GCM and ChaCha20-Poly1305 seal and open;
  - Poly1305;
  - HMAC and HKDF on their own;
  - scrypt;
  - keyed BLAKE2;
  - AES key setup and CTR;
  - the TLS key schedule;
  - the tag compare.

  Add a `Tools/ct-gates` list (operation, variants) and a runner that runs them all (exit 1 on a failure). Also run
  `--loads` and `--branches` on the portable build's object.
- **G3.** A `CryptoBenchmarks` target in Bytes takes the crypto rows from BytesCompression's `CompressionBenchmarks` (5
  files), with the thresholds beside them; BytesCompression's 17 crypto thresholds move too.
  - Zero-malloc rows for AES-CTR, the CBC decryptor, BLAKE2s/sp, SHA-224, AES-256-GCM, HPKE seal, PEM P-256 parse and
    ParallelCiphers.
  - A new MD5 row.
  - RESULTS notes the move, so older numbers stay findable.
- **G4.** Every rule check on the new target: ≤ 5 s a row, fixtures made in `setup:`, and registration time.

### A: API surface (wave 2; review)

- **A1. Access follows usage.** The audit found 623 public symbols, about 166 used by no client. Confirm each with the
  clients' symbol graphs (LESSONS 2026-11-22), since X.509's types are reached through `X509Certificate`'s accessors.
  Then make test-only types `package`.
  - Instruction counts on the AEAD and hash rows: narrowing changes default cross-module optimization.
- **A2. `@inlinable`.** 153 of 204 public functions and initializers are neither `@inlinable` nor `@export`.
  - Measure the small-message entry points: AEAD seal and open at 0–64 B, `SHA256.hash` of 64 B, HMAC, `Counter`.
  - Mark those that gain.
  - The rest get one comment: "not inlinable: measured, per-key or per-message work".

## Decisions

1. **CryptoComparison counts as a client** of BytesCrypto: it is a package in the repository, and AGENTS.md's rule is
   "public for what another package uses". `ParallelCiphers`, `SHA224` and `RSA.PSSParameters` stay public.
2. **S5's builtins aren't inline assembly.** `__builtin_arm_rsr64`/`wsr64` are one-instruction compiler builtins, the
   kind of wrapper the Swift-native rule allows.
3. **#16 is built in steps:** the generic `Residue` row first, the dedicated `P256Scalar` only if signing still has ≥ 3%
   to gain.
4. **#13a's square** is built only after the multiply lands and is measured.
5. **SE-0525 converts only** where the safe form compiles the same or better, or a typed view keeps vectorization. No
   mass conversion.
6. **Benchmarks moved to Bytes** keep their names, so `bench-table` can compare across the move.

## Decisions after review (2026-12-21)

The review's findings were checked by probes (`~/Scratch/bytescrypto-plan.noindex/plan-review/`) and all are accepted.

### Dropped

1. **E4.** Only standard-library types may conform to `ConvertibleFromBytes` or `ConvertibleToBytes`; the
   `ByteRepresentable.swift:20` comment already says so. It would also be unsound for Byte3, 5–7 and 9–15, whose
   storage is wider than their bytes. `ByteRepresentable`, `rawBytes` and `lowBytes` stay.
2. **S2.** In Swift 6.4.4 the mutating `extracting(_:)` on `MutableRawSpan` is deprecated and renamed
   *to* `_mutatingExtracting`, so the current spelling is the one in use. Recorded so nobody tries it again.

### SE-0525

3. **Typed views.** `Span<T>(viewing:)` traps on unaligned bases. E2 uses Bytes' `RawSpan.chunks(of:
   InlineArray<n, UInt8>.self)` read by `bitCast` instead: alignment 1, about 6 instructions of setup, already used by
   SHA, BLAKE2 and Poly1305. Tests at odd offsets.
4. **Site ownership.** E1's checked-load site is `BrotliStream.swift:994`, so it moves to E5. E3's BytesCrypto sites
   (`AES.swift`, `AESDecryption.swift`, `Secrets.swift`) belong to the agents that own those files.

### RSA (#13a)

5. **Order of work.** Verify with e = 65537 is 16 squares, 1 multiply and 1 reduce, so a faster multiply alone saves
   about 3%. The block-form square comes first, or with the multiply, and `reduce` converts too. Gains are stated per
   function and per verify.
6. **Padded moduli.** The test sizes are 1088 and 1280 bits (24 limbs), 2049 and 2560 (48), and 3584 (64): a top limb
   of 1, and an all-ones top limb.

### Gates and constant time

7. **Spill gates.** `Tools/loops` matches mnemonics only, so it can't see spills. `Tools/loops` and `codegen-gates` get
   an operand forbid (`--forbid-operand REGEX`, e.g. `'\[sp'`), with a `Tools/README.md` entry and `Tools/tests`
   coverage; wave 0's standards agent builds it. Spill counts are recorded per specialization, not required to be zero:
   #17's register budget (about 36 vectors for AES-128) likely can't avoid them.
8. **Secret-key drivers for #17.** The AES-GCM and ChaCha20-Poly1305 drivers come forward to wave 0, so #17 has a
   "before".
9. **#16 covers P-384.** Step 1 changes `Residue`, which is P-384's field and order type and P-256's order. Its gates
   add `ct-check` for `p384-sign`, `p384-sign-key`, `p384-ecdh` and `p384-public-key`, plus `--branches` and `--loads`
   on Residue's product and square at 4 and 6 limbs.
10. **Gating #16's straight-line code.** `--forbid mrs,msr` can't see straight-line code, so the gate is on the
    chain's repeated-square loop, or `mrs`/`msr` are counted with `objdump` on an `@inline(never)` product.
    - Tests include m = 0 in some rounds (b = 2⁶⁴).
    - "≥ 3% left" means: build step 2 if (instructions a product after step 1 − 125) × 312 is at least 3% of the sign
      operation's instructions.

### Wave order

11. **Baselines after the merge.** Wave 1's "before" baselines are taken after wave 0 merges, so Bytes' core changes
    aren't mixed into the items.
12. **#14's symbols.** The word loop lives in concrete `package` functions (`SHA1.pbkdf2Iterate`,
    `SHA256.pbkdf2Iterate`) that `Chain.iterate` dispatches to on `H.self ==`, so gates and `--branches` have a symbol
    to match. No new requirement on the public `HashFunction`.
    - The follow-on reuses `SHA256.compress(_:blocks:_:blocks:)` and `HMAC.update(_:with:_:with:)`.
    - Tests add `iterate(0)`.
13. **#17's scope and code size.**
    - #17 moves to wave 2 as its own agent, so wave 1 keeps three heavy agents.
    - It measures `__text` and weighs an AES-128 body against one shared 192/256 body.
    - Only costs 2 and 3 apply to `openBatches`, which has no `hashing` test.

### Benchmarks (G3)

14. **What moves.** 15 thresholds move, not 17; the two deflate+TLS pipeline rows stay, because Bytes can't depend on
    BytesCompression.
    - The moved threshold files are renamed `CryptoBenchmarks.…`.
    - A last BytesCompression baseline is taken before the move and a first Bytes baseline after it, both recorded,
      since `bench-table` reads one package.
    - `Bytes/bench`, `portable-subset.txt` and BytesCompression's bench subset are updated.
    - Zero-syscall thresholds sit beside the zero-malloc ones.

### API surface

15. **S1 waits for A1.** S1 is decided after A1 settles `ASN1Tag`'s access. The `Mode == ByteAligned` extension members
    are concrete, and LESSONS says `@export(implementation)` there compiles a copy per client. So S1 is measured
    (`__text`, the X.509 parse counts) or dropped.
16. **G1 brings over only `codegen.txt`'s new rows.** Seven are new: ChaCha `open`, RSA ×2, `combSelect`, the two
    `none` rows and the `nobranch` row. The other 10 are already in the tsv.
    - References to `codegen.txt` in PACKAGES.md, CRYPTO-FOUNDATIONS.md, CRYPTO-OPTIMIZATION.md and
      CryptoComparison/RESULTS.md are updated.
    - The ct gates become a gates file read by `ct-check` (extend the Tool rather than add one).
17. **`- Throws:` docs.** Added on `NISTCurves.swift:222` and `:507`, `Secrets.swift:66`, and `X509Certificate.swift:58`.

### Smaller

18. **S4.** The wave 1 and 2 agents write the safety comments for the code they produce. Wave 0 comments only code
    that isn't being rewritten.
19. **MD5.** Its rewrite is justified by the hot-code standard (no calls or variable-index round loops in hot code),
    not by rows 13–17.
20. **R3 (wave 4) runs last.** It touches BytesCompression as well as BytesCompressionAsync, after every other agent
    has finished.

## Considered separately: needs inline assembly (not built)

- **#15 SHA-1/SHA-256 register assignment.**
  - **Cause:** LLVM copies ABCD into a fresh register and runs `sha256h` on the copy, which puts a `mov` on the
    sha256h→sha256h chain (17 `mov.16b` in the SHA-256 loop). BoringSSL copies ABCD for `sha256h2` instead and runs both
    instructions in place.
  - **Gap on the M3 Ultra:** 24.16 → 20.59 ns a block (−14.8%; −9% on the M1 Max).
  - **Tried, none works:** reordering, an opaque copy (an `eor`: no gain), `Builtin.freeze` (coalesced back), Builtin
    intrinsics (identical code), shim shapes, LLVM scheduling and coalescing flags. The fix is a three-instruction
    inline-assembly helper.
  - Probes are in `~/Scratch/bytescrypto-plan.noindex/sha-gcm/`.
- **P-256 point routines' register allocation.** BoringSSL's assembly keeps every coordinate in registers across its
  products. Swift's inlined `doubled` (about 1,240 instructions) spills. This is the part of #13's P-256 gap that the
  field product can't close.
