# AES-GCM past the hand assembly, larger upload batches, and what's left to AsyncHTTPClient (2026-12-23)

Machine for every number: Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1, Swift 6.4.4. Probes: `~/Scratch/swurl-m1.noindex/gcm.noindex` (`probe/`: the Swift loops beside today's and
BoringSSL's kernel, checked against today's; `asm/gen.pl`: timing-only layouts; `fuse/`: which pairs fuse).

## What was found

1. **LLVM undoes the interleaving.** `sealGroups` says "a round of eight blocks, then a block's hash"; the machine code does the whole hash, then block 0's ten rounds, then block 1's…, each
   a chain in one register. The core's window has to find the parallelism again.
2. **`pmull` and an `eor` right after it that overwrites its result are one µop, 3 cycles for both** (also `pmull2`; `aese` + `eor`). With the `eor` writing another register, or with
   `eor3`, or with an instruction between, they're two. Neither our loop (`eor3` sums) nor BoringSSL's uses it. So Karatsuba, which saves multiplications to spend XORs, loses: schoolbook is
   four fused pairs a block and nothing else, 32 µops a group against about 51.
3. Hashing the group just written costs 2–3 cycles a group more than the one before it (its stores are still in flight).

| cycles a 128-byte group, AES-128 | today | BoringSSL `…_kernel_eor3` | Swift prototype | asm layouts' best |
|---|--:|--:|--:|--:|
| seal | 63.9 | 49.1 | 41.4 | 40.5 (39 with 16 blocks) |
| open | 56.2 | 47.1 | 40.2 | 40.6 |

## A. The loops (`BytesCrypto/AESGCM.swift`, `CBytesCrypto.h`)

- **Powers**: `powers`/`powerSums` (natural Hᵏ and Karatsuba sums) become two tables of nine: `crossPowers`, Hᵏ·x (shifted left by one with the reduction, by mask, not branch), and
  `directPowers`, the same with its halves swapped. Same size (288 bytes). Blocks are `rev64` only (halves swapped), no `ext`. The products are then already aligned: the reduction is two
  `pmull`s by 0xC2… and six other instructions, without the shift by one.
- **Sums**: four (low, high, two middles), each step `sum = product ⊕ sum` in a fused pair. One wrapper, `bytes_eor_into`, holds the one `eor` in inline assembly with its result tied to the
  product's register (LLVM picks the other register otherwise).
- **Order**: `bytes_in_order(…)`, an empty `asm` whose operands are the eight states and the sums: no instruction, but what's before it for any of them stays before what's after it for all. One
  after each round and one after each hash step.
- **Counters**: big-endian block plus a byte-wise add while the last byte doesn't wrap (31 of 32 groups), else as today. The branch depends on the counter, which is public.
- **Sealing hashes two groups behind** and the last two after the loop. Opening hashes its own group, as today.
- `absorbBatches` and the tail's `aggregate` use the same step and the same reduction, so there's one representation of the powers. `multiply`, `reduce`, `reduceInVectors` keep their
  meaning (the tests' references, `power`, `combine`).
- C holds one-instruction wrappers and empty `asm` only, as the rule says. Portable builds don't change.
- **Gates**: `codegen-gates.tsv`'s rows ask for `zip1`, `zip2`, `eor3`: replaced by a rule for what matters now, that every `pmull` in a loop but the first step's four is followed by its `eor`,
  and every `aese` but the last round's by its `aesmc` (`Tools/loops --require-fused`, with a check in `Tools/tests`). Allocation, instruction, and constant-time gates as they are.
- **Tests**: the existing suites (vectors, CryptoKit differential, every length around the groups, forged tags) and new: counters whose low byte and whole 32 bits wrap at every place in a group
  and at every alignment; H with the top bit set and clear; 1, 2, 3 groups (the lag); lanes; `ct-gates`.

## B. Upload batches of 1 MB (`swurl/SecureConnection.swift`)

`uploadCapacity` 128 KB → 1 MB, only once a body is sent. Sweep 128 KB … 4 MB: 7.65 → 7.0 ms CPU at 1 MB, no better at 4. Check: peak memory, progress and deadlines (the clock is looked at
between batches), cancelled uploads, that a kept connection doesn't hold 1 MB for good, small uploads (a body smaller than the batch shouldn't touch or allocate 1 MB).

## C. Then, measured one by one

1. **Seal from the source to the output** (`finish` already takes two addresses): `TLSRecordProtection.seal` copies the content and encrypts the copy (0.45 of 7 ms). The last block takes the
   content type byte. The same for opening records and QUIC packets, where a forged one must leave no plaintext in the output.
2. Fewer passes over cold memory: the batch's size against L1 and L2; the send buffer reused rather than grown; prefetch.
3. Frame headers and bodies in one record (the 9-byte records: 1,280 of them, each a key stream block, a hash, and 22 bytes).
4. What's left by profile, against AsyncHTTPClient, in turns.

## Risks

- Everything was measured on an M1 Max. M3 Ultra has the same pairs in its scheduling model, but wasn't measured: the thresholds are instruction counts, which fall.
- The fence depends on LLVM keeping `asm` operands in registers: the gate says when it doesn't.

## Outcome (2026-12-23)

Done, with changes the reviews and measurements asked for. Numbers: `CryptoComparison/RESULTS.md`, `swurl/RESULTS.md`.

- **A** as planned: about 41 cycles a group for sealing and opening. The gate became three ops of `Tools/loops` (`unfused-pmull`, `unfused-aese`, `chained-aese`), not a `--require-fused`. `reduce` and
  `reduceInVectors` went: `multiply` uses the loops' own sums, and the tests compare with the bit-serial product.
- **B** differently: batches start at 128 KB and grow, only while the socket takes them whole, and to 512 KB, not 1 MB, which was no faster once AES-GCM was. The room is let go of after each request.
- **C1** done for TLS records. Also a 64 KB ciphertext buffer, and files read straight into the send buffer. C2 (prefetch) and C3 (headers in the body's record) weren't tried: `sendto` is 40% of what's left.
- Not measured on an M3 Ultra.
