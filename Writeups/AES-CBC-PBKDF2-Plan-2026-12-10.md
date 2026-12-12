# AES decryption and CBC, a multi-output PBKDF2, and a non-allocating HMAC digest (plan, 2026-12-10)

For RAR5 (AES-256-CBC across volumes, PBKDF2-HMAC-SHA256 with three outputs from one chain) and RAR3 (AES-128-CBC), and
to move Native7z's private AES decryption into BytesCrypto. Plan only: for adversarial review before implementing.
Machine: Apple M3 Ultra, macOS 27.2.1, Swift 6.4.4, Xcode 27.3.

## Review decisions (2026-12-10, final; they override the sections below where they differ)

1. **Secret-indexed loads**: instruction counts and branch lists can't see a table lookup indexed by a secret byte
   (Native7z's table decryptor passes both). A static gate, `Tools/calls --loads` (constant-table loads indexed by a
   register flagged as `table indexed`), proven on Native7z's table decryptor as the positive control and passing the
   hardware and bitsliced paths; ct-check counts on ≥ 16 KB messages (or `--per`), the `--disable-default-traits`
   build included.
2. **`associatedtype Digest` last**, and the library's generic code (HKDF, ECDSA nonces, PBKDF2) keeps `finalize(into:)`
   into fixed 64-byte buffers (an unspecialized `finalize() -> Digest` costs witness and metadata lookups). If it buys
   nothing measurable, `extension HMAC where H == SHA256` or no change, justified. Tests use `.array`
   (PrimitiveTests.swift :20), not `Array(…)` (InlineArray isn't a Sequence).
3. **Partial blocks are NativeRar's**: see "What NativeRar needs".
4. **Hardware batching**: 12 blocks in flight need 40 vector registers (12 states, 12 saved ciphertexts, 15 keys,
   the IV); also try re-loading the previous ciphertext from memory, and an in-place reverse store (save c11, store
   block 11 first, read c10 from memory). Measure 8 against 12 and the variants with `Tools/loops` (no spills, keys in
   registers) and `Tools/counters`; keep the best. *Measured (AES-256, 1 MB, M3 Ultra): none spills (LLVM schedules
   each block's 28 instructions in a run, so few states are live, and the out-of-order core overlaps the runs); 8 and
   12 blocks with the ciphertexts in registers, and 12 re-loading them, take 397 M cycles over the run (65 µs/MB);
   8 re-loading, stored last to first, 448 M (79 µs: processing-bound, loads behind possibly aliasing stores). Kept:
   8 blocks, ciphertexts in registers (every block loaded before the first store, so in place is safe), then one
   4-block batch, then single blocks.*
5. **Portable decryption costs about 2× encryption** (measured 8.2–8.7 ms/MB against 4.1), not 1.2–1.5×. *Measured
   after implementing (2026-12-10, `Portable` build, package-benchmark minimums): 1.16–1.20× counter mode, AES-128
   3.62 ms/MB against CTR's 3.12, AES-256 4.99 against 4.17 (instructions 70.3 M against 54.4 M, 95.6 M against
   73.5 M): the inverse S-box is the forward circuit plus two cheap linear maps, and InvMixColumns about twice
   MixColumns' XORs, against a round that's mostly the S-box.*
6. **`PBKDF2.Chain`**: `wipe()` public or none; tested at N, N + 16, N + 32 against `CCKeyDerivationPBKDF` (SHA-256),
   outputs longer than one block included; no RAR parsing in BytesCrypto (NativeRar checks its encrypted samples,
   `TestData/rar-samples/passwords.tsv`, later); `u`/`t` in locals inside `iterate`; Scrypt (Scrypt.swift :94, :119
   call `deriveKey`) benchmarked with the PBKDF2 row before and after.
7. **Regression guard**: the existing CTR and GCM rows' instruction counts before and after, not only the new rows.
8. `SIMD16<UInt8>` IV overloads of `init` and `reset`; RAR3 needs `sha1_process_rar29` (crypt3.cpp), which BytesCrypto
   doesn't expose: NativeRar keeps its own.

## What exists (surveyed 2026-12-10)

- **Native7z/Sources/Native7z/AES.swift**: `package struct AESDecryptor` (:18) with its own FIPS 197 key schedule
  (table `sBox`, :200), the equivalent-inverse-cipher keys built with `n7z_aesimc` (:56–62), `decrypt(_:)` (:118) on
  `n7z_aesd_round`/`n7z_aesd` (CNative7z.h :27–44, `vaesdq_u8`, `vaesimcq_u8`), a table-based `decryptPortably` (:131,
  not constant-time, documented as such), `decryptCBC` (:154, eight blocks in flight, `keys[round]` indexed by the
  loop's variable: the stored-`InlineArray` copy LESSONS.md 2026-11-29 describes), and `final class AESStream` (:359:
  IV, a partial block `pending`, `reset(key:iv:size:properties:)`, `restart`, `read(into:)`). Used only in Native7z
  (FolderDecoder.swift :18, :113, :189–195; CodecTests :28, :41). The 7z key derivation (SHA-256 over 2^n units,
  AES.swift :281–322) stays in Native7z: it isn't PBKDF2.
- **No other AES implementation**: NativeZipArchive's WinZip AE (ZipEncryption.swift :103–178) and NativeAEA
  (AEAKeys.swift :38–47) use BytesCrypto's `AES.counterMode`; PKWARE strong encryption is `.unsupported`; nothing in
  BytesCompression, Disk, NativeArchives, or the app. NativeRar has no decryption yet (`Decryption.unavailable`,
  Encryption.swift :36; parameters parsed in Headers.swift ~:430–452); RAR3 isn't implemented at all.
- **BytesCrypto's AES is encryption only**: `AES.init(key:)` (AES.swift :40; SubWord by `aese` with a zero key on
  hardware), `roundKeys: InlineArray<15, SIMD16<UInt8>>`, and in the portable builds `bitslicedKeys:
  InlineArray<120, UInt64>`. Hardware rounds are `bytes_aese`/`bytes_aesmc`/`bytes_aes_round` (CBytesCrypto.h :34–45,
  guarded by `__ARM_FEATURE_AES && __ARM_FEATURE_SHA2 && !BYTES_PORTABLE`); there's no `aesd` or `aesimc` wrapper.
  `AESBitsliced` (BearSSL's `aes_ct64`, four blocks in eight planes) has no inverse steps. `ParallelCiphers.swift`
  splits counter mode and GCM across cores. The Swift guard is `#if HardwareCrypto && arch(arm64) && !Portable`; the
  three builds: default (hardware), `--traits Portable` (C modules' portable paths, so the bitsliced cipher), and
  `--disable-default-traits` (no C modules: bitsliced).
- **PBKDF2** (KeyDerivation.swift :163): one output per call, a per-block U/T loop over a keyed `HMAC` copied per
  iteration.
- **`HMAC.finalize() -> [UInt8]`** (KeyDerivation.swift :98): no source callers anywhere (every package uses
  `finalize(into:)`); callers are BytesCrypto's tests (Wycheproof :189, SHA512Tests' `hmacSHA512MatchesCryptoKit`,
  Primitive :92–98, SHA256Pair :112, :113, :165, :166, ECDSASigning :197, SHA224 :60, :63, :82) and two doc comments
  (:17, :129).

## 1. AES decryption and CBC in BytesCrypto

### API

```swift
extension AES {
    /// Decrypts one block (FIPS 197's inverse cipher).
    public func decrypt(_ block: SIMD16<UInt8>) -> SIMD16<UInt8>

    /// CBC decryption (NIST SP 800-38A, 6.2) of whole blocks, the chaining value carried between calls: one
    /// decryptor per stream, fed in pieces of any whole number of blocks.
    public struct CBCDecryptor: Sendable {
        public init(key: RawSpan, iv: RawSpan)              // 16, 24, or 32 bytes; 16
        public init(_ cipher: AES, iv: RawSpan)             // a schedule already made (keys cached by salt)
        /// The chaining value: the IV, then the last ciphertext block decrypted.
        public var iv: SIMD16<UInt8> { get }
        /// Restarts the chain with a new IV, keeping the keys (a file's or header's IV in one RAR5 archive key).
        public mutating func reset(iv: RawSpan)
        public mutating func decrypt(_ ciphertext: RawSpan, into plaintext: inout MutableRawSpan)
        public mutating func decrypt(_ bytes: inout MutableRawSpan)          // in place
    }
}
```

- **Whole blocks only, by precondition** (`byteCount % 16 == 0`, output at least as long), as `counterMode`'s length
  rules are. Partial blocks across inputs are the stream's business (Native7z's `AESStream.pending`, RAR's staging
  area): a byte-granular buffer here would copy every block once more for callers who already have whole blocks.
- **No padding API.** RAR5 and 7z zero-pad to the block; PKCS #7 removal would invite padding-oracle code and nothing
  needs it.
- **No CBC encryption** now (nothing writes these formats); tests encrypt with CommonCrypto.
- **Keys shared with `AES.init(key:)`**: `CBCDecryptor` makes an `AES` (or takes one) and derives what decryption needs
  from it: on hardware the equivalent inverse cipher's keys (`dk[0] = k[Nr]`, `dk[i] = aesimc(k[Nr − i])`,
  `dk[Nr] = k[0]`: 9, 11, or 13 `aesimc`); in the portable builds nothing, since the bitsliced inverse cipher runs the
  same bitsliced keys in reverse. It stores only its build's keys (hardware: `InlineArray<15, SIMD16<UInt8>>` + rounds;
  portable: the `AES`, whose `bitslicedKeys` it reads through one pointer as `encrypt` does).
- **`AES.decrypt(_:)` derives the inverse keys per call** on hardware (≈ 13 independent `aesimc`, one cycle each at
  throughput, against ≈ 40 cycles of the block's own latency): one code path, no 240 bytes added to every `AES` (which
  `AESGCM` and each parallel lane copy). It's for tests and one-offs; the doc comment points bulk work at
  `CBCDecryptor`. Alternative for review: an `AES.InverseKeySchedule` type public for ECB-style users; none exists, so
  not proposed.

### Hardware path (default build)

- **CBytesCrypto.h gains `bytes_aesd`, `bytes_aesimc`, and `bytes_aesd_round`** (`aesd` then `aesimc`, which Apple's
  cores fuse like `aese`/`aesmc`). **This is a change to another target** (`Sources/CBytesCrypto`), outside the
  `Sources/BytesCrypto` scope I was given: it needs the coordinator's go-ahead. (Swift's `Builtin` reaches these
  intrinsics too, LESSONS.md 2026-11-28, but the repository keeps the shims in C; the C route changes nothing in the
  code generated.)
- **Batches of 8 blocks, then 1** (Native7z's shape), the round keys read at constant indices: all fifteen into `let`s
  and a `switch` on the round count, as `encryptBlocks` and `batches12` do (Native7z's `keys[round]` loop copies the
  array per round). CBC decryption has no chain between blocks (each block's input is ciphertext), so the batch size
  is set by latency × throughput: measure 8 against 12 as counter mode did (`counterModeBatches12` won there), keep
  the faster. The XOR with the previous ciphertext is one `eor` per block after the last `aesd`, and in-place
  decryption loads the batch's ciphertext into registers before any store, so the previous block is never read back.
- **Target**: at least Native7z's `decryptCBC` on the same input (a before row measured first, below), and near
  counter mode's bytes per second (the same pipelined units). Checked with `Tools/loops` (no calls, constant-index
  keys: no `ldp`/`stp` of q-registers around rounds) and `Tools/calls --callee '_checkIndex|memcpy'` (none).

### Portable path (`Portable` and no-C builds)

- **Bitsliced inverse cipher, four blocks a pass**, after BearSSL's `aes_ct64_dec.c`: `invSubstitute` as the forward
  circuit conjugated by the inverse affine map (S⁻¹(y) = A⁻¹(S(A⁻¹(y ⊕ 0x63)) ⊕ 0x63) as linear maps on the planes:
  BearSSL's `br_aes_ct64_bitslice_invSbox`, eight XOR rows and NOTs before and after the existing `substitute`),
  `invShiftRows` (the masks and shifts mirrored), `invMixColumns` (BearSSL's `inv_mix_columns`, rotations by 16 and 32
  of the planes), and `addRoundKey` from round Nr down to 0 on the existing bitsliced keys. Planes as `BitPlanes`'
  fields, keys through one pointer (LESSONS.md 2026-11-28: an `InlineArray` of planes was copied 33 times a batch).
- CBC decryption is parallel across blocks, so four-block passes cost nothing; a tail of 1–3 blocks goes through one
  padded pass (as `encrypt(_:)` does today).
- **Constant time by construction** (no table, no data-dependent branch or address), unlike Native7z's table path.
  The review expected ≈ 2× the bitsliced encryption (8.2–8.7 ms a megabyte against 4.1); measured 1.16–1.20× (decision
  5).

### Constant-time checks

- **`Tools/calls --branches`** on every decryption function in each build: each conditional branch traced to a compare
  of a length, count, or round count, none on key or data.
- **`Tools/ct-check` with new CryptoTiming operations** (`Bytes/Benchmarks/CryptoTiming/CryptoTiming.swift`'s
  `Operation` enum and `run` switch):
  - `aes-cbc-decrypt-1kb`: the key is the secret (128 and 256-bit keys made from the 32-byte secret), a fixed IV and
    ciphertext: key variants (`1`, `2`, `low-ones`, `top`, random seeds) must report equal instruction counts.
  - `aes-cbc-decrypt-data-1kb`: the ciphertext is the secret, the key fixed.
  - `aes-key-inverse`: `CBCDecryptor.init(key:iv:)` alone, the key secret (the `aesimc` derivation, and the bitsliced
    key expansion in portable builds).
  - Run in the default build and in `--traits Portable` (the bitsliced path is only compiled there), plus the existing
    positive control (`p256-verify-control`) in the same run to show the check can fail.

### Tests (`Tests/BytesCryptoTests/AESDecryptionTests.swift`, a new suite)

- FIPS 197 appendix C's inverse-cipher vectors (128, 192, 256) through `decrypt(_:)`; NIST SP 800-38A F.2.2/F.2.4/F.2.6
  (CBC-AES128/192/256 decrypt).
- Round trip: `AES.encrypt` then `decrypt` on random blocks, every key size.
- Against CommonCrypto (`CCCrypt`, `kCCAlgorithmAES`, no padding) for 0–40 blocks and 1 MB, every key size, out of
  place and in place, and fed in random whole-block pieces (0, 1, 7, 8, 9, 12, 13 blocks: each batch boundary), so the
  carried IV is tested; `reset(iv:)` mid-stream matches a fresh decryptor.
- The bitsliced inverse against the hardware one in the default build (a `package` entry point as
  `encryptBitsliced` is for encryption), so the portable path is tested on every run, not only in the portable builds;
  and the portable builds' suites run (`--traits Portable`, `--disable-default-traits`).
- Wycheproof `aes_cbc_pkcs5_test.json` added to `Tools/test-data`'s `wycheproof` set (pinned by hash like the others):
  the valid cases decrypted and the padding checked in the test (the library doesn't strip it).
- Guard pages (`GuardPageTests`): decryption of a buffer ending at a guard page reads nothing past it.
- Preconditions (partial blocks, short output) as exit tests expecting `SIGTRAP`.

### Benchmarks

- BytesCompression's CompressionBenchmarks already has the crypto rows against CommonCrypto: add `AES-256-CBC decrypt
  1 MB: Bytes` and `…: CommonCrypto`, and 64 B rows; Bytes' portable subset gets the 1 MB row.
- The before row: Native7z's `decryptCBC` timed by a probe on the same 1 MB (a copy of the function in the probe,
  since it's `package`), so "at least as fast" is measured, not assumed.

### What Native7z needs (another agent does the switch)

- Replace `AESDecryptor` with `AES.CBCDecryptor`: `AESStream.reset(key:iv:…)` makes one from the derived key and IV;
  `restart` calls `reset(iv:)` with `initialIV` (keys kept); `read(into:)` calls `decrypt(_:into:)` for whole blocks and
  decrypts one block into its `pending` (16-byte local, then copied) when less than a block of room is left. The
  chaining value it keeps in `iv` today lives in the decryptor.
- Delete `AESDecryptor`, its tables, `decryptPortably`, and the `n7z_aes*` shims; `CNative7z` holds nothing else
  (CNative7z.c only includes the header), so the target and its `Package.swift` entry go.
- `CodecTests` (:28, :41) move to the new API; Native7z's `Verify-aes` benchmark row is the end-to-end check.

### What NativeRar needs (later)

- RAR5: one `AES(key:)` per derived key (cached by salt and rounds, as the RAR plan says), a `CBCDecryptor(aes, iv:)`
  per file or header, carried across volumes as a value. RAR3: AES-128 with the same type; its SHA-1 key derivation
  needs `sha1_process_rar29` (unrar's crypt3.cpp: the SHA-1 block function writing its message schedule back into the
  input), which BytesCrypto doesn't expose, so NativeRar keeps its own SHA-1 for it.
- **Partial blocks**: an encrypted file's data can end a volume mid-block; unrar stitches the block across volumes
  (rdwrfn.cpp :62–63, :84–95, :125) and decrypts `inputLen / 16` blocks, ignoring a partial tail (rijndael.cpp :329).
  `CBCDecryptor` keeps its whole-block precondition, so NativeRar must stitch blocks across volumes and cut the length
  down to whole blocks as unrar does: a hostile archive whose data ends mid-block must not reach the precondition.

## 2. A multi-output PBKDF2: `PBKDF2.Chain`

RAR5 needs T₁ at N, N + 16, and N + 32 iterations of one chain (key, hash key, password check), N up to 2²⁴: three
separate `deriveKey` runs would cost 3N + 48 HMACs instead of N + 32.

```swift
extension PBKDF2 {
    /// One block of PBKDF2 (RFC 8018, 5.2: T_i = U_1 ⊕ … ⊕ U_c), advanced a number of iterations at a time, its value
    /// readable at every count along the way.
    public struct Chain<H: HashFunction>: Sendable {
        public init(password: RawSpan, salt: RawSpan, blockIndex: UInt32 = 1)   // c = 1 after U_1
        public private(set) var iterationCount: Int
        public mutating func iterate(_ count: Int)                // c += count; count ≥ 0
        public func value(into output: inout MutableRawSpan)      // T_i at c: up to H.digestByteCount bytes
    }
}
```

RAR5:

```swift
var chain = PBKDF2.Chain<SHA256>(password: password, salt: salt)
chain.iterate(n - 1);  chain.value(into: &key)          // N
chain.iterate(16);     chain.value(into: &hashKey)      // N + 16
chain.iterate(16);     chain.value(into: &check)        // N + 32
```

Why a `Chain` and not `deriveKeys(…, iterations: [Int], …)`:

- **The outputs can't be passed as a list**: `MutableRawSpan` is `~Escapable`, so `[MutableRawSpan]` doesn't exist; an
  array form would have to return `[[UInt8]]` (allocations) or take one buffer with offsets (an API about layout, not
  about PBKDF2).
- **Cancellation and progress**: 2²⁴ iterations of HMAC-SHA256 take seconds; a chain advanced in steps lets the
  extractor check `Task.isCancelled` between them without the library knowing about tasks.
- **One loop**: `deriveKey` is rewritten on `Chain` (one chain per output block, the keyed HMAC made once and shared
  through an internal initializer), so there's one implementation; its benchmark (`PBKDF2-HMAC-SHA1 x1000, 34 bytes`
  in CompressionBenchmarks) must not move (instruction counts).
- It's per block: keys longer than one digest use one chain per block, as `deriveKey` does; RAR5's outputs are one
  SHA-256 block each.

Secrets: the chain holds the password-keyed HMAC and U, T, as `HMAC` does; a public `wipe()` (NativeRar, another
package, keeps chains) clearing all three with `secureZero`, nothing implicit (LESSONS.md 2026-11-28: a `~Copyable`
secret spreads to its holders).

Tests: `Chain` at c equals `deriveKey(iterations: c)` for c in 1…40 and at checkpoints 1, 2, 17, 1000 reached in
different step patterns; RFC 6070 (SHA-1) and RFC 7914 §11 (SHA-256) vectors through both; a RAR5 archive with a
password from `TestData/rar-samples` (or one made by `rar` in the generator, if a fixture is missing) checked by its
password-check value (the 8 folded bytes and the 4-byte SHA-256 checksum). Constant time: `pbkdf2-chain` in
CryptoTiming with the password the secret (fixed length), `Tools/ct-check` across variants.

Optional, measured separately: PBKDF2's per-iteration HMAC goes through `HashBuffer` (absorb, pad) for one block of
known length; a precomputed padded block (the digest's bytes then fixed padding) and direct compression would cut the
per-iteration overhead. Only if the RAR5 row shows it matters.

## 3. A non-allocating `HMAC` digest

**Decided (2026-12-10): no change.** `HMAC.finalize() -> [UInt8]` has no caller outside tests in any package: the
library (HKDF, ECDSA nonces, PBKDF2) and every client (NativeZip, NativeAEA's `AEAKeys.finalize`, the benchmarks) use
`finalize(into:)` into fixed buffers, which allocates nothing. An `associatedtype Digest` would touch every conformer
and the test conformer and buy no measurable change (no row calls the allocating form); `extension HMAC where H ==
SHA256 { func finalize() -> InlineArray<32, UInt8> }` would overload `finalize()` by return type beside the `[UInt8]`
one, ambiguous at the tests' call sites, for code identical to NativeAEA's helper. Revisit if a client needs a typed
digest from generic code. The proposal as written stays below for reference.

Proposed: **`HashFunction` gains `associatedtype Digest: HashDigest`** and `mutating func finalize() -> Digest`, where

```swift
public protocol HashDigest: BitwiseCopyable, Sendable {
    var span: Span<UInt8> { @_lifetime(borrow self) get }
}
extension InlineArray: HashDigest where Element == UInt8 {}
```

and `HMAC<H>.finalize() -> H.Digest` (`InlineArray<32, UInt8>` for `HMAC<SHA256>`), implemented as `outer.update(
inner.finalize().span.bytes); return outer.finalize()`. Every conformer already has `finalize() -> InlineArray<N,
UInt8>` (SHA-1, -224, -256, and with stage 1 SHA-384, -512, BLAKE2s, BLAKE2sp): the associated type is inferred. Also
a default `static func hash(_:) -> Digest` in a protocol extension.

- The `[UInt8]` form goes (no deprecated aliases, AGENTS.md); the tests above change to `Array(mac.finalize())` or
  compare spans; the test conformer `WrappedSHA256` (ECDSASigningTests :325) gains a `finalize()`.
- Generic code gets typed digests (`HMAC<H>.finalize()` in `HKDF`, ECDSA's RFC 6979 nonces) without a 64-byte buffer
  and `H.digestByteCount` slicing.
- **Risk**: a protocol requirement returning a `~Escapable` `Span` with a lifetime annotation, satisfied by
  `InlineArray`'s own `span` through a conditional conformance with a value-generic parameter. Prototype first; if the
  6.4 compiler rejects or miscompiles it (or the PR toolchain packages fail: build every package after the change,
  LESSONS.md 2026-12-05), fall back to `Digest: BitwiseCopyable` with a static `byteCount` and read the bytes
  through a `withUnsafeBytes(of:)` in one audited helper.
- Rejected: `finalize() -> InlineArray<64, UInt8>` with the digest in the first `H.digestByteCount` bytes (a caller
  comparing all 64 compares garbage); `finalize<let n: Int>() -> InlineArray<n, UInt8>` with a precondition (every
  call site needs a type annotation, and a wrong `n` fails only at run time).

## Order of work and review points

1. `CBytesCrypto` shims (needs the go-ahead: another target), the bitsliced inverse, `AES.decrypt(_:)`, `CBCDecryptor`;
   tests; before/after rows; `Tools/loops`/`Tools/calls` gates; ct-check in two builds. Review: new unsafe code (the
   key pointer), new public API.
2. `PBKDF2.Chain`, `deriveKey` on it; tests; benchmark unchanged. Review: public API.
3. `HashDigest`/`Digest`, `HMAC.finalize() -> H.Digest`; prototype first; build every package (Bytes' clients and the
   toolchain-pinned SocketStream). Review: protocol change.
4. DocC (`BytesCrypto.md`: `AES.CBCDecryptor` under authenticated encryption's neighbour, `PBKDF2.Chain`,
   `HashDigest`), link check, `RESULTS.md` rows, LESSONS.md.

Questions for the reviewer: is `AES.decrypt(_:)` deriving keys per call acceptable, or should `AES` carry inverse keys
(240 bytes per `AES`, every GCM lane included)? Should `CBCDecryptor` also take a byte-granular input (buffering
partial blocks) for callers without a staging area? Is the `associatedtype Digest` change worth its reach, against
simply adding `finalize() -> InlineArray<…>` to `HMAC` only where `H` is concrete (`extension HMAC where H == SHA256`)?
