# BytesCrypto performance, round 2 (2026-11-29)

The user's request: after the BytesCrypto documents are written, "perform another round of crypto performance
enhancements, including the previously noted Apple instruction structure, and update the writeups with the latest
results". The first round is `Writeups/Crypto-Performance-Plan-2026-11-28.md`; its final run is
`cmp-final-optimized` (CryptoComparison/RESULTS.md). This round takes the leads that writing and reviewing the
documents turned up, each small and measured, plus Apple's DIT sequence.

## What "the Apple instruction structure" is

Apple's "Writing ARM64 code for Apple platforms", section "Enable DIT for constant-time cryptographic operations":
- Preferred, from macOS 15.2 / iOS 18.2: `timingsafe_enable_if_supported()` returns a token,
  `timingsafe_restore_if_supported(token)` puts the state back (`<timingsafe.h>`; "available on all devices regardless
  of whether they support DIT, but only turn on DIT on supported devices"; unavailable from async code).
- The fallback: check `hw.optional.arm.FEAT_DIT`, `msr dit, #1`, then a speculation barrier (`sb`, or `dsb nsh; isb
  sy` without FEAT_SB); restore the previous value; per thread.

BytesCrypto today (`DataIndependentTiming.swift`, `CBytesCrypto.h` `bytes_dit_set`): the `sysctlbyname` check, then
`msr` with no barrier, Darwin only, around private-key and nonce operations (key derivation, ECDH, ECDSA signing), not
the symmetric ciphers. Bytes targets macOS 27, iOS 27 (`Package.swift`), so the `timingsafe` API is always there on
Apple platforms.

## Steps

Each step: a baseline before (CryptoTiming instruction and cycle counts for the rows it touches; CryptoComparison rows
filtered), the change, its tests, the same measurement after, and the listing (`Tools/loops`/`Tools/calls`) that shows
the mechanism. Timings in one interleaved run on the idle machine at the end.

1. **DIT as Apple describes it.** On Darwin, `withDataIndependentTiming` calls `timingsafe_enable_if_supported()` and
   `timingsafe_restore_if_supported(_:)` (Swift imports them from `Darwin`; check the module exposes them, else a
   one-line C shim). Off Darwin, with `HardwareCrypto` on ARM64: the `msr` path gains the speculation barrier (`sb`;
   FEAT_SB is on every core with FEAT_DIT that Apple ships, but the Linux path must check `HWCAP_SB`/`HWCAP_DIT` via
   `getauxval` before using either, else stay without DIT as today). `DataIndependentTiming.isAvailable`/`isSet` stay
   for the tests (read with `mrs`). Measure: CryptoTiming `--dit` on P-256 sign, P-384 ECDH (before: +0.08%, +0.2%);
   the API is a library call where the `msr` was inline, so the per-operation cost is the question. Test: the DIT
   test (today vacuous where FEAT_DIT is absent: make it assert `isSet` inside the scope where `isAvailable`, and
   restored after). Not in this step: DIT around the symmetric ciphers. Measure its cost on AES-GCM and
   ChaCha20-Poly1305 at 0, 64, and 1,350 bytes and report it as a decision for the user (CryptoKit enables DIT
   internally; a library call per short message may be most of its time).

2. **`AES.encrypt(_:)` without the round-key copies.** The release object copies the `InlineArray` of round keys to the
   stack around every round (a variable index into a stored `InlineArray`; co-a's finding: 7 `ldp`/7 `stp` per round).
   Read the keys as `batches12` does (all fifteen into `let`s once, a `switch` on the round count for straight-line
   rounds), or through the span's pointer. Callers: counter mode's last whole blocks and partial block, `finishTag`
   (every long GCM message), `ParallelCiphers`' tail, GCM's H. Check with `Tools/calls`/`objdump` that no `stp` of a
   key remains. Measure: AES-CTR 1 KB (2.6× BoringSSL, about 170 ns fixed a call), AES-GCM 1,350 B and 16 KB.

3. **Counter mode's tail in one pass.** Under 128 bytes left after the 12-block batches (1 KB leaves 64: four blocks one
   at a time today), run the remaining whole blocks and the partial block's keystream through `encryptBlocks` in one
   pass of up to eight (as GCM's `tailKeystream` does). Tests: every length 0…400 and every split of a message across
   calls (the pending keystream), all three layouts at their wraps, against the existing reference.

4. **`Poly1305.blocks` inline in ChaCha20-Poly1305's seal.** It is `@inline(__always)`, yet `seal` calls it out of line
   three times (co-b's listing finding). Make it `@inline(always)` (the repository's rule when the SIL inliner declines
   the hint), or restructure the call sites; check with `Tools/calls`. Measure ChaCha20-Poly1305 16–1,373 B.

5. **`sealBatches` tests `hashing` once per group.** The stitched GCM loop has nine `cbz` on `hashing` a batch (co-b):
   peel the first batch (nothing to hash yet) so the loop body never tests it. Measure AES-GCM seal 16 KB and 1 MB
   (1.10–1.20× BoringSSL). Test: the existing seal sweeps across the 128-byte batch boundary.

6. **Short AES-GCM (0–64 B, 1.8–2.6×).** After 2, measure where the remaining ~55 ns go (`Tools/counters` on
   CryptoTiming `gcm-seal-0`/`gcm-seal-64`: discarded share, mispredicts; `Tools/profile`), and try the largest
   single cause found. Accept only a measured gain; record what's tried either way.

7. **P-256's out-of-line product (housekeeping, no speed expected).** The generic `P256Field` witnesses call a
   standalone `bytes_p256_multiply` compiled with `optsize` (the Release build's `-Os` reaches the header's code) and
   therefore rolled. Find which code still reaches the witnesses (`Tools/calls --callee`); if any measured path does,
   specialize it; else record that the rolled copy is dead weight on hot paths.

Not in this round: the SHA-1/SHA-256 register assignment (needs inline assembly: the user's decision), the P-256 and
RSA product gaps (assembly-level register allocation), batch hashing and parallel PBKDF2, an async parallel API.

## Measuring and recording

- Before each step: `CryptoTiming` counts for its rows (instructions exact, cycles minimum of repeats) and the
  CryptoComparison rows filtered; after: the same. Interleaved timing at the end: `bench optimized` new baseline
  `cmp-round2-optimized` against `cmp-final-optimized`, plus `bench portable --reference noasm` if a step touches
  shared code (steps 2–3 touch only the hardware path; step 1 only `HardwareCrypto`).
- Tests per step (`swift test --filter`), the portable builds' suites, Bytes' clients built, `swiftformat`, no warnings.
- Records: CryptoComparison/RESULTS.md (a "round 2" section), LESSONS.md, this plan's progress, and the documents:
  CRYPTO-OPTIMIZATION §3.1, §3.2, §3.3/3.4, §4.3, §8, §9 and CRYPTO-FOUNDATIONS §9.3, with their figures' data where
  they show these rows (`co-bench-bars`, `co-seal-compare`, `co-twelve-chains`), rebuilt and republished.

## Risks

- `timingsafe_*` is a library call: per call it may cost more than the inline `msr` (signing is ~20 µs, so likely
  noise; a short AEAD message is ~100 ns, which is why step 1 only measures that).
- Step 2's `switch` may grow code; check the CTR 12-block loop and GCM loops are unchanged (`codegen-check`).
- Interleaved timing needs the machine idle: no agents running.

## Review (2026-11-29): 14 findings, all accepted

`~/Scratch/crypto-perf2.noindex/PLAN-REVIEW.md` (probes beside it). What changed:

- **The key copies are wider than step 2 said** (High): `encryptBlocks` (every `tailKeystream` pass of short GCM) copies
  the round keys every round too, and `absorbAggregated` copies both power tables for every block it hashes (17 `ldp`,
  16 `stp`): about 320 extra loads and stores on a 64-byte seal. `encrypt(_:)` itself runs only in counter mode's last
  blocks on the hardware path (`finishTag` is portable and multi-lane only).
- **Only constant indices remove them** (High): a local copy of the array is merged back by LLVM; going through `.span`
  copies the struct with `memcpy`. Fifteen `let`s and a `switch` on the round count (as `batches12` does), and for
  `absorbAggregated` a `switch` on the count (or blocks right-aligned in nine slots).
- **Step 1 needs a C shim**: Swift's `Darwin` module doesn't export `timingsafe_*`; `<timingsafe.h>` included from
  CBytesCrypto.h works. Semantics match today's (per thread, nesting restores; the enable already executes `sb`); the
  restore only ever clears DIT. Cost on M1 Max: an enable/restore pair 37.7 ns, against 20.2 ns for today's inline `msr`
  and 29.3 with `sb`: noise on a ~20 µs signature, 30–37% of a 0-byte AEAD (the symmetric decision stays the user's).
- **Measure step 1 without `--dit`** (CryptoTiming's flag nests signing's own scope inside the loop's).
- **CryptoTiming lacks the rows steps 2–5 need**: add CTR 1 KB, GCM and ChaCha at 1,350 B, GCM open 64 B first, as a
  separate change.
- **Linux path dropped** from this round (CBytesCrypto.h declares nothing without `__ARM_FEATURE_AES`; untestable here).
- **Step 5 is small** (about 10 of 450 instructions a batch; open, with the same layout, already beats BoringSSL):
  keep it cheap or skip it. More visible per-batch costs: Karatsuba's middle factor in general registers, seven constant
  reloads a batch.
- **Step 4 misses three fixed costs**: `Poly1305.lengths` and `tag()` are out of line too, in seal and open, and
  `blocks4`'s nested `place` captures `var blocks` (a `swift_beginAccess` on every 1–511-byte message and every
  `ChaCha20.xor` tail).
- **Step 3 after the `encryptBlocks` fix**, with a pass sized 1/2/4/8, an exact counter advance, and wrap tests inside
  the tail for each layout (including `batches12`'s little-endian break path).

Revised order: (0) CryptoTiming rows; (1) constant-index keys in `encryptBlocks` and `encrypt(_:)` (a one-block pass),
and constant-index powers in `absorbAggregated`; (2) counter mode's tail in one sized pass; (3) ChaCha's fixed costs
(`Poly1305.blocks`/`lengths`/`tag` inline, `place` without the capture); (4) DIT through `timingsafe` (C shim); (5) the
`sealBatches` peel only if cheap; (6) the P-256 witnesses' housekeeping.

## Progress

CryptoTiming counts, M1 Max, idle, 20,000 iterations, per operation; "before" is the binary built before round 2
(`~/Scratch/crypto-perf2.noindex/CryptoTiming-before`, with step 0's rows), "after" the tree after step 4, run
alternately.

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

- **Step 0, done.** CryptoTiming gained `ctr-1kb`, `gcm-seal-1350`, `chacha-seal-1350`, `gcm-open-64`.
- **Step 1, done: constant-index keys and powers.** `encryptBlocks` reads the fifteen round keys at constant indices
  and switches on the round count (`AES.round`, `AES.lastRound`); `encrypt(_:)` is a one-block pass of it;
  `absorbAggregated` switches on the count into `aggregate(_:hash:of:)`, one specialization per count, so the powers'
  indices are constants. The copies were most of short GCM's time: cycles fell much more than instructions (64-byte
  seal 411 → 141, a third), the stack round trips of the copies being store-to-load forwarding on every round.
  `absorbTail` is now called out of line from `seal` (its body grew past the inliner's limit): one call a message.
- **Step 2, done: counter mode's tail in one pass.** `counterModeTail`: passes of eight while 128 bytes remain (only
  after a little-endian counter stopped the batches), then one pass of 1, 2, 4, or 8 blocks (`counterModePass`), the
  counter advanced once per block used, a partial block's rest kept pending. Tests: the batch-boundary test gained every
  pass size's edges alone and after a 12-block batch (31–33, 47–49, 63–65, 97, 112–113, 207–209, 223–225, 257, 289,
  305, 1,024) and splits inside a tail ([3, 37, 230]); breaking the pending count once failed it for every layout.
- **Step 3, done: ChaCha20-Poly1305's fixed costs.** `Poly1305.blocks` `@inline(always)` with its capturing nested
  `process` removed, `lengths` and `tag` `@inline(__always)`, `blocks4`'s `place` a static function taking `inout`:
  `seal` and `open` call no Poly1305 function and no `swift_beginAccess`. −7% cycles at 64 bytes; the rest is the
  vector pass's latency.
- **Step 4, done: DIT as Apple describes it.** `withDataIndependentTiming` calls `timingsafe_enable_if_supported()` and
  `timingsafe_restore_if_supported(_:)` through CBytesCrypto wrappers (`bytes_timingsafe_enable`/`restore`; `<timingsafe.h>`
  isn't in Swift's `Darwin` module): the CPU check, the speculation barrier, and nesting are Apple's. No measurable
  cost on signing. A new test, `dataIndependentTimingIsSetAndNests`, checks DIT set in a scope, kept after a nested
  scope's restore, and cleared after (enabled where the CPU has FEAT_DIT; the old test checked only the restore). The
  symmetric ciphers stay without DIT (about 38 ns a call: the user's decision).
- **Step 5, not done**: the `sealBatches` peel is about 2% of a batch's instructions (review).
- **Step 6, done (no change)**: nothing calls `P256Field`'s product witnesses directly (`Tools/calls --callee`); the
  rolled `optsize` copy is reached only through witness tables from unspecialized code, off every hot path.
- **Code review (2026-11-29): 12 findings** (`~/Scratch/crypto-perf2.noindex/CODE-REVIEW.md`), no correctness or
  bounds bug. Fixed:
  - The High: Poly1305's carries were branches on secret-dependent state, old in the block loop, new where `lengths`
    and `tag` were inlined. They are now 128-bit sums, with no carry branch left in the four ChaCha20-Poly1305
    functions. Costs: the empty seal +70 cycles (378 → 448), and 64 and 1,350 bytes faster (894 and 4,273 cycles).
    Baseline `cmp-round2-chacha`.
  - Counter mode's test has guard bytes after every output, and a split [1, 18, 35]. Run once under AddressSanitizer,
    with the short forgeries and ChaCha suites: clean.
  - A test that DIT is set while signing runs (`P256.PrivateKey.ditIsSetWhileSigning`, `package`), and that the state
    is clear before and after the nesting test.
  - A forgery test across the short GCM path (0–127 bytes: the message left as it was).
  - The tail's unreachable eight-block loop replaced by a precondition (the 8-block batches always leave under 128
    bytes).
  - `warn_unused_result` on the enable wrapper.
  - The DIT doc's async wording.
  - Bounds in the bitsliced call sites' `unsafe` comments.

  Left as leads: the counter kept in memory in the tail, the portable remainder's up-to-four passes, and `encrypt(_:)`'s
  stack-protector check.
- Also in this round: `AESBitsliced.substitute` writes `y4 = y1 ^ x3` as BearSSL does (115 gates as written), and the
  comments the documents' reviews found stale were corrected (ECDSA retry probabilities, the inversion counts, the
  Argon2 note, the records' µop wording).
