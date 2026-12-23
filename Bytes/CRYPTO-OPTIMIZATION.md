# Fast, safe cryptography in Swift: BytesCrypto and the techniques behind it

BytesCrypto is a cryptography module written for spans: operations work in memory the caller owns, secrets are handled
in constant time and wiped, and on Apple silicon the hot loops run on the CPU's AES, carry-less multiply, and SHA
instructions. This page shows each API beside the code it replaces, then what makes each primitive fast, what that
measures, and where it loses.

**What Bytes is.** Bytes is our Swift package for reading and writing binary data through spans, and BytesCrypto is its
cryptography module: AEADs, hashes, key derivation, elliptic curves, RSA verification, HPKE, TLS 1.3 records, and
certificates, with a portable Swift form of each algorithm for other machines. It has not been independently audited.
<!-- src: Bytes/Sources/BytesCrypto/ChaCha20Poly1305.swift, the type's documentation ("not independently audited") -->

**How to read it.** §1 and §2 are the module and its APIs, §3 the techniques, and the later sections constant time,
allocation, multiple cores, testing, and results. [CRYPTO-FOUNDATIONS.md](CRYPTO-FOUNDATIONS.md) explains what each
primitive is, [FOUNDATIONS.md](FOUNDATIONS.md) the CPU, and [OPTIMIZATION.md](OPTIMIZATION.md) the general Swift
techniques; new terms are collected in the [Glossary](#glossary).

**The machines.** Numbers come from two Macs, and each names its own: an Apple M1 Max (8 performance and 2 efficiency
cores, about 3.2 GHz) and an Apple M3 Ultra (24 performance and 8 efficiency cores, about 4.05 GHz). No ratio is taken
across them. Both run macOS 27 and release builds made with Xcode 27.3 and Swift 6.4.4 (some older M3 Ultra figures
with Swift 6.4.2). "Faster" always means against a named implementation, on the same machine, in the same run.
<!-- src: Tools/probes/results/M3-Ultra-2026-11-29/machine.tsv and insn-clock.tsv; Bytes/Benchmarks/RESULTS.md; CryptoComparison/RESULTS.md header and "Method" -->


## Contents

- [1. BytesCrypto at a glance: layout, builds, and design rules](#1-bytescrypto-at-a-glance-layout-builds-and-design-rules)
  - [1.1 What is in the module](#11-what-is-in-the-module)
  - [1.2 Design rules every API follows](#12-design-rules-every-api-follows)
  - [1.3 Three builds, and the C shim](#13-three-builds-and-the-c-shim)
  - [1.4 How to run each build](#14-how-to-run-each-build)
- [2. The APIs, one primitive at a time](#2-the-apis-one-primitive-at-a-time)
  - [2.1 AEADs: `AESGCM` and `ChaCha20Poly1305`](#21-aeads-aesgcm-and-chacha20poly1305)
  - [2.2 AES and counter mode](#22-aes-and-counter-mode)
  - [2.3 Hashes and MACs](#23-hashes-and-macs)
  - [2.4 Key derivation](#24-key-derivation)
  - [2.5 Elliptic curves: `P256` and `P384`](#25-elliptic-curves-p256-and-p384)
  - [2.6 RSA and RSA-PSS](#26-rsa-and-rsa-pss)
  - [2.7 HPKE](#27-hpke)
  - [2.8 TLS 1.3](#28-tls-13)
  - [2.9 Encodings and certificates](#29-encodings-and-certificates)
  - [2.10 Secrets](#210-secrets)
  - [2.11 Multi-core entry points](#211-multi-core-entry-points)
  - [2.12 Summary table](#212-summary-table)
- [3. Techniques, primitive by primitive](#3-techniques-primitive-by-primitive)
  - [3.1 AES counter mode: twelve chains in flight](#31-aes-counter-mode-twelve-chains-in-flight)
  - [3.2 AES-GCM: stitching, aggregated GHASH, and the short path](#32-aes-gcm-stitching-aggregated-ghash-and-the-short-path)
  - [3.3 ChaCha20: eight blocks across lanes, and the three short paths](#33-chacha20-eight-blocks-across-lanes-and-the-three-short-paths)
  - [3.4 Poly1305: limbs, and stitching with ChaCha20](#34-poly1305-limbs-and-stitching-with-chacha20)
  - [3.5 SHA: hardware rounds, constants, and the register-assignment limit](#35-sha-hardware-rounds-constants-and-the-register-assignment-limit)
  - [3.6 HMAC, HKDF, PBKDF2: reuse the keyed state](#36-hmac-hkdf-pbkdf2-reuse-the-keyed-state)
  - [3.7 scrypt: memory, and a chain that stays scalar](#37-scrypt-memory-and-a-chain-that-stays-scalar)
  - [3.8 P-256: a field written for p, a comb, masked selection, signed windows](#38-p-256-a-field-written-for-p-a-comb-masked-selection-signed-windows)
  - [3.9 P-384 in Swift](#39-p-384-in-swift)
  - [3.10 ECDSA verification and signing](#310-ecdsa-verification-and-signing)
  - [3.11 RSA verification](#311-rsa-verification)
  - [3.12 The portable builds: bitsliced AES, GHASH by integer products, renamed rounds](#312-the-portable-builds-bitsliced-aes-ghash-by-integer-products-renamed-rounds)
  - [3.13 Parsing without allocating: ASN.1, DER, PEM, X.509](#313-parsing-without-allocating-asn1-der-pem-x509)
- [4. Constant time in practice](#4-constant-time-in-practice)
  - [4.1 The rules in the sources](#41-the-rules-in-the-sources)
  - [4.2 Masks over branches, in the instruction stream](#42-masks-over-branches-in-the-instruction-stream)
  - [4.3 Data Independent Timing](#43-data-independent-timing)
  - [4.4 Constant time by instruction counts](#44-constant-time-by-instruction-counts)
  - [4.5 Reviewing branches and table loads in the disassembly](#45-reviewing-branches-and-table-loads-in-the-disassembly)
  - [4.6 Wiping secrets](#46-wiping-secrets)
  - [4.7 What is variable time, deliberately](#47-what-is-variable-time-deliberately)
- [5. Allocation-free, syscall-free, and typed errors](#5-allocation-free-syscall-free-and-typed-errors)
  - [5.1 The allocation gates](#51-the-allocation-gates)
  - [5.2 Where the zeros come from](#52-where-the-zeros-come-from)
  - [5.3 The traps](#53-the-traps)
  - [5.4 Typed throws and the error model](#54-typed-throws-and-the-error-model)
- [6. Multi-core: `ParallelCiphers`, TLS lanes, scrypt lanes](#6-multi-core-parallelciphers-tls-lanes-scrypt-lanes)
  - [6.1 Chunks, lanes, and the thresholds](#61-chunks-lanes-and-the-thresholds)
  - [6.2 Counter mode: advance by the chunk's start](#62-counter-mode-advance-by-the-chunks-start)
  - [6.3 Combining GHASH: y ← y·Hᴸ ⊕ g](#63-combining-ghash-y--yhᴸ--g)
  - [6.4 Combining Poly1305: h ← h·rᴸ + g mod 2¹³⁰ − 5](#64-combining-poly1305-h--hrᴸ--g-mod-2--5)
  - [6.5 Open on lanes: restore on a bad tag](#65-open-on-lanes-restore-on-a-bad-tag)
  - [6.6 TLS records and scrypt](#66-tls-records-and-scrypt)
  - [6.7 Results (M1 Max, 8 performance-core lanes)](#67-results-m1-max-8-performance-core-lanes)
- [7. Testing](#7-testing)
  - [7.1 Known-answer vectors](#71-known-answer-vectors)
  - [7.2 Project Wycheproof](#72-project-wycheproof)
  - [7.3 Differential tests](#73-differential-tests)
  - [7.4 What the tests were taught](#74-what-the-tests-were-taught)
- [8. Measuring, and the results](#8-measuring-and-the-results)
  - [8.1 The harness](#81-the-harness)
  - [8.2 Results: the optimized build (M1 Max)](#82-results-the-optimized-build-m1-max)
  - [8.3 Results: the portable builds](#83-results-the-portable-builds)
  - [8.4 Reading a result honestly](#84-reading-a-result-honestly)
  - [8.5 AEADs and CTR at short sizes (M1 Max)](#85-aeads-and-ctr-at-short-sizes-m1-max)
  - [8.6 Results on the M3 Ultra](#86-results-on-the-m3-ultra)
- [9. What Swift cannot reach yet](#9-what-swift-cannot-reach-yet)
  - [9.1 Where the gap is, and what it is](#91-where-the-gap-is-and-what-it-is)
  - [9.2 The levers that exist, and are not pulled](#92-the-levers-that-exist-and-are-not-pulled)
  - [9.3 The rejected and superseded experiments, in one table](#93-the-rejected-and-superseded-experiments-in-one-table)
  - [9.4 What would help, and where it is proposed](#94-what-would-help-and-where-it-is-proposed)
- [Glossary](#glossary)

## 1. BytesCrypto at a glance: layout, builds, and design rules

BytesCrypto is one Swift module of the Bytes package, with a header-only C module, `CBytesCrypto`, for the CPU's
cryptography instructions. This section says what the module holds, how its builds choose their code, and the rules
every API follows. The general mechanism of package traits and builds is [OPTIMIZATION.md
§15](OPTIMIZATION.md#15-builds-and-traits-optimized-portable-and-no-c); what each primitive promises is
[CRYPTO-FOUNDATIONS.md §1](CRYPTO-FOUNDATIONS.md#1-what-each-primitive-is-for).

### 1.1 What is in the module

| Area | Public types and functions | What it does |
|---|---|---|
| Block cipher | `AES`, `AES.Counter`, `AES.CBCDecryptor` | key schedule, one block, counter mode in three counter layouts, CBC decryption |
| AEADs | `AESGCM`, `ChaCha20Poly1305` | seal and open in place, on one core or several |
| Hashes | `HashFunction`, `SHA1`, `SHA224`, `SHA256`, `SHA384`, `SHA512`, `MD5`, `BLAKE2sp` | incremental and one-shot digests |
| MACs and derivation | `HMAC`, `HKDF`, `PBKDF2`, `Scrypt`, `KeyDerivationCache` | keyed hashing and keys from secrets or passwords |
| Elliptic curves | `P256`, `P384` | keys, ECDSA signing and verification, ECDH |
| RSA | `RSA`, `RSA.PSSParameters` | public keys, PKCS #1 v1.5 and PSS verification |
| Protocols | `HPKE`, `TLSCipherSuite`, `TLSKeySchedule`, `TLSTrafficKeys`, `TLSRecordProtection`, `TLSRecordSealer`, `TLSRecordOpener` | hybrid public-key encryption; TLS 1.3 record stages |
| Encodings | `X509Certificate` and its parts, `ASN1ObjectIdentifier`, `X509Time`, `PEM` | certificates parsed in place, PEM |
| Secrets | `SecretBytes`, `secureZero(_:)`, `constantTimeEquals(_:_:)`, `PasswordEncoding` | wiping, comparison, password forms |
<!-- src: public declarations in Bytes/Sources/BytesCrypto at 903ac2a -->

Inside the module, the parts build on each other like this (one arrow for each use; the multi-core forms use the two
AEADs and AES):

```mermaid
flowchart TD
    C["CBytesCrypto (C header)"] --> AES["AES"]
    C --> SHA["SHA1 … SHA512"]
    AES --> GCM["AESGCM"]
    C --> GCM
    CHACHA["ChaCha20Poly1305"] --> AEAD["AEAD cores"]
    GCM --> AEAD
    SHA --> KDF["HMAC, HKDF, PBKDF2"]
    KDF --> SCRYPT["Scrypt"]
    KDF --> EC["elliptic-curve arithmetic"]
    EC --> CURVES["P256, P384"]
    DER["DER, PEM"] --> CURVES
    DER --> RSA["RSA, RSA-PSS"]
    DER --> X509["X509Certificate"]
    CURVES --> X509
    RSA --> X509
    AEAD --> TLS["TLS records"]
    KDF --> TLS
    AEAD --> HPKE["HPKE"]
    CURVES --> HPKE
```


### 1.2 Design rules every API follows

**In place, on spans.** Every operation reads `RawSpan`s and writes `MutableRawSpan`s the caller owns: an AEAD encrypts
the message where it lies and returns its tag as an `InlineArray<16, UInt8>`; a hash takes a `RawSpan` and writes its
digest into the start of a `MutableRawSpan` or returns an `InlineArray`. A **`MutableRawSpan`** is a non-escapable view
of memory someone else owns, which the callee may write but not keep: the type system stops the view from outliving its
buffer ([FOUNDATIONS.md §4.7](FOUNDATIONS.md#47-unsafe-and-strict-memory-safety)).
<!-- src: AESGCM.swift seal/open signatures; SHA.swift HashFunction -->

**Nothing allocates on a measured single-threaded operation.** In the comparison with other libraries, no
single-threaded Bytes operation allocates except PEM parsing (3 mallocs a key), and none makes a system call; every
other library allocates on some operation where Bytes doesn't (Security's key generation also makes 45 system calls).
The threaded forms use Dispatch, whose threads may allocate. [§5](#5-allocation-free-syscall-free-and-typed-errors)
shows where the zeros come from; the rule for callers is in [§2.12](#212-summary-table): the span, `InlineArray`, and
`…Bytes` forms don't allocate, the `[UInt8]` and `String` forms do.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: the final run", "Allocations and system calls"; "the starting point"; CryptoBenchmarks thresholds (0 malloc/syscall but PEM parse 3 and ParallelCiphers' dispatch) -->


**Typed throws.** Everything that can fail throws `BytesError` (`throws(BytesError)`): `.mismatch` for a tag that
doesn't match or a DER element with an unexpected tag, `.invalidValue` for a malformed input, `.insufficientData` for
one cut short, `.trailingData` for bytes after a DER element, `.insufficientCapacity` for a scrypt scratch buffer too
small. The TLS record stages throw `BytesError` too. A typed error is returned as its own type, with no `any Error` box
([FOUNDATIONS.md §4.8](FOUNDATIONS.md#48-typed-throws-and-error-boxing); the error model is
[§5.4](#54-typed-throws-and-the-error-model)).
<!-- src: AESGCM.open, TLSRecordProtection.seal/open doc comments; ASN1DER.swift readASN1Element(_:) (.mismatch); DER.swift expectASN1End (.trailingData); Scrypt.deriveKey(…scratch:into:) (.insufficientCapacity) -->

**Values, and `~Copyable` where order matters.** Keys, ciphers, and hashes are `Sendable` structs. Four types are
`~Copyable`: `HPKE.Sender` and `HPKE.Recipient`, since two copies would seal or open with the same sequence of nonces,
and the TLS pipeline stages `TLSRecordSealer` and `TLSRecordOpener`, which carry a record sequence and buffers. The certificate types
are `~Escapable`: `X509Certificate`, `X509Name`, `X509NameAttribute`, `X509Extension`, and their iterators are views of
the DER they were parsed from.
<!-- src: HPKE.swift Recipient and Sender doc comments; TLSRecord.swift; X509Certificate.swift -->

**Names shared with CryptoKit.** `AES`, `SHA256`, `SHA384`, `SHA512`, `HMAC`, `HKDF`, `HashFunction`, `P256`, `P384`,
and `HPKE` exist in both modules. A file importing both qualifies them: `BytesCrypto.P256`, `CryptoKit.AES.GCM`.
<!-- src: NISTCurves.swift header; LESSONS.md "Bytes' crypto types share CryptoKit's names" -->

**A small public surface.** Public means a client needs it: the types above, what their methods take and return, and
little else. Field arithmetic, DER readers, the TLS key schedule's stages, and hooks that would give a key away (signing
with a chosen nonce) stay inside the package.
<!-- src: CryptoComparison/RESULTS.md "2026-12-21: API surface (A1, S1, A2)" -->

**What is not here**, so you don't look for it: AES decryption for the AEADs (counter mode and GCM never run the inverse
cipher; the inverse cipher and CBC decryption exist for archives), AES-CBC encryption, RSA signing and encryption,
SHA-3, X25519, Ed25519, X.509 path validation (`isSigned(by:)` checks one signature), TLS handshake messages, and
Argon2.
<!-- src: AES.swift header; RSA.swift doc comment; TLS.swift header; ASN1DER.swift `ed25519` -->


### 1.3 Three builds, and the C shim

Bytes builds three ways, chosen by package traits: **optimized** (the default traits), **portable** (the `Portable`
trait: the C modules' portable fallbacks, which also compile on Apple silicon so they can be measured), and
**portable-no-c** (default traits off: no C modules at all). Every crypto path chooses its code with one condition:

```swift
#if HardwareCrypto && arch(arm64) && !Portable
```
<!-- src: AES.swift, AESGCM.swift, SHA.swift (the `#if` lines); DataIndependentTiming.swift adds `&& canImport(Darwin)` -->

Under `Portable`, `BYTES_PORTABLE` is defined and the C header declares nothing; with the default traits off, the C
target isn't linked at all. Either way the condition is false, so **both portable builds compile the same Swift for
BytesCrypto**, and for cryptography there are two columns, hardware and Swift. No portable-no-c crypto times are
recorded.

On Linux the library builds in the same ways. Arm64 Linux's baseline target (armv8-a) lacks the AES and CRC
instructions that arm64 macOS assumes, so the hardware build there needs `-Xswiftc -target-cpu -Xswiftc apple-m1 -Xcc
-mcpu=apple-m1`.
<!-- src: Bytes/Package.swift; CBytesCrypto.h; LESSONS.md "Swift on Linux in Apple's `container`" -->


<!-- viz: co-builds -->
| Primitive | Hardware build (`HardwareCrypto`, arm64, not `Portable`) | Swift builds (portable, portable-no-c) | M1 Max, p50: optimized → portable |
|---|---|---|---|
| AES (counter mode, GCM's cipher) | `aese` + `aesmc` per round through `aesRound` (`bytes_aesmc(bytes_aese(…))`); twelve blocks in flight (`AES.counterModeBatches12`); `eor3` for the final XOR | Bitsliced: four blocks in eight 64-bit planes, the S-box as a Boolean circuit of 115 two-input gates as written (32 AND, 79 XOR, 4 XNOR: `AESBitsliced.substitute`; BearSSL's `aes_ct64`) | AES-128-CTR 1 MB: 88 µs → 4,334 µs |
| GHASH (AES-GCM's MAC) | `pmull`, three products a block (Karatsuba), eight blocks against H⁸…H¹, reduced by two more `pmull`s (`reduceInVectors`) | Carry-less products from integer multiplies (`FieldElement.multiplyByIntegerProducts`, BearSSL's `ghash_ctmul64`) | AES-128-GCM seal 1 MB: 177 µs → 5,710 µs |
| SHA-1, SHA-224, SHA-256 | `sha1c`/`p`/`m`/`h`/`su0`/`su1`, `sha256h`/`h2`/`su0`/`su1`: four rounds an instruction | Swift rounds on a sixteen-word circular schedule, five (SHA-1) or eight (SHA-256) written out at a time with the variables renamed (`compressPortably`) | SHA-256 1 MB: 476 µs → 3,131 µs |
| SHA-384, SHA-512 | `sha512h`/`h2`/`su0`/`su1`: two rounds an instruction, where `BYTES_HAS_SHA512_INSTRUCTIONS` is 1 (every Apple silicon Mac; iOS-family builds target `apple-a12` and take the Swift path) | Sixteen rounds at a time, written out (`SHA512Core.compressPortably`) | SHA-512 1 MB: 717 µs → 1,890 µs |
| ChaCha20, Poly1305 | Swift: `SIMD8<UInt32>` lanes, 64-bit limbs | the same Swift | seal 1 MB: 540 µs → 555 µs |
| P-256 field product | Swift, carries as LLVM's overflow intrinsics through `Builtin` | the same Swift | none |
| P-384, scalars mod n | Swift (generic Montgomery arithmetic; P-256's order has a type of its own) | the same Swift | P-384 ECDH: 245 µs → 247 µs |
| RSA verification | Swift (`RSAModulus`) | the same Swift | RSA-2048 verify: 16 µs → 16 µs |
| Data Independent Timing | PSTATE.DIT set around private-key and nonce operations through Apple's `timingsafe_enable_if_supported()` and `timingsafe_restore_if_supported(_:)` (`bytes_timingsafe_enable`/`restore`, Darwin only) | a plain call | none |
<!-- /viz -->
<!-- src: code column: the `#if` branches of AES.encrypt and counterMode, AESGCM.seal/open, SHA compress, P256Field, withDataIndependentTiming. Times: CryptoComparison baselines `cmp-final-optimized` and `cmp-portable-noasm*`, M1 Max, p50 -->

The rows where both builds run the same Swift (ChaCha20-Poly1305, P-384, RSA) agree within the drift between two runs;
the rows with instructions in one build and Swift in the other differ by 2.6× (SHA-512) to 49× (AES counter mode). The
portable builds' own techniques, and how they beat BoringSSL's portable C, are [§3.12](#312-the-portable-builds-bitsliced-aes-ghash-by-integer-products-renamed-rounds).
<!-- src: arithmetic on the table's rows: 1,890 ÷ 717 = 2.6, 4,334 ÷ 88 = 49 -->

**What the C shim holds, and why.** Swift has no public intrinsics for ARM's cryptography instructions, so the C header
wraps each in a `static inline __attribute__((always_inline))` function, and Swift inlines the wrapper as the
instruction itself: `bytes_aese`, `bytes_aesmc` (the encryption pair), `bytes_aesd`, `bytes_aesimc` (the decryption
pair); `bytes_sha1c`, `bytes_sha1p`, `bytes_sha1m`, `bytes_sha1h`, `bytes_sha1su0`, `bytes_sha1su1`; `bytes_sha256h`,
`bytes_sha256h2`, `bytes_sha256su0`, `bytes_sha256su1`; `bytes_sha512h`, `bytes_sha512h2`, `bytes_sha512su0`,
`bytes_sha512su1`; `bytes_pmull_low`, `bytes_pmull_high`; the byte reversals `bytes_rev32`, `bytes_rev32_words`,
`bytes_rev64`, `bytes_rev64_words`, and `bytes_ext8` (`ext` by eight bytes); `bytes_eor3` (a three-way XOR);
`bytes_timingsafe_enable` and `bytes_timingsafe_restore` (Apple's `timingsafe` calls, which Swift's `Darwin` module
doesn't export); `bytes_dit_read` (`mrs`) and `bytes_dit_write` (`msr`), the bare register, for reading the state in
tests. Vector arguments are clang `ext_vector_type`s, which Swift imports as `SIMD16<UInt8>`, `SIMD4<UInt32>`, and
`SIMD2<UInt64>`, so no conversion sits between Swift's values and the instruction. Everything else (key schedules,
rounds, modes, padding) is Swift, and so are the compositions of the wrappers: `aesRound` is
`bytes_aesmc(bytes_aese(…))`, and GHASH's whole-block reversal `reverse16` (and its inverse `unreverse16`) is
`bytes_rev64` then `bytes_ext8`. `AES.finish` writes its three-way XOR as plain `^`, which LLVM turns into `eor3` where
the target has the SHA-3 extension; GHASH calls `bytes_eor3`, because LLVM can't reassociate or split a wrapped
instruction. The pattern, and the `-Xcc -DBYTES_PORTABLE` flag a client building a portable Bytes needs, are
[OPTIMIZATION.md Part II §4](OPTIMIZATION.md#4-write-simd-by-hand-and-reach-instructions-swift-cannot-name) and
[§15](OPTIMIZATION.md#15-builds-and-traits-optimized-portable-and-no-c); the instructions themselves are
[CRYPTO-FOUNDATIONS.md §8](CRYPTO-FOUNDATIONS.md#8-the-hardware-armv8s-cryptography-instructions).
<!-- src: CBytesCrypto.h; AES.swift `aesRound`, `AES.finish`; AESGCM.swift `reverse16`/`unreverse16`, `xor3`; DataIndependentTiming.swift -->

`AES.encrypt` shows both sides of the condition. The hardware side is a one-block pass of `encryptBlocks`, which reads
the fifteen round keys once at constant indices and runs each round through the shims on every block:

```swift
public func encrypt(_ block: SIMD16<UInt8>) -> SIMD16<UInt8> {
    #if HardwareCrypto && arch(arm64) && !Portable
    var blocks = InlineArray<1, SIMD16<UInt8>>(repeating: block)
    encryptBlocks(&blocks)
    return blocks[0]
    #else
    var blocks = InlineArray<4, SIMD16<UInt8>>(repeating: .zero)
    blocks[0] = block
    // Unsafe: the bitsliced keys' storage, read inside the closure only.
    bitslicedKeys.span.withUnsafeBufferPointer { keys in
        unsafe AESBitsliced.encrypt(&blocks, keys: keys.baseAddress!, rounds: rounds)
    }
    return blocks[0]
    #endif
}

func encryptBlocks<let count: Int>(_ blocks: inout InlineArray<count, SIMD16<UInt8>>) {
    let k0 = roundKeys[0], k1 = roundKeys[1], k2 = roundKeys[2], k3 = roundKeys[3], k4 = roundKeys[4]
    …                                                   // k5 through k14 the same way
    AES.round(&blocks, k0)                              // aesRound (aese, aesmc) on every block
    …
    switch rounds {
    case 10: AES.lastRound(&blocks, k9, k10)            // bytes_aese, then XOR the final key
    …
    }
}
```
<!-- src: Bytes/Sources/BytesCrypto/AES.swift, AES.encrypt, AES.encryptBlocks, AES.round, AES.lastRound, abridged -->

The keys are read at constant indices on purpose: indexing the stored `InlineArray` with a loop variable copies the
whole schedule to the stack around every round
([§3.2.5](#325-round-keys-and-powers-at-constant-indices)).
<!-- src: AES.encryptBlocks doc comment -->

The assembly listings in this document are ARM64, in Apple's disassembly syntax: the destination register comes first,
then the sources, and a suffix on the mnemonic such as `.16b` or `.4s` says how a 128-bit vector register is divided
into lanes (sixteen bytes, four 32-bit words). Each line carries a comment saying what it does in that code, and the
first line of a listing says which function it is from and what its important registers hold. For a primer on reading
the syntax, see [FOUNDATIONS §3, "Reading ARM64 assembly"](FOUNDATIONS.md#3-reading-arm64-assembly). <!-- web -->On the web version,
hovering over or tapping an instruction explains it.<!-- /web -->

In the release object, each wrapper is one instruction, `aese` followed by its `aesmc`, the pair Apple's cores fuse
(from `AES.counterModeBatches12`):

```asm
; AES-128 rounds on one block in v31 (AES.counterModeBatches12); v0, v1 = round keys 0 and 1
; Each round is aese (AddRoundKey, SubBytes, ShiftRows) then aesmc (MixColumns) on the same register,
; which is what lets the core fuse the pair. The .16b suffix: the 128-bit register as sixteen bytes.
aese.16b	v31, v0			; round 1 on the block: XOR in key 0, substitute and shift the bytes
aesmc.16b	v31, v31		; mix the columns; same register in and out, so the pair fuses
aese.16b	v31, v1			; round 2: key 1, then SubBytes and ShiftRows
aesmc.16b	v31, v31		; round 2's MixColumns
```
<!-- src: listings/aes-ctr-batches12.txt, loop 1 at 0x1110–0x111c -->

The SHA-512 wrappers are declared even where the CPU lacks the instructions: the header defines
`BYTES_HAS_SHA512_INSTRUCTIONS` from `__ARM_FEATURE_SHA512` (which Swift's importer defines for arm64 macOS), and
without the feature it compiles the wrappers with a `target("sha3")` attribute so Swift can type-check them, then takes
its portable path because the constant folds to 0. Builds for iOS, tvOS, watchOS, and visionOS target a default CPU
without the feature (`apple-a12`), so SHA-512 runs in Swift there, though A13 and later devices have the instructions.
<!-- src: CBytesCrypto.h SHA-512 section; Writeups/Codecs-Crypto-Plan-2026-11-28.md review finding 1 (default CPU `apple-a12` lacks sha3/sha512) -->
No wrapper holds an algorithm. P-256's Montgomery product, which needs long carry chains, is Swift too, with its carries
written as LLVM's overflow intrinsics through `Builtin`
([§3.8](#38-p-256-a-field-written-for-p-a-comb-masked-selection-signed-windows)). DIT goes through Apple's
`timingsafe_enable_if_supported()` and `timingsafe_restore_if_supported(_:)`, as Apple's "Writing ARM64 code for Apple
platforms" recommends: the API checks the CPU, follows the write with a speculation barrier, and nests per thread. It is
set around private-key and nonce operations only; an enable and restore cost about 38 ns on the M1 Max (20 for the bare
`msr` pair they replaced), and the symmetric ciphers run without it ([§4.3](#43-data-independent-timing)).
<!-- src: CBytesCrypto.h SHA-512 section and DIT section comment (the P-256 section it also had was removed 2026-12-12); P256Field.swift header comment; DataIndependentTiming.swift withDataIndependentTiming; CryptoComparison/RESULTS.md "Round 2 in detail", step 4 ("An enable/restore pair costs 37.7 ns, against 20.2 ns", M1 Max) -->

**Swift's `Builtin` module is not a replacement yet.** A module built with the `BuiltinModule` feature can reach
`aese`, `aesmc`, `sha256h`, and `pmull` (`pmull64` is one `pmull.1q`), but not overloaded intrinsics such as `tbl1`.
Because the shims are already `always_inline`, moving the four that work would change which module holds them and leave
the machine code as it is. And `sha512h` and `eor3` as builtins crash `swift-frontend` ("Cannot select") when Bytes builds for iOS,
tvOS, watchOS, or visionOS, whose default CPU (`apple-a12`) lacks the SHA-3 and SHA-512 extensions, even behind a
constant-false guard. So the C stays.
<!-- src: LESSONS.md "Swift's `Builtin` reaches `aese`, `aesmc`, `sha256h`, and `pmull`"; Writeups/Codecs-Crypto-Plan-2026-11-28.md review finding 1 and decision 12; CryptoComparison/RESULTS.md "Method" ("The C shims stay") -->

### 1.4 How to run each build

A client chooses a build where it declares the dependency:

```swift
.package(url: …, from: …, traits: [.defaults]),     // optimized
.package(url: …, from: …, traits: ["Portable"]),    // the portable fallbacks
.package(url: …, from: …, traits: []),              // no C at all
```

In Bytes' own checkout, `swift build --traits Portable` and `swift build --disable-default-traits` select the last two
(give each its own `--scratch-path`). A client that builds a portable Bytes passes `-Xcc -DBYTES_PORTABLE` to its own
Swift targets too ([OPTIMIZATION.md §15](OPTIMIZATION.md#15-builds-and-traits-optimized-portable-and-no-c)).
<!-- src: Bytes/Package.swift traits; CryptoComparison/MATRIX.md last paragraph -->


## 2. The APIs, one primitive at a time

This section shows the public API: what each type is, a real use, the code it replaces, and why the Bytes form is faster
or safer, with a measured number. Each subsection ends with a **reference table** of its public declarations. The
techniques behind the numbers are [§3](#3-techniques-primitive-by-primitive); what each primitive promises is
[CRYPTO-FOUNDATIONS.md](CRYPTO-FOUNDATIONS.md#1-what-each-primitive-is-for).

The comparisons are with CryptoKit, Security, CommonCrypto, BoringSSL with its assembly, and swift-crypto 5.2.0 on
BoringSSL; a few M3 Ultra rows come from our benchmark suite against Apple's libraries. Bytes and BoringSSL are called
with keys made outside the timed call and the caller's buffers, where their APIs allow; CryptoKit, swift-crypto, and
Security through their natural one-shot forms, which allocate results. The **ratio** is Bytes' time divided by the best
other library's: below 1 is a win.
<!-- src: CryptoComparison/RESULTS.md header; CryptoComparison/MATRIX.md ("core", "API"); Bytes/Benchmarks/RESULTS.md `m3-final` -->


The examples below were compiled with Swift 6.4.4 and run against the replacement code on the same inputs: the
ciphertexts, tags, digests, keys, shared secrets, and the TLS record match byte for byte; signatures and HPKE messages
made by one side verify or open on the other.
<!-- src: co-a's probe, ~/Scratch/crypto-docs.noindex/probes/co-a/ (examples.swift, apple.swift, main.swift, run by check.sh --run; Apple Swift 6.4.4, swiftlang-6.4.4.3.6, against the package's already-built Debug products, no package build): every check printed "ok" -->

### 2.1 AEADs: `AESGCM` and `ChaCha20Poly1305`

**What it is.** An AEAD encrypts a message and returns a tag over the ciphertext and some associated data; opening
checks the tag and decrypts ([CRYPTO-FOUNDATIONS.md §4.7](CRYPTO-FOUNDATIONS.md#47-the-aead-interface-as-a-contract)).
`AESGCM` takes a 16-, 24-, or 32-byte key; `ChaCha20Poly1305` a 32-byte key. Both take a 12-byte nonce, return a
16-byte tag, and work in place. A message is at most 2³⁶ − 32 bytes for AES-GCM (SP 800-38D's limit) and (2³² − 1) × 64
for ChaCha20-Poly1305 (RFC 8439's 32-bit block counter).
<!-- src: AESGCM.swift, ChaCha20Poly1305.swift (maximumMessageByteCount, package) -->

**Using it.** The key is set up once: `AESGCM.init` expands the AES schedule and computes the hash key H = E(K, 0¹²⁸)
and, in the hardware build, its powers H¹…H⁹, which every message then reuses. `seal` encrypts the span it is given and returns the tag; `open`
throws `.mismatch` for a forged message:

```swift
import Bytes
import BytesCrypto

let aead = AESGCM(key: key.span.bytes)          // 16, 24, or 32 bytes: the schedule and H (and H¹…H⁹), once
var span = message.mutableSpan                  // message: [UInt8], or any memory you own
var bytes = MutableRawSpan(mutating: &span)
let tag = aead.seal(&bytes, nonce: nonce.span.bytes, authenticating: header.span.bytes)   // InlineArray<16, UInt8>

// … later, with the ciphertext in `bytes`:
do throws(BytesError) {
    try aead.open(&bytes, nonce: nonce.span.bytes, authenticating: header.span.bytes, tag: tag.span.bytes)
} catch {
    // .mismatch: `bytes` holds the ciphertext it was given
}
```
<!-- src: AESGCM.swift doc comment, extended to compile; co-a's probe (examples.swift bytesSealGCM, bytesOpenGCM; checked against CryptoKit at 0, 1, 64, 1,000, and 4,096 bytes, and with a forged tag) -->

`ChaCha20Poly1305` has the same three calls. Inside the module, code that chooses a cipher at run time (a TLS suite, an
HPKE context) holds it in a small struct with one optional per cipher, not an existential, so the choice is a branch
rather than a dynamic call, and reaching the cipher through `inout self` does not copy its few hundred bytes of key
material on every record.
<!-- src: AEAD.swift (`struct KeyedAEAD`, its doc comment: "Two optionals (exactly one set) and `mutating` methods, not an enum … copied the whole 560-byte enum … `memcpy` of 0x230 three times a record"); CryptoComparison/RESULTS.md "2026-12-05: the M3 Ultra benchmark pass" ("TLS record protection's AEAD reached in place (it was copied, 560 bytes, three times a record)"); Bytes/Benchmarks/RESULTS.md "2026-11-28, later: one AEAD protocol for TLS and HPKE" (M1 Max, 2026-11-28, when the choice was an enum with the same `@inline(__always)` methods: instructions the same on all 28 AEAD, TLS, and HPKE rows; the struct was not measured that way); LESSONS.md "An enum over two ciphers costs nothing when its methods are `@inline(__always)`" -->

**The contract, path by path.** Both ciphers promise that a forged message is left as it was: when the tag doesn't
match, `open` throws with the buffer holding the ciphertext it was called with. How they keep that promise depends on
the length, and it matters if another thread can see the buffer:

| Path | When the tag is checked | What the buffer may hold during `open` |
|---|---|---|
| AES-GCM, hardware build, 128 bytes or more | after one pass that hashes and decrypts | a forged message's decryption, encrypted back before `open` throws |
| ChaCha20-Poly1305, 512 bytes or more | after one pass that authenticates and decrypts | the same |
| Either cipher's `lanes:` form, when the message splits | after every lane has hashed and decrypted its chunk | the same; the whole message is encrypted back on the lanes |
| AES-GCM, portable builds, any length | before anything is decrypted | the ciphertext |
| Shorter messages, both ciphers | before anything is decrypted | the ciphertext |

So don't read the buffer from another thread while `open` runs. Why the long messages are decrypted in the same pass as
they are authenticated (one read of memory instead of two) is [§3.2](#32-aes-gcm-stitching-aggregated-ghash-and-the-short-path)
and [§3.4](#34-poly1305-limbs-and-stitching-with-chacha20); the restore on the lanes is
[§6.5](#65-open-on-lanes-restore-on-a-bad-tag).
<!-- src: AESGCM.open (`done = message.byteCount < 128 ? 0 : … openBatches`, the restoring counterMode; the #else branch checks first); ChaCha20Poly1305.open (`stitched = message.byteCount >= 512`); ParallelCiphers.swift AESGCM.open(…lanes:) and ChaCha20Poly1305.open(…lanes:) (restore on mismatch); parallelChunks -->

A nonce must never repeat under one key: two messages sealed with the same key and nonce give away their XOR, and for
GCM the hash key too ([CRYPTO-FOUNDATIONS.md §1.2](CRYPTO-FOUNDATIONS.md#12-confidentiality-block-ciphers-stream-ciphers-modes)).
TLS's record nonces don't repeat (the sequence number XOR a per-direction IV); HPKE's contexts are `~Copyable` for the
same reason.
<!-- src: AESGCM doc comment; HPKE.swift Sender doc comment -->

**Without it.** CryptoKit's AEADs take `Data` (or any `DataProtocol`) and return a `SealedBox`; the ciphertext and tag
are new `Data` values, and opening returns the plaintext as another:

```swift
import CryptoKit

let key = SymmetricKey(data: keyBytes)
let box = try AES.GCM.seal(Data(message), using: key, nonce: AES.GCM.Nonce(data: nonce), authenticating: Data(header))
let ciphertext = box.ciphertext                 // Data
let tag = box.tag                               // Data

let opened = try AES.GCM.open(AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: ciphertext, tag: tag),
                              using: key, authenticating: Data(header))   // a new Data
```
<!-- src: CryptoComparison/Sources/Contestants/Ciphers.swift (the .cryptoKit seal and open cases); co-a's probe apple.swift kitSealGCM/kitOpenGCM -->

`ChaChaPoly` has the same shape. CommonCrypto has no AEAD.

**Why it's faster.** The fixed cost of a call is most of a short message's time, and the Bytes form has no fixed cost
beyond the cipher: no box, no `Data`, no copy in or out, and a key set up once. On the M3 Ultra, sealing 1 MB as 1 KB
messages took 237 µs against CryptoKit's 956, and as 64-byte messages 3,838 µs against 12,517. For one 1 MB message
CryptoKit's assembly was ahead, 109 µs against 116. ChaCha20-Poly1305 sealed 1 MB in 443 µs against CryptoKit's 1,241.
<!-- src: BytesCompression baseline `m3-final` (M3 Ultra, p50), rows "AES-128-GCM seal 1 KB (x1024)", "64 B (x16384)", "1 MB (x1)", "ChaCha20-Poly1305 seal 1 MB (x1)": Bytes / CryptoKit; the 12,517 µs is quoted in OPTIMIZATION.md's source comment (12,517,375 ns; `Tools/bench-table` prints it to two digits, 13,000) -->

On the M1 Max, against every library, one message at a time:

| AES-128-GCM seal (M1 Max, p50) | Bytes | BoringSSL | swift-crypto | CryptoKit | Ratio |
|---|---:|---:|---:|---:|---:|
| 64 B | 82 ns | 62 ns | 1.13 µs | 2.20 µs | 1.32 |
| 1,350 B | 354 ns | 259 ns | 1.36 µs | 2.42 µs | 1.37 |
| 16 KB | 2.77 µs | 2.38 µs | 3.91 µs | 4.62 µs | 1.16 |
| 1 MB | 176 µs | 150 µs | 189 µs | 169 µs | 1.17 |
| mallocs a message | 0 | 0 | 7–8 | 26–27 | |

<!-- src: CryptoComparison baseline `cmp-round2-optimized` (M1 Max, p50), `Tools/bench-table CryptoComparison --pivot Bytes --metric 'Time \(wall clock\)'`: rows "AES-128-GCM seal 64 B / 1,350 B / 16 KB / 1 MB"; mallocs: the same baseline's "Allocations: AES-128-GCM seal …" rows (swift-crypto 7 at 0 B, 8 otherwise; CryptoKit 26 at 0 B, 27 otherwise); bench-table prints 3–4 significant digits, rounded here to three -->

| ChaCha20-Poly1305 seal (M1 Max, p50) | Bytes | BoringSSL | swift-crypto | CryptoKit | Ratio |
|---|---:|---:|---:|---:|---:|
| 0 B | 157 ns | 209 ns | 1.44 µs | 2.13 µs | 0.75 |
| 64 B | 305 ns | 258 ns | 1.57 µs | 2.47 µs | 1.18 |
| 1,350 B | 1.36 µs | 1.03 µs | 2.41 µs | 4.50 µs | 1.31 |
| 16 KB | 8.59 µs | 10 µs | 12 µs | 28 µs | 0.86 |
<!-- src: CryptoComparison baseline `cmp-round2-chacha` (M1 Max, p50, after Poly1305's carry change), `Tools/bench-table CryptoComparison --pivot Bytes --metric 'Time \(wall clock\)'`: rows "ChaCha20-Poly1305 seal 0 B / 64 B / 1,350 B / 16 KB"; that run has no 1 MB or allocation rows -->

At 1 MB Bytes sealed ChaCha20-Poly1305 in 540 µs against BoringSSL's 656 (0.82). ChaCha20-Poly1305 makes the same
allocations as AES-GCM (Bytes and BoringSSL none, swift-crypto 7–8, CryptoKit 26–27).
<!-- src: CryptoComparison baseline `cmp-final-optimized` (M1 Max, p50) -->

CryptoKit and swift-crypto pay 1–2 µs and 7 to 27 allocations a message; BoringSSL, called in place like Bytes, pays
neither. At short sizes on the M1 Max it is ahead on AES-GCM seal (1.32–1.46), while opening is level or close: 64
bytes in 71 ns against 65 (1.09), 1,350 bytes in 287 ns against 288 (1.00).
<!-- src: `cmp-round2-optimized` (M1 Max, p50) -->

For long messages the current code is ahead or level. On the M3 Ultra, idle, p50 wall time:

| AES-GCM (M3 Ultra, p50) | Bytes | BoringSSL | Bytes ÷ BoringSSL |
|---|---:|---:|---:|
| AES-128 seal 16 KB | 1.836 µs | 1.873 µs | 0.98 |
| AES-128 seal 1 MB | 111 µs | 119 µs | 0.93 |
| AES-128 open 16 KB | 1.757 µs | 2.146 µs | 0.82 |
| AES-128 open 1 MB | 112 µs | 137 µs | 0.82 |
| AES-256 seal 16 KB | 1.937 µs | 2.040 µs | 0.95 |
| AES-256 seal 1 MB | 119 µs | 128 µs | 0.93 |
| AES-256 open 16 KB | 2.077 µs | 2.191 µs | 0.95 |
| AES-256 open 1 MB | 135 µs | 143 µs | 0.94 |
<!-- src: CryptoComparison/RESULTS.md "2026-12-21: AES-GCM batch loops", "Against BoringSSL" (baseline quiet-1221) -->


On ChaCha20-Poly1305, every conditional branch in `seal` and `open` tests a length or an offset: each carry of the
Poly1305 accumulator, which depends on the secret key, is the top word of a 128-bit sum rather than a branch
([§3.4](#34-poly1305-limbs-and-stitching-with-chacha20)). On the M1 Max BoringSSL is ahead on seal from 16 to 1,373
bytes (1.18–1.32) and on open at 16 and 64 bytes (1.20 and 1.23); open at 1,350 bytes is level (1.01).
<!-- src: CryptoComparison/RESULTS.md "2026-11-29: round 2", "Poly1305's carries without branches"; baseline `cmp-round2-chacha` -->


<!-- viz: co-seal-compare -->
**Panel A, M3 Ultra (p50): 1 MB sealed as messages of one size, µs.**

| Messages | Bytes | CryptoKit |
|---|---:|---:|
| AES-128-GCM, 1 MB × 1 | 116 | 109 |
| AES-128-GCM, 16 KB × 64 | 126 | 151 |
| AES-128-GCM, 1 KB × 1,024 | 237 | 956 |
| AES-128-GCM, 64 B × 16,384 | 3,838 | 12,517 |
| ChaCha20-Poly1305, 1 MB × 1 | 443 | 1,241 |

**Panel B, M1 Max, p50: one message, the two M1 Max tables above, and AES-GCM's mallocs a message: Bytes 0, BoringSSL 0, swift-crypto 7–8, CryptoKit 26–27.** <!-- web -->The figure adds the code each side writes, with the lines that
allocate or copy marked.<!-- /web -->
<!-- /viz -->

**Reference**

| Declaration | Kind | What it is |
|---|---|---|
| `AESGCM` | struct, `Sendable` | AES-GCM with 128-, 192-, or 256-bit keys, 12-byte nonces, 16-byte tags |

| `AESGCM.init(key:)` | initializer | the key schedule, H, and (hardware build) its powers; precondition: 16, 24, or 32 bytes |
| `AESGCM.seal(_:nonce:authenticating:)` | method | encrypts in place, returns `InlineArray<16, UInt8>`; precondition: a 12-byte nonce |
| `AESGCM.open(_:nonce:authenticating:tag:)` | method, `throws(BytesError)` | checks and decrypts in place; `.mismatch` for a forgery, `.invalidValue` for a tag not 16 bytes or a message too long |
| `AESGCM.seal(_:nonce:authenticating:lanes:)` | method | the same ciphertext and tag, split across up to `lanes` cores ([§2.11](#211-multi-core-entry-points)) |
| `AESGCM.open(_:nonce:authenticating:tag:lanes:)` | method, `throws(BytesError)` | the same check, split across cores |
| `ChaCha20Poly1305` | struct, `Sendable` | ChaCha20-Poly1305 (RFC 8439) with a 32-byte key |

| `ChaCha20Poly1305.init(key:)` | initializer | precondition: 32 bytes |
| `ChaCha20Poly1305.seal(_:nonce:authenticating:)` | method | as AES-GCM's |
| `ChaCha20Poly1305.open(_:nonce:authenticating:tag:)` | method, `throws(BytesError)` | as AES-GCM's |
| `ChaCha20Poly1305.seal(_:nonce:authenticating:lanes:)`, `open(_:nonce:authenticating:tag:lanes:)` | methods | the multi-core forms |

### 2.2 AES and counter mode

**What it is.** `AES` is the block cipher's key schedule and encryption, for code that builds its own mode, and
`counterMode` is counter mode in the three counter layouts that formats use
([CRYPTO-FOUNDATIONS.md §3.4](CRYPTO-FOUNDATIONS.md#34-counter-mode-and-its-three-layouts)). `AES.Counter` carries the
next counter block and how it counts: `init(littleEndianFrom:)` is a 128-bit little-endian counter (WinZip AES, which
starts at 1); `init(bigEndian32BitCounterIn:)` counts the last four bytes big-endian and wraps (GCM's);
`init(bigEndian64BitCounterIn:)` counts the last eight bytes big-endian and wraps with no carry into the first eight
(CommonCrypto's `kCCModeOptionCTR_BE`, which Apple Encrypted Archives use). There is no decryption: counter mode and GCM
never run the inverse cipher.
<!-- src: AES.swift (header, AES.Counter and its Layout cases, counterMode); LESSONS.md "CommonCrypto's CTR mode (`kCCModeOptionCTR_BE`) counts only the block's last 8 bytes" -->

**Using it.**

```swift
let aes = AES(key: key.span.bytes)                                    // 16, 24, or 32 bytes
var counter = AES.Counter(bigEndian64BitCounterIn: iv.span.bytes)     // CommonCrypto's kCCModeOptionCTR_BE
var span = data.mutableSpan
var bytes = MutableRawSpan(mutating: &span)
aes.counterMode(&bytes, counter: &counter)                            // encrypts and decrypts alike
```
<!-- src: AES.swift doc comment, with the in-place form and the 64-bit layout; co-a's probe (examples.swift bytesCTR: equal to CommonCrypto's output for 1,000 bytes from a random IV and from an IV whose low word is 0xFFFF_FFFF_FFFF_FFFF) -->

The counter advances past the blocks used, and a call that ends inside a block keeps the rest of that block's keystream
(`pending`), so a stream can be encrypted in pieces of any size and gives the same bytes as one call: 1,000 bytes fed in
7-byte pieces come out as CommonCrypto's one call makes them. `counterMode(_:into:counter:)` writes to a
separate output, which may be the input's own memory only if the two coincide exactly. `encrypt(_:)` encrypts one block
as a `SIMD16<UInt8>`, byte 0 in lane 0.
<!-- src: AES.counterMode doc comments; AES.Counter.pending/pendingCount; co-a's probe bytesCTRPieces -->

**Without it.** CommonCrypto has counter mode through a cryptor, which a one-shot caller creates, uses, and releases:

```swift
import CommonCrypto

var cryptor: CCCryptorRef?
let created = CCCryptorCreateWithMode(
    CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
    iv, key, key.count, nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &cryptor
)
guard created == kCCSuccess, let cryptor else { … }
defer { CCCryptorRelease(cryptor) }
var output = [UInt8](repeating: 0, count: data.count)
var moved = 0
guard CCCryptorUpdate(cryptor, data, data.count, &output, output.count, &moved) == kCCSuccess else { … }
```
<!-- src: CryptoComparison/Sources/Contestants/Ciphers.swift (the .commonCrypto case), with the status checks; co-a's probe apple.swift commonCryptoCTR -->

Its documentation doesn't say what happens when the 64-bit counter wraps; we checked (no carry into the
first eight bytes), and Bytes' 64-bit layout matches it byte for byte at the wrap. CryptoKit has no counter mode.
<!-- src: AES.Counter.Layout.bigEndian64 comment ("checked: a counter at 2⁶⁴ − 1 goes to 0 with the first half unchanged"); co-a's probe (the wrapping IV) -->

**Why it's faster.** Counter mode's blocks are independent, so Bytes keeps twelve of them in flight through the AES
units ([§3.1](#31-aes-counter-mode-twelve-chains-in-flight)), and what is left after the twelve- and eight-block
batches goes through one pass of 1, 2, 4, or 8 blocks (`counterModeTail`). At 1 MB, CommonCrypto's assembly stays ahead:

| AES-CTR 1 MB (M1 Max, p50) | Bytes | CommonCrypto | BoringSSL | swift-crypto | Ratio |
|---|---:|---:|---:|---:|---:|
| AES-128 | 88 µs | 78 µs | 87 µs | 126 µs | 1.13 |
| AES-256 | 129 µs | 107 µs | 124 µs | 161 µs | 1.21 |
<!-- src: CryptoComparison baseline `cmp-final-optimized` (M1 Max, p50): rows "AES-128-CTR 1 MB", "AES-256-CTR 1 MB" (a later run agrees within drift: 90 and 135 µs) -->

That gap is 4.4 cycles a block against CommonCrypto's 3.8 ([§9](#9-what-swift-cannot-reach-yet)). At 1 KB, where the
fixed cost of a call counts, the one-pass tail keeps Bytes level with BoringSSL, and CommonCrypto pays for
its cryptor per call:

| AES-CTR 1 KB (M1 Max, p50) | Bytes | CommonCrypto | BoringSSL | swift-crypto | Ratio |
|---|---:|---:|---:|---:|---:|
| AES-128 | 99 ns | 284 ns | 99 ns | 313 ns | 1.00 |
| AES-256 | 139 ns | 367 ns | 135 ns | 353 ns | 1.03 |
| mallocs, AES-128 | 0 | 2 | 0 | 2 | |
<!-- src: CryptoComparison baseline `cmp-round2-optimized` (M1 Max, p50): rows "AES-128-CTR 1 KB", "AES-256-CTR 1 KB", "Allocations: AES-128-CTR 1 KB"; CryptoComparison/RESULTS.md "the final run" Behind table (4.4 cycles a block against 3.8) and "2026-11-29: round 2" (AES-128-CTR 1 KB 252 → 99 ns) -->

Encrypting the last blocks one at a time instead would take 252 ns (2.60 times BoringSSL's time): for 1 KiB, 2,801
instructions against 1,827, and 786 cycles against 299.
<!-- src: CryptoComparison/RESULTS.md "2026-11-29: round 2" (final run 252 ns, 2.60; CryptoTiming 2,801 → 1,827 instructions, 786 → 299 cycles, M1 Max); AES.swift counterModeTail, counterModePass -->

**Reference**

| Declaration | Kind | What it is |
|---|---|---|
| `AES` | struct, `Sendable` | an AES key schedule, for encryption |
| `AES.rounds` | let | 10, 12, or 14 |
| `AES.init(key:)` | initializer | precondition: 16, 24, or 32 bytes |
| `AES.encrypt(_:)` | method | one block, `SIMD16<UInt8>` in and out |
| `AES.Counter` | struct, `Sendable` | the next counter block, its layout, and pending keystream |
| `AES.Counter.init(littleEndianFrom:)` | initializer | a 128-bit little-endian counter from a `UInt64` (WinZip AES) |
| `AES.Counter.init(bigEndian32BitCounterIn:)` | initializer | the last 4 bytes count, wrapping (GCM); precondition: 16 bytes |
| `AES.Counter.init(bigEndian64BitCounterIn:)` | initializer | the last 8 bytes count, wrapping, no carry (CommonCrypto's CTR_BE); precondition: 16 bytes |
| `AES.counterMode(_:into:counter:)` | method | input XOR keystream into `output` |
| `AES.counterMode(_:counter:)` | method | in place |
| `AES.counterMode(_:counter:lanes:)` | method | in place, split across up to `lanes` cores |
| `AES.decrypt(_:)` | method | one block through the inverse cipher; derives its round keys on every call with the AES instructions |
| `AES.CBCDecryptor` | struct, `Sendable` | CBC decryption (NIST SP 800-38A) of whole blocks with the chain carried between calls: 7z's and RAR5's AES-256-CBC, RAR3's AES-128-CBC |
| `AES.CBCDecryptor.init(key:iv:)`, `init(_:iv:)` | initializers | from a key or a key schedule already made, with the IV as a `RawSpan` or `SIMD16<UInt8>` |
| `AES.CBCDecryptor.decrypt(_:into:)`, `decrypt(_:)` | mutating methods | whole blocks, into another span or in place |
| `AES.CBCDecryptor.reset(iv:)` | mutating method | a new stream under the same key |

CBC decryption has no chain between blocks (each block's input is ciphertext), so the hardware build decrypts eight at a
time, then four, then one, with the middle round keys passed through `aesimc` once when the decryptor is made. One
megabyte takes 1.45 M instructions and 52 µs for AES-128 and 1.97 M and 71 µs for AES-256 on the M3 Ultra (CommonCrypto:
1.72 M and 2.29 M instructions, 55 and 73 µs); the portable build takes 3.62 and 4.99 ms.
<!-- src: Bytes/Benchmarks/RESULTS.md "AES decryption, CBC, and `PBKDF2.Chain` (2026-12-10, M3 Ultra, macOS 27.2.1, Swift 6.4.4; …)" (table rows "AES-128-CBC decrypt 1 MB", "AES-256-CBC decrypt 1 MB", the portable row; "Kept: 8 in registers, then 4, then 1"); AESDecryption.swift header and `CBCDecryptor` doc comment -->

### 2.3 Hashes and MACs

**What it is.** `HashFunction` is the protocol HMAC, PBKDF2, and HKDF are generic over: `blockByteCount`,
`digestByteCount`, `init()`, `update(_:)`, and `finalize(into:)`. `SHA1`, `SHA224`, and `SHA256` add
`finalize() -> InlineArray<N, UInt8>` and `static hash(_:)`; `SHA384` and `SHA512` have only the protocol's members
(write the digest with `finalize(into:)`). SHA-1 is broken for collisions and kept for HMAC-SHA1 and PBKDF2-HMAC-SHA1,
which formats require and which don't depend on collision resistance. `HMAC<H>` is the keyed MAC over any of them, and
`constantTimeEquals(_:_:)` compares two byte strings in time that depends only on their length.
<!-- src: SHA.swift (HashFunction, SHA1, SHA224, SHA256, SHA384, SHA512 declarations; SHA1 doc comment; constantTimeEquals) -->

**Using it.**

```swift
var hash = SHA256()
hash.update(header.span.bytes)
hash.update(body.span.bytes)
let digest = hash.finalize()                     // InlineArray<32, UInt8>

var mac = HMAC<SHA256>(key: key.span.bytes)      // the padded key's two states, computed once
mac.update(message.span.bytes)
var tag = InlineArray<32, UInt8>(repeating: 0)
do {
    var span = tag.mutableSpan
    var bytes = MutableRawSpan(mutating: &span)
    mac.finalize(into: &bytes)
}
let valid = constantTimeEquals(tag.span.bytes, received.span.bytes)
```
<!-- src: SHA.swift HashFunction doc comment; KeyDerivation.swift HMAC doc comment (its `finalize() -> [UInt8]` replaced by the non-allocating `finalize(into:)`); co-a's probe (examples.swift bytesSHA256, bytesHMAC: equal to CryptoKit's and CommonCrypto's) -->

An `HMAC` value holds the key's inner and outer hash states, already past the padded key, so copying a keyed MAC and
using the copy costs only the message's hashing: PBKDF2 does that for each of its thousands of iterations. `HMAC.init`
clears its padded key with `memset_s` before returning. `HMAC.finalize()` returns `[UInt8]`, an allocation: use
`finalize(into:)` or `authenticationCode(for:key:into:)` on a hot path.
<!-- src: KeyDerivation.swift (HMAC doc comment, init's secureZero, finalize() -> [UInt8]); Bytes/Benchmarks/RESULTS.md "2026-11-28, latest" "HMAC clears its padded key" -->

**Tags are compared with `constantTimeEquals`.** An early-exit comparison tells an attacker who can time it how many
leading bytes of a guessed tag were right. `constantTimeEquals` ORs the differences of every byte together and tests the
result once; compiled on its own, its only conditional branches test the lengths and the loop counters, and the result
is a `cset`. Its contract covers inputs of equal length: different lengths return `false` at once. `==` on `Data` or
`[UInt8]` makes no timing promise.
<!-- src: SHA.swift constantTimeEquals; listings/README.md and listings/constant-time-equals.txt (the standalone function: every branch tests the length or a loop counter, the result is `cset`) -->

**Without it.**

```swift
import CryptoKit

var hash = SHA256()
hash.update(data: header)
hash.update(data: body)
let digest = hash.finalize()                     // SHA256Digest

let key = SymmetricKey(data: keyBytes)
let mac = HMAC<SHA256>.authenticationCode(for: message, using: key)
let valid = HMAC<SHA256>.isValidAuthenticationCode(received, authenticating: message, using: key)
```

```swift
import CommonCrypto

var mac = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA256), key, key.count, message, message.count, &mac)
```
<!-- src: CryptoComparison/Sources/Contestants/Hashes.swift (CryptoKit's SHA and HMAC calls, CommonCrypto's CCHmac); co-a's probe apple.swift kitSHA256, kitHMAC, commonCryptoHMAC -->

CryptoKit builds a `SymmetricKey` and an HMAC per call; each `authenticationCode` hashes the padded key again.

**Why it's faster.** Short messages, where the fixed cost dominates, are Bytes' strongest rows; a megabyte is not:

| Row (M1 Max, p50) | Bytes | BoringSSL | CommonCrypto | swift-crypto | CryptoKit | Ratio |
|---|---:|---:|---:|---:|---:|---:|
| SHA-256, 64 B | 54 ns | 60 ns | 213 ns | 204 ns | 435 ns | 0.90 |
| HMAC-SHA256, 64 B | 148 ns | 209 ns | 357 ns | 815 ns | 1,637 ns | 0.71 |
| SHA-256, 1 MB | 476 µs | 423 µs | 433 µs | 425 µs | 425 µs | 1.13 |
| SHA-512, 1 MB | 717 µs | 724 µs | 725 µs | 723 µs | 720 µs | 1.00 |
| mallocs, HMAC-SHA256 64 B | 0 | 0 | 0 | 3 | 8 | |
<!-- src: CryptoComparison baseline `cmp-final-optimized` (M1 Max, p50): rows "SHA-256 64 B", "HMAC-SHA-256 64 B", "SHA-256 1 MB", "SHA-512 1 MB", "Allocations: HMAC-SHA-256 64 B" -->

Counted in instructions, with a MAC made for every 64-byte message, 16,384 of them took 22.0 M instructions against
CryptoKit's 341 M (M1 Max), the wipe of the padded key included. SHA-1, SHA-224, and SHA-256 at 1 MB are 7 to 13%
behind the best other library: fewer instructions, more cycles, from how LLVM assigns registers around `sha256h`
([§3.5](#35-sha-hardware-rounds-constants-and-the-register-assignment-limit)). SHA-384 and SHA-512 run on the SHA-512
instructions and tie.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-28, latest" "HMAC clears its padded key" (BytesCompression baselines cc-hmac-nowipe → cc-hmac-wipe-block, M1 Max: 21.0 → 22.0 M, CryptoKit 341 M); CryptoComparison/RESULTS.md "the final run" (SHA-1/224/256 1 MB 1.07–1.13, "`sha256h`'s register assignment"; SHA-384/512 1 MB 0.99–1.00) -->

**Reference**

| Declaration | Kind | What it is |
|---|---|---|
| `HashFunction` | protocol, `Sendable` | `blockByteCount`, `digestByteCount`, `init()`, `update(_:)`, `finalize(into:)` |
| `SHA1` | struct | 64-byte blocks, 20-byte digest; `update(_:)`, `finalize(into:)`, `finalize() -> InlineArray<20, UInt8>`, `static hash(_:)` |
| `SHA224` | struct | SHA-256's block function from other initial values; 28-byte digest; the same four members |
| `SHA256` | struct | 64-byte blocks, 32-byte digest; the same four members |
| `SHA384` | struct | 128-byte blocks, 48-byte digest; `update(_:)`, `finalize(into:)` |
| `SHA512` | struct | 128-byte blocks, 64-byte digest; `update(_:)`, `finalize(into:)` |
| `MD5` | struct | RFC 1321, 64-byte blocks, 16-byte digest; for formats that use it (StuffIt 5's password check and key), the same four members as `SHA1` |
| `BLAKE2sp` | struct | the eight-leaf tree of BLAKE2s (RFC 7693; RAR5's file hash), whole 512-byte stripes compressed four leaves at a time; `init(key:digestByteCount:salt:personalization:)` for a keyed hash of 1 to 32 bytes; `update(_:)`, `finalize(into:)`, `finalize()`, `static hash(_:)` |
| `blockByteCount`, `digestByteCount`, `init()` on each | static vars, initializer | the protocol's requirements |
| `HMAC<H: HashFunction>` | struct, `Sendable` | a keyed MAC; keys longer than a block are hashed first (RFC 2104) |
| `HMAC.init(key:)` | initializer | the two padded states, the padded key cleared |
| `HMAC.update(_:)` | method | more message |
| `HMAC.finalize(into:)` | method | the MAC into the start of a span (`H.digestByteCount` bytes) |
| `HMAC.finalize()` | method | the MAC as `[UInt8]` (allocates) |
| `HMAC.authenticationCode(for:key:into:)` | static method | one message's MAC |
| `HMAC.update(_:with:_:with:)` (`HMAC<SHA256>`) | static method | feeds two MACs at once, their blocks interleaved on the SHA instructions: about 1.5x the bytes a second over the blocks both have |
| `constantTimeEquals(_:_:)` | function | equal lengths and bytes, without an early exit |

### 2.4 Key derivation

**What it is.** HKDF (RFC 5869) turns a shared secret into keys: extract a pseudorandom key, then expand it with an
`info` string per key. PBKDF2 (RFC 8018) and scrypt (RFC 7914) turn a password into a key, slowly on purpose; scrypt also
takes memory ([CRYPTO-FOUNDATIONS.md §5](CRYPTO-FOUNDATIONS.md#5-hashes-macs-and-key-derivation)).
`HKDF<H>.Expander` keys the HMAC with the pseudorandom key once and expands any number of outputs from it.

**Using it.**

```swift
let expander = HKDF<SHA256>.Expander(salt: salt.span.bytes, inputKeyMaterial: sharedSecret.span.bytes)
expander.expand(info: keyLabel.span.bytes, into: &key)      // key, iv: MutableRawSpans of the lengths wanted
expander.expand(info: ivLabel.span.bytes, into: &iv)

PBKDF2.deriveKey(SHA1.self, password: password.span.bytes, salt: salt.span.bytes, iterations: 1000, into: &derived)

// scrypt with caller-owned scratch memory: sized once, then nothing allocates per key.
var scratch = [UInt8](repeating: 0, count: try Scrypt.scratchByteCount(cost: 1 << 14, blockSize: 8, parallelism: 1))
var scratchSpan = scratch.mutableSpan
var scratchBytes = MutableRawSpan(mutating: &scratchSpan)
try Scrypt.deriveKey(password: password.span.bytes, salt: salt.span.bytes, cost: 1 << 14, blockSize: 8, parallelism: 1,
                     scratch: &scratchBytes, into: &derived)
```
<!-- src: KeyDerivation.swift (HKDF.Expander and PBKDF2 doc comments); Scrypt.swift doc comment and deriveKey(…scratch:into:); co-a's probe (examples.swift bytesHKDF, bytesPBKDF2: equal to CryptoKit's HKDF and CommonCrypto's PBKDF2; bytesScrypt: RFC 7914 §12's second vector, N = 1024, r = 8, p = 16) -->

The scratch form allocates nothing (with `lanes` above 1, Dispatch's threads may) and leaves the scratch holding values
that depend on the password: clear it if that matters. The other `deriveKey` allocates exactly one buffer of
`scratchByteCount` bytes and clears it before freeing it. Both run the p independent blocks on up to `lanes` threads,
each lane with its own table ([§6.6](#66-tls-records-and-scrypt)). scrypt is not constant time, as no scrypt is: ROMix
reads its table at an index taken from the password-dependent block.
<!-- src: Scrypt.swift doc comment and both deriveKey doc comments -->

**Without it.**

```swift
import CryptoKit

let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: salt, info: info, outputByteCount: 32)
```

```swift
import CommonCrypto

var derived = [UInt8](repeating: 0, count: 66)
let status = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, password.utf8.count, salt, salt.count,
                                  CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1000, &derived, derived.count)
```
<!-- src: CryptoComparison/Sources/Contestants/Hashes.swift (HKDFContest .cryptoKit, PBKDF2Contest .commonCrypto); co-a's probe apple.swift kitHKDF, commonCryptoPBKDF2 (password as a String) -->

Apple's libraries have no scrypt; the comparison's competitors are BoringSSL's `EVP_PBE_scrypt` and swift-crypto.

**Why it's faster.** HKDF's expander keys its HMAC once for every label. PBKDF2 with SHA-1 or SHA-256 keeps only the
HMAC's two keyed states and works on words: no HMAC copy, buffer, padding, or byte swap per iteration. That is 187.7
instructions and 197.7 cycles a SHA-256 iteration on the M3 Ultra, where copying the keyed HMAC costs 767 and 250, and
the loop runs at the latency of the SHA instructions. Other hashes copy the keyed HMAC (two compressions a block)
instead of keying it again. The PBKDF2 rows below were measured with that copying loop, so they understate Bytes:
<!-- src: CryptoComparison/RESULTS.md "2026-12-21: PBKDF2 word loop and MD5" -->

| Row (M1 Max, p50) | Bytes | BoringSSL | CommonCrypto | swift-crypto | CryptoKit | Ratio |
|---|---:|---:|---:|---:|---:|---:|
| HKDF-SHA256, 32 B | 259 ns | 399 ns | | 2,142 ns | 3,748 ns | 0.65 |
| PBKDF2-HMAC-SHA1 ×1,000, 20 B | 69 µs | 94 µs | 190 µs | 96 µs | | 0.73 |
| PBKDF2-HMAC-SHA1 ×1,000, 66 B | 281 µs | 370 µs | 756 µs | 372 µs | | 0.76 |
| scrypt N = 2¹⁴, r = 8, p = 1 | 24 ms | 31 ms | | 31 ms | | 0.77 |
| mallocs, HKDF | 0 | 0 | | 12 | 22 | |
<!-- src: CryptoComparison baseline `cmp-final-optimized` (M1 Max, p50): rows "HKDF-SHA-256 32 B", "PBKDF2-HMAC-SHA-1 x1000 20 B", "… 66 B", "scrypt N=2^14 r=8 p=1" (bench-table prints 24000 and 31000 µs), "Allocations: HKDF-SHA-256 32 B" -->

On the M3 Ultra, with the copying loop, PBKDF2-HMAC-SHA1 with 1,000 iterations for a 34-byte key (two blocks) ran 1.43 M instructions against
CommonCrypto's 2.79 M, and 117 µs against 346. With p = 4 (N = 2¹⁴), running scrypt's four blocks on four lanes took
70 ms to 17 ms on the M3 Ultra, the same 775 M instructions ([§6.6](#66-tls-records-and-scrypt)); the single lane's
kernel is [§3.7](#37-scrypt-memory-and-a-chain-that-stays-scalar).
<!-- src: BytesCompression baseline `m3-final` (M3 Ultra, p50): row "PBKDF2-HMAC-SHA1 x1000, 34 bytes": Bytes / CommonCrypto, instructions 1,427,000 / 2,791,000, time 117 / 346 µs; Bytes/Benchmarks/RESULTS-scrypt-x509.md ("p = 4, N = 2^14: 70 ms on one lane, 17 ms on four (4.1x; same 775 M instructions)", M3 Ultra) -->

**Reference**

| Declaration | Kind | What it is |
|---|---|---|
| `HKDF<H: HashFunction>` | enum | RFC 5869's two steps |
| `HKDF.extract(salt:inputKeyMaterial:into:)` | static method | the pseudorandom key, HMAC(salt, ikm) |
| `HKDF.expand(pseudorandomKey:info:into:)` | static method | HKDF-Expand, keying a new HMAC; precondition: at most 255 digests |
| `HKDF.Expander` | struct, `Sendable` | an HMAC keyed with the pseudorandom key, for many outputs |
| `HKDF.Expander.init(pseudorandomKey:)` | initializer | from a pseudorandom key (TLS's secrets are ones) |
| `HKDF.Expander.init(salt:inputKeyMaterial:)` | initializer | extract, then key |
| `HKDF.Expander.expand(info:into:)` | method | HKDF-Expand into the span's length |
| `PBKDF2` | enum | RFC 8018's PBKDF2 |
| `PBKDF2.deriveKey(_:password:salt:iterations:into:)` | static method | generic over the hash; precondition: at least one iteration |
| `PBKDF2.Chain<H>` | struct, `Sendable` | one block of PBKDF2 advanced any number of iterations at a time, readable at every count: RAR5's key, hash key, and password check at N, N + 16, and N + 32 iterations cost N + 32 HMACs, not 3N + 48 |
| `PBKDF2.Chain.init(password:salt:blockIndex:)`, `iterate(_:)`, `value(into:)`, `wipe()` | initializer, methods | the chain after its first iteration; more iterations; the value so far; clears the keyed HMAC and the running values |
| `Scrypt` | enum | RFC 7914's scrypt |
| `Scrypt.scratchByteCount(cost:blockSize:parallelism:lanes:)` | static method, `throws(BytesError)` | the scratch the allocation-free form needs; rejects what RFC 7914 rejects |
| `Scrypt.deriveKey(password:salt:cost:blockSize:parallelism:lanes:scratch:into:)` | static method, `throws(BytesError)` | in the caller's scratch; `.insufficientCapacity` if it's too small |
| `Scrypt.deriveKey(password:salt:cost:blockSize:parallelism:lanes:into:)` | static method, `throws(BytesError)` | allocates one scratch buffer, cleared before it's freed |

### 2.5 Elliptic curves: `P256` and `P384`

**What it is.** `P256` and `P384` hold the NIST curves' keys and ECDSA signatures, with ECDSA verification and signing
and ECDH ([CRYPTO-FOUNDATIONS.md §6](CRYPTO-FOUNDATIONS.md#6-elliptic-curves)). One private-key type serves both ECDSA
and ECDH, where CryptoKit has `P256.Signing` and `P256.KeyAgreement`: formats such as Apple Encrypted Archives use one
key for both. Keys read the raw, X9.63, compressed, DER (SEC 1, PKCS #8, SubjectPublicKeyInfo), and PEM forms, and write
all but the compressed one, so they convert to and from CryptoKit's. Signing uses RFC 6979's nonces, hedged with 32
random bytes by default; signing, key generation, and ECDH are constant time in the key and the nonce, and verification,
which handles only public values, is not.
<!-- src: NISTCurves.swift (P256 doc comment and declarations) -->

**Using it.**

```swift
let key = try P256.PublicKey(x963Representation: point.span.bytes)         // 65 bytes: 04 ‖ x ‖ y
let signature = try P256.Signature(derRepresentation: der.span.bytes)
guard key.isValidSignature(signature, for: message.span.bytes) else { … }   // SHA-256 of the message

let privateKey = try P256.PrivateKey(pemRepresentation: pem)               // SEC 1 or PKCS #8
let secret = privateKey.sharedSecret(with: peerKey)                        // InlineArray<32, UInt8>: x of d·Q
let mine = privateKey.signature(for: message.span.bytes)                   // hedged RFC 6979 nonce
let wire = mine.rawBytes                                                   // InlineArray<64, UInt8>: r ‖ s
```
<!-- src: NISTCurves.swift P256 doc comment, extended to compile (its elided `else { … }` is the caller's); co-a's probe (examples.swift bytesVerify, bytesAgreeAndSign: a CryptoKit key in PKCS #8 PEM; the shared secret and public key equal CryptoKit's; each side's signature verifies on the other) -->

The fixed-size forms, `x963Bytes` and `rawBytes`, return `InlineArray`s, and
`withRawRepresentation(_:)` lends the private scalar in a buffer cleared afterwards; the `…Representation` properties
return `[UInt8]` or `String` and allocate. `Signature(derRepresentation:allowingZeroPadding:)` accepts zero bytes after
the DER when asked, for signatures stored in fixed-size fields as Apple Encrypted Archives store them. `P384` has the same
shapes with 48-byte coordinates (97-byte X9.63, 49-byte compressed, 96-byte raw signature) and hashes messages with
SHA-384.
<!-- src: NISTCurves.swift (P256 and P384 declarations and doc comments) -->

**Without it.**

```swift
import CryptoKit

let signingKey = try P256.Signing.PrivateKey(pemRepresentation: pem)
let signature = try signingKey.signature(for: Data(message))                // P256.Signing.ECDSASignature
let agreementKey = try P256.KeyAgreement.PrivateKey(pemRepresentation: pem) // the same key, a second type
let shared = try agreementKey.sharedSecretFromKeyAgreement(with: peer)     // SharedSecret
let valid = publicKey.isValidSignature(signature, for: Data(message))
```
<!-- src: CryptoComparison/Sources/Contestants/Curves.swift (the CryptoKit cases); co-a's probe apple.swift kitSign, kitAgree, kitVerify -->

**Why it's faster.** The private-key operations use a comb for the generator and signed windows for any other point,
all constant time ([§3.8](#38-p-256-a-field-written-for-p-a-comb-masked-selection-signed-windows)); P-384 is the same Swift on
six limbs ([§3.9](#39-p-384-in-swift)). Against Apple's libraries the gap is wide; against BoringSSL's assembly, P-256 is
behind and P-384 ahead:

| Row (M1 Max, p50, µs) | Bytes | BoringSSL | swift-crypto | CryptoKit | Security | Ratio |
|---|---:|---:|---:|---:|---:|---:|
| P-256 key generation | 12 | 11 | 148 | 349 | 2,740 | 1.09 |
| P-256 sign digest | 21 | 16 | 17 | 122 | 125 | 1.31 |
| P-256 ECDH | 49 | 39 | 40 | 118 | 118 | 1.26 |
| P-256 verify message | 50 | 42 | 43 | 112 | 115 | 1.19 |
| P-384 key generation | 248 | 351 | 2,607 | 966 | 5,356 | 0.71 |
| P-384 sign digest | 272 | 369 | 373 | 334 | 335 | 0.81 |
| P-384 ECDH | 245 | 343 | 344 | 317 | 325 | 0.77 |
| P-384 verify message | 251 | 366 | 366 | 326 | 322 | 0.78 |
| mallocs, P-256 ECDH | 0 | 0 | 3 | 2 | 14 | |
<!-- src: CryptoComparison baseline `cmp-final-optimized` (M1 Max, p50): the P-256 and P-384 rows and "Allocations: P-256 ECDH" -->

The private-key arithmetic is newer than that table's numbers. On an idle M3 Ultra it measures:

| Row (M3 Ultra, p50) | Bytes | BoringSSL | Bytes ÷ BoringSSL |
|---|---:|---:|---:|
| P-256 ECDH | 32 µs | 26 µs | 1.23 |
| P-256 sign digest | 13 µs | 11 µs | 1.18 |
| P-384 sign digest | 135 µs | 267 µs | 0.51 |

On P-384 signing CryptoKit is the closer competitor, at 232 µs (0.58).
<!-- src: CryptoComparison/RESULTS.md "2026-12-21: P-256 order and field products", "Against BoringSSL, quiet" -->

P-256's remaining gap is register allocation in the field and order products, which are Swift against BoringSSL's
assembly: ECDH retires 1.02 times BoringSSL's instructions and takes 1.23 times as long
([§3.8](#38-p-256-a-field-written-for-p-a-comb-masked-selection-signed-windows)).
<!-- src: CryptoComparison/RESULTS.md "2026-12-21: P-256 order and field products" -->


**Reference** (the same for `P384`, with 48-byte coordinates and SHA-384)

| Declaration | Kind | What it is |
|---|---|---|
| `P256`, `P384` | enum | namespaces for each curve's types |
| `PublicKey` | struct, `Sendable`, `Equatable` | a point on the curve, checked when made |
| `PublicKey.init(x963Representation:)` | initializer, `throws(BytesError)` | 04 ‖ x ‖ y (65 or 97 bytes) |
| `PublicKey.init(compressedRepresentation:)` | initializer, `throws(BytesError)` | 02 or 03 ‖ x (33 or 49 bytes) |
| `PublicKey.init(derRepresentation:)` | initializer, `throws(BytesError)` | SubjectPublicKeyInfo, either point form |
| `PublicKey.init(pemRepresentation:)` | initializer, `throws(BytesError)` | a "PUBLIC KEY" block |
| `x963Representation`, `x963Bytes` | properties | `[UInt8]`; `InlineArray<65, UInt8>` (`<97, …>`) |
| `derRepresentation`, `pemRepresentation` | properties | SubjectPublicKeyInfo DER; a "PUBLIC KEY" PEM block |
| `==` | operator | the same point (not constant time: public values) |
| `isValidSignature(_:for:)` | method | ECDSA over the message's SHA-256 (SHA-384) |
| `isValidSignature(_:digest:)` | method | over a digest of any hash, its leftmost bits used |
| `Signature` | struct, `Sendable`, `Equatable` | (r, s), both in [1, n − 1] |
| `Signature.init(derRepresentation:allowingZeroPadding:)` | initializer, `throws(BytesError)` | strict DER; trailing zeros only when allowed |
| `Signature.init(rawRepresentation:)` | initializer, `throws(BytesError)` | r ‖ s (64 or 96 bytes) |
| `rawRepresentation`, `rawBytes`, `derRepresentation` | properties | `[UInt8]`; `InlineArray<64, UInt8>` (`<96, …>`); DER |
| `==` | operator | the same r and s |
| `PrivateKey` | struct, `Sendable` | d in [1, n − 1] with its public key; not `Equatable` |
| `PrivateKey.init()` | initializer | a random key from the system's generator |
| `PrivateKey.init(rawRepresentation:)` | initializer, `throws(BytesError)` | d, big-endian (32 or 48 bytes) |
| `PrivateKey.init(x963Representation:)` | initializer, `throws(BytesError)` | 04 ‖ x ‖ y ‖ d, the point checked against d |
| `PrivateKey.init(derRepresentation:)` | initializer, `throws(BytesError)` | SEC 1's ECPrivateKey or PKCS #8 |
| `PrivateKey.init(pemRepresentation:)` | initializer, `throws(BytesError)` | "EC PRIVATE KEY" or "PRIVATE KEY" |
| `publicKey` | property | dG |
| `derRepresentation`, `pemRepresentation`, `rawRepresentation` | properties | SEC 1 DER; "EC PRIVATE KEY" PEM; d as `[UInt8]` |
| `withRawRepresentation(_:)` | method | d lent to a closure in a buffer cleared afterwards |
| `sharedSecret(with:)` | method | ECDH: x of d·Q, `InlineArray<32, UInt8>` (`<48, …>`) |
| `signature(for:)` | method | ECDSA of the message, hedged RFC 6979 nonce |
| `signature(for:additionalData:)` | method | RFC 6979 with the given additional data: deterministic |
| `signature(digest:hashedWith:additionalData:)` | method | over a digest made with hash `H`; the nonce's HMAC uses `H` |

### 2.6 RSA and RSA-PSS

**What it is.** RSA public keys and signature verification: PKCS #1 v1.5 and RSASSA-PSS (RFC 8017), moduli of 1,024 to
4,096 bits, public exponents odd, at least 3, and below 2⁶⁴. Verification handles only public values, so it runs in
variable time, and it allocates nothing. PKCS #1 v1.5 verification builds the encoding the signature should decrypt to
and compares it byte for byte, so no malformed variant of the padding can pass. A key that came as `id-RSASSA-PSS`
verifies PSS signatures only, with its own parameters. Signing and encryption are not implemented
([CRYPTO-FOUNDATIONS.md §7.2](CRYPTO-FOUNDATIONS.md#72-padding-pkcs-1-v15-and-pss)).
<!-- src: RSA.swift (header and RSA doc comment, PublicKey.isValidSignature(_:digest:digestAlgorithm:)); RSAPSS.swift -->

**Using it.**

```swift
let key = try RSA.PublicKey(derRepresentation: der.span.bytes)            // SubjectPublicKeyInfo or PKCS #1
guard key.isValidSignature(signature.span.bytes, for: message.span.bytes, digestAlgorithm: .sha256) else { … }

let parameters = RSA.PSSParameters(digestAlgorithm: .sha256)              // MGF1-SHA256, a 32-byte salt
guard key.isValidPSSSignature(pss.span.bytes, for: message.span.bytes, parameters: parameters) else { … }
```
<!-- src: RSA.swift doc comment, extended with PSS; co-a's probe (examples.swift bytesRSA: a 2,048-bit Security key and Security's PKCS #1 v1.5 and PSS signatures verify) -->

A precomputed digest verifies with `isValidSignature(_:digest:digestAlgorithm:)`, as Apple's `.xip` archives sign their
table of contents' SHA-1. `init(certificate:)` takes the key of an `X509Certificate`.

**Without it.**

```swift
import Security

let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
guard let key = SecKeyCreateWithData(Data(pkcs1DER) as CFData, attributes, nil) else { … }   // PKCS #1 RSAPublicKey
let valid = SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data(message) as CFData,
                                  Data(signature) as CFData, nil)
```
<!-- src: CryptoComparison/Sources/Contestants/PublicKeys.swift (RSAContest .security parseAndVerify); co-a's probe apple.swift securityRSA -->

**Why it's faster.** Making a key computes only −n⁻¹ mod 2⁶⁴; each verification enters Montgomery form by long division
instead of keeping R² mod n ([§3.11](#311-rsa-verification)). Parsing a key is therefore the cheapest of any library,
and verification itself keeps up with BoringSSL:

| Row (M1 Max, p50) | Bytes | BoringSSL | swift-crypto | Security | Ratio |
|---|---:|---:|---:|---:|---:|
| RSA-2048 public key parse | 0.124 µs | 0.301 µs | 2.37 µs | 6.84 µs | 0.41 |
| mallocs, parse and verify | 0 | 27 | 48 | 26 | |

Verification ties BoringSSL's assembly on an idle M3 Ultra:

| Row (M3 Ultra, p50) | Bytes | BoringSSL | Bytes ÷ BoringSSL |
|---|---:|---:|---:|
| RSA-2048 verify, PKCS #1 v1.5, SHA-256 | 8.888 µs | 9.175 µs | 0.97 |
| RSA-2048 verify, PSS, SHA-256 | 9.224 µs | 9.503 µs | 0.97 |
| RSA-4096 verify, PKCS #1 v1.5, SHA-256 | 33 µs | 34 µs | 0.97 |
| RSA-4096 verify, PSS, SHA-256 | 35 µs | 34 µs | 1.03 |
<!-- src: CryptoComparison/RESULTS.md "2026-12-21: RSA Montgomery products", "Against BoringSSL, quiet" -->
<!-- src: CryptoComparison baseline `cmp-final-optimized` (M1 Max, p50): rows "RSA-2048 public key parse", "RSA-2048 parse and verify PKCS #1 v1.5 SHA-256", "RSA-2048 verify PKCS #1 v1.5 SHA-256", "RSA-2048 verify PSS SHA-256", "Allocations: RSA-2048 parse and verify …" -->

Security is 14 to 15 times slower than Bytes at verification. The work is the Montgomery product loop, written in Swift
in blocks of four limbs ([§3.11](#311-rsa-verification)).
<!-- src: CryptoComparison/RESULTS.md "2026-12-21: RSA Montgomery products" -->


**Reference**

| Declaration | Kind | What it is |
|---|---|---|
| `RSA` | enum | namespace |
| `RSA.DigestAlgorithm` | enum, `Sendable`, `Hashable`, `CaseIterable` | `.sha1`, `.sha224`, `.sha256`, `.sha384`, `.sha512` |
| `DigestAlgorithm.digestByteCount` | property | 20, 28, 32, 48, 64 |
| `DigestAlgorithm.init?(signatureAlgorithm:)` | initializer | from an X.509 `sha…WithRSAEncryption` identifier |
| `RSA.PublicKey` | struct, `Sendable`, `Equatable` | (n, e); an `id-RSASSA-PSS` key isn't equal to the same n and e as `rsaEncryption` |

| `init(derRepresentation:)` | initializer, `throws(BytesError)` | SubjectPublicKeyInfo (`rsaEncryption` or `id-RSASSA-PSS`) or PKCS #1 |
| `init(pemRepresentation:)` | initializer, `throws(BytesError)` | "PUBLIC KEY" or "RSA PUBLIC KEY" |
| `init(certificate:)` | initializer, `throws(BytesError)` | a certificate's RSA key |
| `derRepresentation`, `pemRepresentation` | properties | SubjectPublicKeyInfo DER; PEM |
| `==` | operator | same n, e, and PSS restriction |
| `isValidSignature(_:digest:digestAlgorithm:)` | method | PKCS #1 v1.5 over a digest |
| `isValidSignature(_:for:digestAlgorithm:)` | method | PKCS #1 v1.5 over a message |
| `isValidPSSSignature(_:digest:parameters:)` | method | RSASSA-PSS over a digest |
| `isValidPSSSignature(_:for:parameters:)` | method | RSASSA-PSS over a message |
| `RSA.PSSParameters` | struct, `Sendable`, `Hashable` | the hash, MGF1's hash, the salt length; the trailer is always `0xBC` |
| `digestAlgorithm`, `maskDigestAlgorithm`, `saltByteCount` | properties | the three parameters |
| `PSSParameters.init(digestAlgorithm:maskDigestAlgorithm:saltByteCount:)` | initializer | MGF1 over the same hash and a digest-long salt unless given |
| `PSSParameters.init(der:)` | initializer, `throws(BytesError)` | RSASSA-PSS-params' contents, defaults accepted written out |

### 2.7 HPKE

**What it is.** Hybrid public-key encryption (RFC 9180) in base mode with DHKEM(P-256, HKDF-SHA256) and HKDF-SHA256: a
sender derives a key from an ephemeral key agreement with the recipient's public key and seals messages with an AEAD,
`HPKE.AEAD` being AES-128-GCM, AES-256-GCM, or ChaCha20-Poly1305 ([CRYPTO-FOUNDATIONS.md §7.4](CRYPTO-FOUNDATIONS.md#74-hpke-rfc-9180-base-mode)).
A context seals or opens a sequence of messages, each with the next nonce, so messages open in the order they were
sealed, and the contexts are `~Copyable`: two copies would use the same nonces. Apple's firmware archives (`.dmg.aea`)
wrap their keys this way.
<!-- src: HPKE.swift (header and HPKE doc comment, Recipient and Sender doc comments) -->

**Using it.**

```swift
var sender = HPKE.Sender(recipientKey: recipientKey, aead: .aes256GCM, info: info.span.bytes)
let sealed = sender.seal(plaintext.span.bytes, authenticating: aad.span.bytes)   // ciphertext ‖ tag
let enc = sender.encapsulatedKey                                                 // 65 bytes, to send too

var recipient = try HPKE.Recipient(privateKey: privateKey, aead: .aes256GCM, info: info.span.bytes,
                                   encapsulatedKey: enc.span.bytes)
let opened = try recipient.open(sealed.span.bytes, authenticating: aad.span.bytes)
```
<!-- src: HPKE.swift doc comment, extended to compile; co-a's probe (examples.swift bytesHPKESeal/bytesHPKEOpen: Bytes seals and CryptoKit opens, and the reverse) -->

These two forms allocate their result arrays; the in-place forms, `seal(_:authenticating:)` on a `MutableRawSpan`
(returning the tag) and `open(_:authenticating:tag:)`, allocate nothing after the private key is parsed.
`encapsulatedKey` makes a new array on each read. `HPKE.deriveKey(from:)` is DHKEM's deterministic key derivation.
<!-- src: HPKE.swift (header "Nothing allocates after the private key is parsed"; Sender.encapsulatedKey; deriveKey(from:)) -->

**Without it.**

```swift
import CryptoKit

var sender = try HPKE.Sender(recipientKey: recipientKey, ciphersuite: .P256_SHA256_AES_GCM_256, info: Data(info))
let sealed = try sender.seal(plaintext, authenticating: aad)
var recipient = try HPKE.Recipient(privateKey: privateKey, ciphersuite: .P256_SHA256_AES_GCM_256, info: Data(info),
                                   encapsulatedKey: sender.encapsulatedKey)
let opened = try recipient.open(sealed, authenticating: aad)
```
<!-- src: CryptoComparison/Sources/Contestants/PublicKeys.swift (HPKEContest .cryptoKit); co-a's probe apple.swift kitHPKESeal/kitHPKEOpen -->

**Why it's faster.** HPKE is one ECDH, a few HKDF calls, and one AEAD call, so it inherits P-256's speed and
allocates nothing:

| HPKE P-256, AES-256-GCM, 32 B (M1 Max, p50) | Bytes | BoringSSL | swift-crypto | CryptoKit | Ratio |
|---|---:|---:|---:|---:|---:|
| seal (setup included) | 65 µs | 56 µs | 135 µs | 487 µs | 1.16 |
| open (setup included) | 53 µs | 44 µs | 65 µs | 136 µs | 1.20 |
| mallocs, seal / open | 0 / 0 | 53 / 43 | 138 / 137 | 151 / 151 | |
<!-- src: CryptoComparison baseline `cmp-final-optimized` (M1 Max, p50): rows "HPKE P-256 AES-256-GCM seal/open 32 B" and their "Allocations:" rows -->

On the M3 Ultra, opening took 53 µs against CryptoKit's 97.
<!-- src: BytesCompression baseline `m3-final` (M3 Ultra, p50): row "HPKE open P-256 AES-256-GCM 32 B": Bytes / CryptoKit -->

**Reference**

| Declaration | Kind | What it is |
|---|---|---|
| `HPKE` | enum | namespace |
| `HPKE.AEAD` | enum, `UInt16`, `Sendable`, `CaseIterable` | `.aes128GCM` (0x0001), `.aes256GCM` (0x0002), `.chaCha20Poly1305` (0x0003) |
| `HPKE.deriveKey(from:)` | static method, `throws(BytesError)` | DHKEM's DeriveKeyPair: a `P256.PrivateKey` from keying material |
| `HPKE.Recipient` | struct, `~Copyable`, `Sendable` | the receiving context |
| `Recipient.aead` | let | the AEAD |
| `Recipient.init(privateKey:aead:info:encapsulatedKey:)` | initializer, `throws(BytesError)` | SetupBaseR; `enc` is 65 bytes, uncompressed |
| `Recipient.open(_:authenticating:tag:)` | mutating method, `throws(BytesError)` | the next message, in place |
| `Recipient.open(_:authenticating:)` | mutating method, `throws(BytesError)` | ciphertext ‖ tag to a new `[UInt8]` |

| `HPKE.Sender` | struct, `~Copyable`, `Sendable` | the sending context, with a random ephemeral key |
| `Sender.aead` | let | the AEAD |
| `Sender.encapsulatedKey` | property | enc, a new `[UInt8]` each read |
| `Sender.init(recipientKey:aead:info:)` | initializer | SetupBaseS |
| `Sender.seal(_:authenticating:)` (`inout MutableRawSpan`) | mutating method | the next message in place, returns the tag |
| `Sender.seal(_:authenticating:)` (`RawSpan`) | mutating method | ciphertext ‖ tag as a new `[UInt8]` |


### 2.8 TLS 1.3

**What it is.** TLS 1.3's record layer (RFC 8446) as two pipeline stages, checked byte for byte against RFC 8448's
traces by the tests. `TLSRecordSealer` turns application data into records and `TLSRecordOpener` turns records back;
both are `ResettableByteTransform`s ([OPTIMIZATION.md §10](OPTIMIZATION.md#10-pipelines-bytetransform-pipeline-and-why-composition-costs-nothing)),
so they update keys before the suite's record limit and handle alerts as they stream. The handshake is the
application's. The module's key schedule is mostly internal: publicly, a `TLSTrafficKeys` comes from a 32-byte
ChaCha20-Poly1305 traffic secret your handshake derived, or from `TLSKeySchedule.applicationKeys(sharedSecret:suite:)`,
which takes every transcript hash as empty and so serves tests and benchmarks, not real connections
([CRYPTO-FOUNDATIONS.md §7.6](CRYPTO-FOUNDATIONS.md#76-tls-13-the-key-schedule-and-the-record-layer)).
<!-- src: TLS.swift (TLSTrafficKeys.init(trafficSecret:), TLSKeySchedule doc comment and applicationKeys); TLSRecord.swift -->

**Using it.**

```swift
let keys = TLSKeySchedule.applicationKeys(sharedSecret: secret.span.bytes, suite: .aes128GCMSHA256)
var sealer = TLSRecordSealer(keys: keys.client)
sealer.sealingLanes = ParallelCiphers.defaultLanes          // full records sealed on several cores
var opener = TLSRecordOpener(keys: keys.client)             // the peer's side

// `records` and `plaintext` are OutputRawSpans over buffers you own.
_ = try sealer.transform(message.span.bytes, into: &records, flush: .finish)
_ = try opener.transform(records.bytes, into: &plaintext, flush: .none)
```
<!-- src: TLS.swift applicationKeys; TLSRecord.swift TLSRecordSealer/TLSRecordOpener public members -->


**Without it.** CryptoKit has HKDF and AES-GCM but no TLS: HKDF-Expand-Label and the record's framing and nonce are
written by hand. For a SHA-256 suite, sealing one application-data record is:

```swift
import CryptoKit

/// HKDF-Expand-Label (RFC 8446, 7.1) for a SHA-256 suite.
func expandLabel(_ secret: SymmetricKey, _ label: String, context: Data = Data(), length: Int) -> SymmetricKey {
    let fullLabel = Array("tls13 \(label)".utf8)
    var info = Data([UInt8(length >> 8), UInt8(length & 0xFF), UInt8(fullLabel.count)])
    info.append(contentsOf: fullLabel)
    info.append(UInt8(context.count))
    info.append(context)
    return HKDF<SHA256>.expand(pseudoRandomKey: secret, info: info, outputByteCount: length)
}

/// One application-data record (RFC 8446, 5.2): content and type sealed with nonce = IV ⊕ sequence, the header as AAD.
func sealRecord(_ content: [UInt8], trafficSecret: SymmetricKey, sequence: UInt64) throws -> Data {
    let key = expandLabel(trafficSecret, "key", length: 16)
    var nonce = expandLabel(trafficSecret, "iv", length: 12).withUnsafeBytes { Array($0) }
    for index in 0..<8 {
        nonce[4 + index] ^= UInt8(truncatingIfNeeded: sequence >> (56 - 8 * UInt64(index)))
    }
    let inner = Data(content + [23])                       // content, then its type
    let length = inner.count + 16
    let header = Data([23, 0x03, 0x03, UInt8(length >> 8), UInt8(length & 0xFF)])
    let box = try AES.GCM.seal(inner, using: key, nonce: AES.GCM.Nonce(data: nonce), authenticating: header)
    return header + box.ciphertext + box.tag
}
```
<!-- src: co-a's probe apple.swift (expandLabel, sealRecord), compiled with Swift 6.4.4 and checked: its record equals TLSRecordProtection's for the same traffic secret, byte for byte -->

That is one record (a `TLSRecordSealer` with the same traffic secret writes the same bytes). The key and IV are expanded again per call here (cache them per direction), and the opener, padding,
KeyUpdate, the record limit, and alerts are still to write. The other route is Network.framework, which runs the whole
connection, handshake included.

**Why it's faster.** Each record is sealed in place with the keys expanded once per traffic secret, the HMAC keyed once
for both, and the sealer can seal full records on several cores, each straight into its place in the output
([§6.6](#66-tls-records-and-scrypt)). Sealing 4 MiB of records on the M3 Ultra:

| TLS seal, 4 MiB per call (M3 Ultra, p50) | 1 lane | 4 lanes | 8 lanes |
|---|---:|---:|---:|
| AES-128-GCM | 653 µs (6.4 GB/s) | 201 µs (20.8 GB/s) | 117 µs (35.9 GB/s) |
| ChaCha20-Poly1305 | 1,832 µs (2.3 GB/s) | 537 µs (7.8 GB/s) | 288 µs (14.6 GB/s) |
<!-- src: BytesCompression baseline `m3-final` (M3 Ultra, p50): rows "TLS seal 4 MB AES-128-GCM (1 / 4 / 8 lanes): Bytes", "TLS seal 4 MB ChaCha20-Poly1305 (1 / 4 / 8 lanes): Bytes"; GB/s is arithmetic: 4,194,304 bytes ÷ the time (AES-128-GCM from the exact times OPTIMIZATION.md's source comment quotes, 652,799 / 201,471 / 116,799 ns; ChaCha20-Poly1305 from bench-table's µs) -->

There is no competitor row: no other library in the comparison has a TLS 1.3 record API.
<!-- src: CryptoComparison/MATRIX.md "Not compared (no competitor's API): TLS 1.3's key schedule and record protection" -->

**Reference**

| Declaration | Kind | What it is |
|---|---|---|
| `TLSCipherSuite` | enum, `UInt16`, `Sendable`, `CaseIterable` | `.aes128GCMSHA256` (0x1301), `.aes256GCMSHA384` (0x1302), `.chaCha20Poly1305SHA256` (0x1303) |
| `TLSTrafficKeys` | struct, `Sendable` | one direction's AEAD key and IV |
| `TLSTrafficKeys.init(trafficSecret:)` | initializer | from a 32-byte ChaCha20-Poly1305 traffic secret |
| `TLSKeySchedule` | struct, `Sendable` | RFC 8446's key schedule |
| `TLSKeySchedule.applicationKeys(sharedSecret:suite:)` | static method | both directions' keys with empty transcripts, for tests and benchmarks |
| `TLSRecordProtection` | struct, `Sendable` | one direction's AEAD, IV, and sequence |
| `TLSRecordProtection.sequence` | property | the next record's sequence number |
| `TLSRecordSealer` | struct, `~Copyable`, `ResettableByteTransform` | application data to records |
| `TLSRecordSealer.init(keys:)`, `sealingLanes`, `recordProtection` | initializer, properties | the stage; cores for full records; the protection's state |
| `TLSRecordSealer.reset()`, `transform(_:into:flush:)` | methods | the stage's conformance, throwing `BytesError` |
| `TLSRecordOpener` | struct, `~Copyable`, `ResettableByteTransform` | records to application data |
| `TLSRecordOpener.init(keys:)` | initializer | from the peer's keys |
| `TLSRecordOpener.maximumUnitByteCount`, `minimumOutputCapacity` | static vars | 16,645 and 16,624 bytes: a whole record, and its body |
| `TLSRecordOpener.reset()`, `reset(sequence:)`, `transform(_:into:flush:)` | methods | the conformance; a sequence set for a replay |

<!-- src: TLS.swift and TLSRecord.swift public declarations at 903ac2a; 16,645 = 5 + 2¹⁴ + 256 and 16,624 = 2¹⁴ + 256 − 16 (TLSRecord.headerSize, maximumEncrypted, tagSize) -->

### 2.9 Encodings and certificates

**What it is.** `X509Certificate` parses one certificate (RFC 5280) in place: every field is a view of the DER it came
from, found in one pass that allocates nothing, under strict DER rules (shortest lengths and integers, no trailing bytes
anywhere, RFC 5280's time forms, no duplicate extension). It is `~Escapable`, borrowing the DER, so a stored certificate
is stored as its bytes and parsed again. `isSigned(by:)` checks one signature with the issuer's key: RSA PKCS #1 v1.5,
RSASSA-PSS with SHA-256, -384, or -512, or ECDSA with P-256 or P-384. It does not validate a chain: names, validity,
constraints, and trust are the caller's ([CRYPTO-FOUNDATIONS.md §7.5](CRYPTO-FOUNDATIONS.md#75-der-pem-and-x509)).
Object identifiers, times, and PEM are public with it; the DER reader is internal.
<!-- src: X509Certificate.swift; ASN1DER.swift; DER.swift -->

**Using it.**

```swift
for der in try X509Certificate.decodePEM(pemText) {                  // [[UInt8]]: each block's DER
    let certificate = try X509Certificate(derEncoded: der.span.bytes) // a view of `der`
    print(certificate.subject.commonName ?? "?", certificate.notAfter)
    if certificate.isSigned(by: certificate) { … }                   // self-signed
}
```
<!-- src: X509Certificate.swift doc comment, extended with isSigned(by:); co-a's probe (examples.swift bytesCertificates: /etc/ssl/cert.pem's 123 roots parsed, each checked against itself) -->

**Without it.**

```swift
import Security

guard let certificate = SecCertificateCreateWithData(nil, Data(der) as CFData) else { … }
let summary = SecCertificateCopySubjectSummary(certificate) as String?
let key = SecCertificateCopyKey(certificate)
```
<!-- src: CryptoComparison/Sources/Contestants/PublicKeys.swift (X509Contest .security); co-a's probe apple.swift securityCertificate -->

Security parses into a `SecCertificate` and hands out its parts as Core Foundation objects; checking a chain goes
through its trust evaluation, which Bytes doesn't replace.

**Why it's faster.** No copies and no objects: parsing a certificate is a pass of offset checks.

| Row (M1 Max, p50) | Bytes | Security | BoringSSL | Ratio |
|---|---:|---:|---:|---:|
| X.509 parse, Apple Root CA G3 (P-384) | 0.502 µs | 2.03 µs | 12 µs | 0.25 |
| X.509 parse, ACCVRAIZ1 (RSA-4096) | 0.703 µs | 5.90 µs | 13 µs | 0.12 |
| parse and check the self-signature, G3 | 252 µs | | 378 µs | 0.67 |
| parse and check the self-signature, ACCVRAIZ1 | 58 µs | | 65 µs | 0.89 |
| mallocs, parse G3 / ACCVRAIZ1 | 0 / 0 | 10 / 33 | 178 / 208 | |
<!-- src: CryptoComparison baseline `cmp-final-optimized` (M1 Max, p50): rows "X.509 parse G3 (P-384)", "X.509 parse ACCVRAIZ1 (RSA-4096)", "X.509 parse and check self-signature …", and their "Allocations:" rows -->

PEM is the one parsing row that allocates, since `PEM.decodeAll` returns `[[UInt8]]`: a P-256 public key from PEM took
0.496 µs and 3 mallocs against CryptoKit's 5.56 µs and 27.
<!-- src: same baseline, rows "P-256 public key PEM parse" and "Allocations: P-256 public key PEM parse" (Bytes 3, CryptoKit 27); DER.swift PEM.decodeAll's return type -->

The DER forms allocate nothing: a P-256 public key from DER took 0.167 µs against BoringSSL's 0.438.
<!-- src: same baseline, row "P-256 public key DER parse" (Bytes 0.167, BoringSSL 0.438, ratio 0.38; Bytes 0 mallocs, BoringSSL 4) -->

On the M3 Ultra, parsing G3 took 8,135 instructions and 0.371 µs against Security's 36,000 and 1.56 µs.
<!-- src: BytesCompression baseline `m3-final` (M3 Ultra, p50): rows "X.509 parse G3 (x1000): Bytes / Security", instructions and time -->

**Reference: certificates**

| Declaration | Kind | What it is |
|---|---|---|
| `X509Certificate` | struct, `~Escapable` | a certificate parsed in place |
| `der` | let | the certificate's DER, exactly |
| `init(derEncoded:)` | initializer, `throws(BytesError)` | parses one certificate and nothing after it |
| `version` | property | 1, 2, or 3 |
| `init(locating:)` | initializer, `throws(LocatedBytesError)` | the same parse, the error saying where |
| `signatureAlgorithm` | property | the signature algorithm's identifier |
| `issuer`, `subject` | properties | `X509Name`s |
| `notBefore`, `notAfter` | properties | `X509Time`s |
| `subjectPublicKeyInfo`, `publicKeyAlgorithm`, `namedCurve`, `publicKey` | properties | the key's DER, algorithm, curve, and bytes |
| `basicConstraints`, `keyUsage`, `extendedKeyUsage` | properties | the parsed extensions, or nil |
| `extensions`, `extension(_:)` | property, method | every extension; one by identifier |

| `decodePEM(_:)` (`RawSpan`, `String`) | static methods, `throws(BytesError)` | each "CERTIFICATE" block's DER, as `[[UInt8]]` |
| `isSigned(by:)` | method | this certificate's signature checked with the issuer's key |
| `X509BasicConstraints` | struct, `Hashable`, `Sendable` | `isCertificateAuthority`, `pathLengthConstraint` |
| `X509KeyUsage` | struct, `OptionSet` | `rawValue`, `init(rawValue:)`, `.digitalSignature`, `.keyCertSign` |
| `X509Extension` | struct, `~Escapable` | `identifier`, `isCritical`, `value` |
| `X509Extensions` | struct, `~Escapable` | `next()` |
| `X509ObjectIdentifiers` | struct, `~Escapable` | `next()`, `contains(_:)` |
| `X509Name` | struct, `~Escapable` | `der`, `attributes`, `first(_:)`, `commonName` |
| `X509NameAttribute` | struct, `~Escapable` | `type`, `value`, `string` |
| `X509NameAttributes` | struct, `~Escapable` | `next()` |
| `X509Time` | struct, `Hashable`, `Comparable`, `Sendable` | `year`, `month`, `day`, `hour`, `minute`, `second`; `secondsSince1970`; `<`; `description` (ISO 8601) |

**Reference: identifiers and PEM**

| Declaration | Kind | What it is |
|---|---|---|
| `ASN1ObjectIdentifier` | struct, `Hashable`, `Sendable` | an identifier held inline: `maximumByteCount` (63), `init(contents:)`, `init(_:)` from dotted text, `contents`, `matches(_:)`, `==`, `description`, and constants such as `.ecPublicKey`, `.rsaEncryption`, `.prime256v1`, `.commonName` |
| `PEM` | enum | RFC 7468, strict |
| `PEM.decodeAll(_:label:)` (`RawSpan`, `String`) | static methods, `throws(BytesError)` | every block with the label, decoded |
| `PEM.decode(_:label:)` | static method, `throws(BytesError)` | the first such block |
| `PEM.encode(_:label:)` | static method | DER to PEM text in 64-character lines |
<!-- src: ASN1DER.swift, DER.swift public declarations -->


### 2.10 Secrets

**What it is.** `SecretBytes` holds a secret on the heap and clears it before its memory is freed: for the rare secret
something keeps for a long time, such as the private key an archive holds while it's open. It is an immutable
`final class`: copies share the storage, and the last one to go clears it with `memset_s` in `deinit`.
`secureZero(_:)` clears an array the same way. Short-lived secrets (cipher states, TLS's traffic secrets, HPKE's
contexts) stay inline in their values instead: putting them in `SecretBytes` would allocate per message.
<!-- src: Secrets.swift (SecretBytes doc comment, deinit, secureZero) -->

**Using it.**

```swift
let kept = privateKey.withRawRepresentation { SecretBytes(copying: $0) }   // the scalar never in a loose array
kept.withBytes { scalar in … }                                             // lent for the call only
```
<!-- src: Secrets.swift doc comment; NISTCurves.swift withRawRepresentation; co-a's probe (examples.swift bytesSecret) -->

`init(clearing:)` takes an array, copies it, and clears the array's storage. A secret read as text (PEM) leaves that
`String` to the allocator: strings can't be cleared.

**Why not `~Copyable`.** A non-copyable secret makes everything that holds it non-copyable: an archive's key enum, its
credentials, and the app's state would all have changed, pattern matches turning into consuming switches, for one
wiped key. A class wipes the same bytes once, when the last reference goes. Where something hot or allocation-free
holds a secret, keep it inline and clear what lives long ([§4.6](#46-wiping-secrets)).
<!-- src: LESSONS.md "A `~Copyable` secret spreads to whatever holds it" -->

**Without it.** A `Data` or `[UInt8]` holding a key is freed with the key still in it, and a loop that zeroes it just
before it goes is a dead store the optimizer may delete. `memset_s` (C11 K.3.7.4.1) and `explicit_bzero` exist so that
the store stays; `secureZero` is the module's one place that calls them.
<!-- src: Secrets.swift secureZero doc comment; LESSONS.md "Clear with `memset_s`/`explicit_bzero`, not a store" -->

**Reference**

| Declaration | Kind | What it is |
|---|---|---|
| `SecretBytes` | final class, `@unchecked Sendable` | a heap copy of a secret, cleared when freed |
| `SecretBytes.init(copying:)` | initializer | copies a `RawSpan` |
| `SecretBytes.init(clearing:)` | convenience initializer | copies an array, then clears and empties it |
| `SecretBytes.byteCount` | property | the secret's length |
| `SecretBytes.withBytes(_:)` | method | lends the bytes to a closure |
| `secureZero(_:)` | function | clears an array's bytes, or a `MutableRawSpan`'s, with a store the optimizer keeps |
| `PasswordEncoding.utf16Units(_:maximumUnitCount:)`, `utf16LittleEndian(_:maximumUnitCount:)` | static methods | a password as archive key derivations take it (7-Zip's 7zAES, RAR 2.9 to 4.x): UTF-16 code units or their little-endian bytes, a surrogate pair the limit would cut dropped whole |
| `KeyDerivationCache<ID, Keys>` | final class, `Sendable` | derived keys kept by ID, at most `capacity` (8 by default), the oldest ready one dropped first |
| `KeyDerivationCache.keys(for:derive:)` | method | the first caller for an ID derives (outside the lock); later callers for it wait and look the key up again; different IDs derive in parallel |
| `KeyDerivationCache.derivationCount` | property | how many derivations have run |

**Keys kept for many files.** An archive's files or folders usually share a salt, and the derivations are slow by
design (7-Zip's 2^19 SHA-256 rounds, RAR5's PBKDF2). `KeyDerivationCache` derives each key once: when 8 workers start together and each derives a RAR5 key for itself, they take 4.66 s of CPU, against 0.53 s for one derivation. The `wipe` closure given at `init` clears dropped
keys and those left when the cache goes, in place: slots are reused rather than shifted, and waiters keep no second copy,
because a removal from an array leaves a value's bytes in the buffer's tail and a bound copy of an array key would be
cleared while the original freed uncleared. Native7z and NativeRar use it.
<!-- src: KeyDerivationCache.swift doc comment and `keys(for:derive:)`; LESSONS.md "Four small fixes, and the tests that had to fail first (2026-12-13)" ("Wiping a cached key in place …"); Native7z/Sources/Native7z/AES.swift and NativeRar/Sources/NativeRar/Encryption.swift (the users) -->

### 2.11 Multi-core entry points

AES-CTR and both AEADs split long messages across cores: each lane encrypts its chunk with the counter advanced to the
chunk's start and authenticates it from a zero state, and the partial MACs are combined in order
([§6](#6-multi-core-parallelciphers-tls-lanes-scrypt-lanes)). The result is the same ciphertext and tag as the serial
call: 4 MiB sealed both ways compare equal.

```swift
let tag = aead.seal(&bytes, nonce: nonce.span.bytes, authenticating: header.span.bytes, lanes: ParallelCiphers.defaultLanes)
```
<!-- src: ParallelCiphers.swift (header, AESGCM.seal(…lanes:)); co-a's probe (examples.swift bytesSealLanes equals bytesSealGCM for 4 MiB) -->

A message splits only when it fills at least two chunks of 64 KiB; shorter ones run on the caller's thread. `lanes` is
clamped to 32, and `ParallelCiphers.defaultLanes` is the performance cores (`hw.perflevel0.logicalcpu`), or every core
where the system doesn't say. The calls block their thread until every lane is done (`DispatchQueue.concurrentPerform`):
from Swift concurrency, run them on a dedicated thread or offload them. Dispatch's threads may allocate and make system
calls, and the comparison has no allocation rows for the threaded calls. On the M1 Max's eight performance cores,
AES-128-GCM sealed 1 MB in 79 µs against 177 serially, and 16 MB in 421 µs. Eight lanes don't scale linearly at 1 MB:
AES-128-CTR took 61 µs on eight against 88 serially, where an eighth would be 11, so tens of microseconds a call don't
scale (arithmetic on the two rows). The 64 KiB minimum comes from an estimate of the wake-up cost; we have not tuned it
by measurement.
<!-- src: ParallelCiphers.swift (parallelChunks, ParallelCiphers, minimumChunk's doc comment, header); CryptoComparison baseline `cmp-final-optimized` (M1 Max, p50): rows "AES-128-GCM seal 1 MB 8 lanes" (79), "AES-128-GCM seal 1 MB" (177), "AES-128-GCM seal 16 MB 8 lanes" (421), "AES-128-CTR 1 MB 8 lanes" (61), "AES-128-CTR 1 MB" (88) -->

**Reference**

| Declaration | Kind | What it is |
|---|---|---|
| `ParallelCiphers` | enum | the parallel forms' namespace |
| `ParallelCiphers.defaultLanes` | static var | the performance cores |
| `AES.counterMode(_:counter:lanes:)` | method | the counter left as the serial form leaves it |
| `AESGCM.seal(…, lanes:)`, `open(…, lanes:)` | methods | [§2.1](#21-aeads-aesgcm-and-chacha20poly1305) |
| `ChaCha20Poly1305.seal(…, lanes:)`, `open(…, lanes:)` | methods | [§2.1](#21-aeads-aesgcm-and-chacha20poly1305) |
| `TLSRecordSealer.sealingLanes` | property | full records sealed in parallel ([§2.8](#28-tls-13)) |
| `Scrypt.deriveKey(…, lanes:, …)` | parameter | p's blocks on separate threads ([§2.4](#24-key-derivation)) |

### 2.12 Summary table

**The allocation rule** ([§5.2](#52-where-the-zeros-come-from)): the span, `InlineArray`, and `…Bytes` forms don't
allocate; the forms that return `[UInt8]`, `[[UInt8]]`, or `String` do (`finalize()` of `HMAC`, the
`…Representation` properties, `encapsulatedKey`, HPKE's array `seal` and `open`, `PEM` and `decodePEM`, and the
scrypt form without scratch, which allocates its one buffer).

Figures are M1 Max, p50, unless marked M3 Ultra; "allocations" are mallocs per call, Bytes against the replacement in
the second column:

| API | Replaces | Allocations | Best effect | Where it loses |
|---|---|---|---|---|
| `AESGCM`, `ChaCha20Poly1305` | CryptoKit `AES.GCM`, `ChaChaPoly` | 0 against 26–27 | 64-byte AES-GCM seal 82 ns against CryptoKit's 2,200 | BoringSSL: AES-GCM seal at short sizes (1.32–1.46; ahead or level from 16 KB on the M3 Ultra, 0.82–0.98), ChaCha20-Poly1305 seal from 16 to 1,373 B (1.18–1.32) |
| `AES.counterMode` | CommonCrypto CTR cryptor | 0 against 2 | 1 KB: 99 ns against 284, level with BoringSSL | 1 MB: CommonCrypto 78 µs against 88 |
| `SHA256`, `HMAC` | CryptoKit `SHA256`, `HMAC` | 0 against 8 (HMAC, 64 B) | HMAC-SHA256 64 B 148 ns against 1,637 | SHA-1/224/256 at 1 MB, 1.07–1.13 |
| `HKDF`, `PBKDF2` | CryptoKit `HKDF`, CommonCrypto PBKDF2 | 0 against 22 (HKDF) | HKDF 0.65 of BoringSSL; PBKDF2 69 µs against CommonCrypto's 190 | none measured |
| `Scrypt` | BoringSSL `EVP_PBE_scrypt` (no Apple API) | 0 against 1 | 24 ms against 31 | none measured |
| `P256` | CryptoKit `P256.Signing`/`KeyAgreement`, Security | 0 against 2 (CryptoKit) and 14 (Security), ECDH | ECDH 49 µs against CryptoKit's 118 | BoringSSL (ECDH 1.23, signing 1.18 on the M3 Ultra) |
| `P384` | the same | 0 against 2 and 14, ECDH | ahead of every library: signing 0.58 of CryptoKit's time (M3 Ultra) | none measured |
| `RSA.PublicKey` | Security `SecKey` | 0 against 26 (parse and verify) | key parse 0.124 µs against 6.84 | BoringSSL: a tie at verification, 0.97–1.03 (M3 Ultra) |
| `HPKE` | CryptoKit `HPKE` | 0 against 151 | open 53 µs against 136 | BoringSSL 1.16 / 1.20 |
| `TLSKeySchedule`, `TLSRecord…` | HKDF-Expand-Label and `AES.GCM` by hand | (no competitor row) | records on 8 lanes ([§2.8](#28-tls-13), M3 Ultra) | |
| `X509Certificate` | Security `SecCertificate` | 0 against 10–33 | parse 0.12–0.25 of Security's time | none measured |
| `SecretBytes`, `secureZero` | a `Data` left to the allocator | one allocation, by design | the store the optimizer keeps | |
<!-- src: CryptoComparison/RESULTS.md 2026-12-21 quiet tables; baselines `cmp-final-optimized`, (short AES rows) `cmp-round2-optimized`, and (the ChaCha20-Poly1305 range) `cmp-round2-chacha` (M1 Max, p50), the rows quoted in §2.1–§2.9 with their "Allocations:" rows (scrypt: BoringSSL 1); CryptoComparison/RESULTS.md "the final run" (Ahead and Behind) and "2026-11-29: round 2" -->

## 3. Techniques, primitive by primitive

Section 2 showed what each API does. This section shows how the code behind it is fast, one primitive at a time, in the
shape the companion documents use: **the problem**, **why the CPU or the compiler behaves so**, **the technique**, **a
real example** from the sources and the machine code, **the measured effect**, and **when not to use it**. Two
subsections, P-384 (§3.9) and parsing (§3.13), are results rather than techniques and say so.

The general techniques are in [OPTIMIZATION.md Part II](OPTIMIZATION.md#1-keep-hot-state-in-registers): hot state in
registers (§1), checks the compiler cannot remove (§2), vectorization (§3), instructions Swift cannot name
([§4](OPTIMIZATION.md#4-write-simd-by-hand-and-reach-instructions-swift-cannot-name)), inlining and specialization
([§5](OPTIMIZATION.md#5-inlining-and-specialization)), and independent chains
([§7](OPTIMIZATION.md#independent-chains-chacha20-and-poly1305)). This section links to them and adds what is specific
to cryptography. The arithmetic and the instructions themselves are in
[CRYPTO-FOUNDATIONS.md](CRYPTO-FOUNDATIONS.md): AES and counter mode in §3, GHASH and Poly1305 in §4, the hashes in §5,
the instructions' latencies in §8. The vocabulary of chains, latency, and throughput is
[FOUNDATIONS.md §1.2](FOUNDATIONS.md#12-latency-throughput-and-dependency-chains).

**Listings.** Assembly in this section comes from release builds of BytesCrypto (Xcode 27.3, Swift 6.4.4, the default
traits), disassembled with `xcrun objdump -d --no-show-raw-insn --symbolize-operands`, or from a small probe compiled for
the purpose. Addresses are the object's. Nothing is typed from memory.

**Machines.** Each number names its machine, the M1 Max or the M3 Ultra, and no table mixes the two.


| § | Technique | The problem it answers |
|---|---|---|
| [3.1](#31-aes-counter-mode-twelve-chains-in-flight) | Twelve AES blocks in flight, one straight-line loop per key size and counter layout; the tail in one pass | Eight 3-cycle round chains leave the AES units waiting; a short tail ran one block at a time |
| [3.2](#32-aes-gcm-stitching-aggregated-ghash-and-the-short-path) | GHASH stitched into the AES rounds; eight products reduced once; one pass for open; a short-message path; round keys and powers read at constant indices | Two passes leave one unit idle at a time; short messages paid per-block setup and copied tables every round |
| [3.3](#33-chacha20-eight-blocks-across-lanes-and-the-three-short-paths) | One ChaCha20 block per vector lane, eight lanes; a path per message size | A quarter round is a chain of twelve steps |
| [3.4](#34-poly1305-limbs-and-stitching-with-chacha20) | Radix-2⁶⁴ limbs; Poly1305 blocks between ChaCha20's double rounds | The multiplier idles during ChaCha20, the vector pipes during Poly1305 |
| [3.5](#35-sha-hardware-rounds-constants-and-the-register-assignment-limit) | SHA instructions with constants in registers and typed blocks; the assignment limit | A rolled loop, checked loads, and one destructive instruction |
| [3.6](#36-hmac-hkdf-pbkdf2-reuse-the-keyed-state) | Keyed hash states copied, not recomputed | Every HMAC hashes two pad blocks before the message |
| [3.7](#37-scrypt-memory-and-a-chain-that-stays-scalar) | Caller's scratch, lanes for `p`, scalar Salsa20/8 | A data-dependent read of a large table; a chain with no parallel work |
| [3.8](#38-p-256-a-field-written-for-p-a-comb-masked-selection-signed-windows) | A field type for p's shape (its product in Swift on overflow intrinsics), the generator's comb, masked table selection, signed windows | P-256 started furthest behind BoringSSL: a generic field and no generator tables |
| [3.9](#39-p-384-in-swift) | *A result*: the generic field at six limbs | |
| [3.10](#310-ecdsa-verification-and-signing) | Variable-time verification, constant-time signing | Public work need not pay for constant time; secret work must |
| [3.11](#311-rsa-verification) | CIOS in blocks of four limbs, and entering Montgomery form by long division | The work is the product loop; parsing computed R² mod n |
| [3.12](#312-the-portable-builds-bitsliced-aes-ghash-by-integer-products-renamed-rounds) | Bitsliced AES, GHASH by integer products, renamed SHA rounds | No AES, `pmull`, or SHA instructions, and no tables allowed |
| [3.13](#313-parsing-without-allocating-asn1-der-pem-x509) | *A result*: parsing as views of the input | |

### 3.1 AES counter mode: twelve chains in flight

#### The problem

Counter mode encrypts counter blocks and XORs them with the data ([CRYPTO-FOUNDATIONS
§3.4](CRYPTO-FOUNDATIONS.md#34-counter-mode-and-its-three-layouts)). Every block is independent, but inside one block
the rounds are a chain: each `aese`/`aesmc` pair needs the previous pair's result. On the M1 Max a
fused pair has 3 cycles of latency, and the core issues 3.7 to 3.95 pairs a cycle.<!-- src: Bytes/Benchmarks/RESULTS.md "What the cores can do: instruction and memory measurements (one P core)" (M1 Max, Tools/cpu-probe insn, re-run 2026-11-21), rows "aese+aesmc pair (fused)" and "aese / aesmc" -->
On the M3 Ultra the pair measures 2.70 cycles of latency (`aese` alone 2.67) and 4 pairs a cycle at 16 chains.<!-- src: Tools/probes/results/M3-Ultra-2026-11-29/insn.tsv, rows "aese" (2.67 / 4.00), "aese+aesmc pair" (2.70 / 4.00); same within noise as M3-Ultra-2026-11-20 -->
Keep eight blocks in flight and each round of the eight waits 3 cycles for the last, so a group of
128 bytes takes about ten rounds of 3 cycles plus the final XOR: about 32 cycles, 4 bytes a cycle, a bound of
12.8 GB/s at 3.21 GHz. An eight-block AES-128-CTR loop measures 12 GB/s at 1 MB, at that bound.<!-- src: Bytes/Benchmarks/RESULTS.md "What the cores can do" (M1 Max), the paragraph after the table ("a group of 128 bytes takes about ten rounds of 3 cycles plus the final XOR (about 32 cycles), 4 bytes a cycle or 12.8 GB/s at 3.21 GHz. The measured AES-128-CTR (12 GB/s at 1 MB) is at that bound") -->

#### Why the CPU behaves so

A unit that accepts four operations a cycle with 3 cycles of latency is full only when about twelve independent
operations are waiting: latency times throughput, the rule of [FOUNDATIONS
§1.2](FOUNDATIONS.md#12-latency-throughput-and-dependency-chains) and [CRYPTO-FOUNDATIONS
§8.2](CRYPTO-FOUNDATIONS.md#82-aes-aese-aesmc-and-why-twelve-blocks). Eight chains fill eight of those twelve slots:
eight pairs issue in a cycle or two, then nothing can issue until the first result returns. More blocks in flight need
more registers. Twelve states fit beside the round keys (11 for AES-128, 15 for AES-256: twelve and fifteen are 27 of
the 32 vector registers); sixteen would leave no room for the counter and the data.

#### The technique

`AES.counterModeBatches12` keeps twelve blocks, 192 bytes, in flight. It is an `@inline(never)` switch over the nine
combinations of key size and counter layout, each case calling one `@inline(__always)` body, `batches12`, with both as
constants:

```swift
@unsafe @inline(never)
func counterModeBatches12(
    _ input: UnsafeRawPointer, _ output: UnsafeMutableRawPointer, count: Int, counter: inout Counter, from start: Int
) -> Int {
    guard count &- start >= 192 else { return start }
    // Unsafe (each call): the caller's buffers, as `batches12` says.
    switch (rounds, counter.layout) {
    case (10, .littleEndian128): return unsafe batches12(input, output, count, &counter, start, rounds: 10, layout: .littleEndian128)
    case (10, .bigEndian64): return unsafe batches12(input, output, count, &counter, start, rounds: 10, layout: .bigEndian64)
    …
    case (_, .bigEndian32): return unsafe batches12(input, output, count, &counter, start, rounds: 14, layout: .bigEndian32)
    }
}
```

Each case becomes its own straight-line loop, so in each one:

- **The round keys are locals, and the last two are real registers.** `batches12` copies the schedule into `k0` …
  `k14` and picks `(lastKey, finalKey)` by the constant `rounds`. With `rounds` a run-time value, that pick cost two
  register copies, and twelve states plus fifteen keys leave none to spare.<!-- src: LESSONS.md "Specialize a kernel per key size and layout" (2026-11-27); AES.swift counterModeBatches12 doc comment -->
- **The counter stays in registers across batches**: `low` and `high` for the big-endian 64-bit and little-endian 128-bit layouts, `native` for GCM's
  (the block's words byte-swapped once, so the counter is the last 32-bit lane). Each block is one add from the batch's
  base: `bytes_rev32_words(native &+ SIMD4(0, 0, 0, i))` for GCM, `(low &+ i).bigEndian` for the 64-bit big-endian
  layout, a vector add for WinZip's little-endian one.
- **Each round is one call on twelve states.** `AES.round12` applies `aesRound` (an `aese` and its `aesmc`) with
  one key to all twelve, and `AES.finish` does the last `aese` and XORs the round key and the data in one `eor3`:

```swift
AES.round12(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, &b8, &b9, &b10, &b11, k8)
if rounds >= 12 {
    AES.round12(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, &b8, &b9, &b10, &b11, k9)
    AES.round12(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, &b8, &b9, &b10, &b11, k10)
}
…
// Unsafe: unchecked loads and stores. Safe: `offset + 192 <= count` (the loop's condition).
let source = unsafe input + offset, target = unsafe output + offset
unsafe AES.finish(b0, lastKey, finalKey, source, target)
```

- **What the twelve-block loop does not handle, it leaves.** The loop runs while 192 bytes remain, and for WinZip's
  128-bit little-endian counter it stops before the low word would carry inside a batch (`if layout == .littleEndian128,
  low > UInt64.max &- 12 { break }`). The eight-block kernel, `counterModeBatches`, then takes 128 to 191-byte
  remainders and the carry, and `counterModeTail` the rest, under 128 bytes, in one pass (below).

The rounds are written out for a reason: in a loop over `rounds` with the keys read from the schedule, the states go to
the stack every round, 7.5 times slower than CommonCrypto.<!-- src: Bytes/Sources/BytesCrypto/AES.swift, doc comment of counterModeBatches ("in a loop over `rounds` with keys read from the schedule, the states went to the stack every round, 7.5x slower than CommonCrypto") -->

#### The machine code

The nine loops are 296 to 414 instructions. AES-128 with GCM's counter layout is 296: 120 `aese`, 108 `aesmc`, 12
`eor3`, 12 loads, 12 stores, 12 `rev32` and 11 `add.4s` for the counters, and no stack traffic. Every `aesmc` follows
its `aese` on the same register, which the cores need to fuse the pair: 1,188 pairs in the nine loops.<!-- src: listings/aes-ctr-batches12.txt (Tools/loops BytesCrypto.o 'AES\.counterModeBatches12' --body), loop 1 summary line and loops 1–9; Bytes/Benchmarks/RESULTS.md "2026-11-27: AES-CTR with 12 blocks in flight" ("No stack traffic in any of the nine loops; every `aesmc` right after its `aese` (1,188 pairs, checked in the disassembly)") -->
The end of block 0 and the start of block 1:

```asm
// AES.counterModeBatches12, loop 1 (AES-128, GCM's counter layout)
// v31 = block 0's state; v0-v7, v16, v17 = round keys 0-9 in order; v19 = the final key (round 10);
// v18 = the counter base (native byte order); v20 and up = per-block counter offsets; x0 = data pointer, x4 = offset.
// The leading numbers are addresses: ARM64 instructions are 4 bytes, so they step by 4.
e90:  aese.16b   v31, v7            // block 0, round 8: AddRoundKey with key 7, SubBytes, ShiftRows
e94:  aesmc.16b  v31, v31           // round 8's MixColumns (fused with the aese above)
e98:  add        x9, x0, x4         // address of this block's input: base pointer + byte offset
e9c:  ldr        q8, [x9]           // load 16 bytes of input into the vector register v8 (q8 = all 128 bits of v8)
ea0:  aese.16b   v31, v16           // round 9 on block 0: key 8
ea4:  aesmc.16b  v31, v31           // round 9's MixColumns
ea8:  aese.16b   v31, v17           // last round: key 9, SubBytes, ShiftRows; no MixColumns in the final round
eac:  eor3.16b   v31, v8, v31, v19  // v31 = input ^ state ^ final key in one instruction: AddRoundKey and the CTR XOR
eb0:  add.4s     v8, v18, v20       // block 1's counter: base + offset, added in four 32-bit lanes
eb4:  rev32.16b  v8, v8             // byte-swap each 32-bit lane: GCM's counter is big-endian
eb8:  aese.16b   v8, v0             // block 1, round 1 (v8 is reused: block 0's input is already consumed)
ebc:  aesmc.16b  v8, v8             // block 1's MixColumns
```

`v0` to `v7`, `v16`, and `v17` are the round keys, `v19` the final one, `v18` the counter base, `v20` and up the counter
offsets. The source applies each round to all twelve blocks before the next round; the compiled loop runs block 0's ten
rounds, then block 1's, reusing `v8`. The instruction order does not decide the overlap: register renaming gives each
block's `v8` its own physical register, and the out-of-order core issues each `aese` as soon as its input is ready, so
the twelve chains run side by side ([FOUNDATIONS §1.1, "Out of order, and the
window"](FOUNDATIONS.md#out-of-order-and-the-window)). A check on the disassembly holds the loops to this on every
change: `aese`, `aesmc`, and `eor3` required, calls
forbidden.<!-- src: Bytes/codegen-gates.tsv, row "AES\.counterModeBatches12\(	vector128,aese,aesmc,eor3	bl,blr" (CryptoComparison/codegen.txt's until 2026-12-21) -->

<!-- viz: co-twelve-chains -->
Blocks in flight against the four vector issue slots, in a simple model (one batch in flight, rounds of 3 cycles, a
final XOR of 2; the model is schematic<!-- web -->, computed in the figure)<!-- /web --><!-- book: ) -->. "Rounds only" counts the round chains alone; "every µop" adds about
1.5 more vector µops a block, 12.5 a block in all for AES-128 (an estimate; the compiled loop has 12.9).

| AES-128, blocks in flight | 8 | 10 | 12 | 16 |
|---|---:|---:|---:|---:|
| Cycles a batch, rounds only (model) | 33 | 34 | 34 | 45 |
| Bytes a cycle, rounds only (model) | 3.88 | 4.71 | 5.65 | 5.69 |
| Cycles a batch, every µop (model) | 33 | 34 | 38 | 50 |
| Bytes a cycle, every µop (model) | 3.88 | 4.71 | 5.05 | 5.12 |

The model's gain from 8 to 12 blocks: 1.46 times counting rounds only, 1.30 times counting every µop. Measured on the
M1 Max (the table under "Measured"): AES-128-CTR −18% in time, AES-256-CTR −25%.
<!-- /viz -->
<!-- src: model: viz/co-b.js scheduleBatch, printed by probes/co-b/chains-model.mjs; measured: Bytes/Benchmarks/RESULTS.md "2026-11-27: AES-CTR with 12 blocks in flight; GCM measured and left; the async append without zeros (M1 Max)", first table -->

#### Measured

| Row (1 MB, M1 Max, p25) | 8 blocks | 12 blocks |
|---|---|---|
| AES-128-CTR | 85 / 84 µs | 70 / 69 µs (−18%, 15.1 GB/s) |
| AES-256-CTR | 120 / 120 µs | 90 / 90 µs (−25%, 11.6 GB/s) |
| Instructions (AES-128 / AES-256) | 1.782 M / 2.331 M | 1.698 M / 2.222 M (−4.7%) |
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-27: AES-CTR with 12 blocks in flight; …" (M1 Max), first table: BytesCompression baselines ctr12-old-{1,2} → ctr12-new-{1,2}, old and new built alternately on an idle machine, p25, two runs each -->

This table measures eight chains against twelve, and only that, at p25 because the twelve-block loop's p50 swings
between runs (AES-128 79 and 69 µs) while p25 agrees. The comparison with other implementations is below, where Bytes is
still behind CommonCrypto at 1 MB.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-27: AES-CTR with 12 blocks in flight" -->


The gain is less than the 1.5 times that counting rounds predicted, and the reason is the lesson of this subsection:
**count every vector µop, not only the bound you are attacking.** Rounds are not the only vector work. Each block also
needs its counter's add and byte swap, the last `aese`, and the final XOR. The compiled loop has 155 vector µops a batch of twelve (108 fused pairs, 12
lone `aese`, 12 `eor3`, 12 `rev32`, 11 `add.4s`), about 12.9 a block.<!-- src: listings/aes-ctr-batches12.txt loop 1 summary line (arithmetic: 108 + 12 + 12 + 12 + 11 = 155, ÷ 12 = 12.9); Bytes/Benchmarks/RESULTS.md "2026-11-27: AES-CTR with 12 blocks in flight" ("about 12.5 vector µops a block in all"); LESSONS.md "Count every vector µop, not just the bound you're attacking" -->
At four a cycle, eight blocks need 8 × 12.5 ÷ 4 = 25 issue cycles, under their 32-cycle chains: the chains bind. Twelve
blocks need 12 × 12.5 ÷ 4 = 37.5, over the chains' 32: the issue slots bind, which caps the gain for AES-128 at about
30% (arithmetic). Measured, 15.1 GB/s at 3.21 GHz is about 41 cycles a
192-byte batch (arithmetic on that throughput and clock).
The same lesson in a single line: `aese` and `aesmc` fuse into one issue slot, so 152 of them (eight blocks of
AES-128, 19 instructions each) ran in 33 cycles.<!-- src: LESSONS.md "Count every vector µop, not just the bound you're attacking" ("`aese`+`aesmc` fuse into one slot: 152 of them ran in 33 cycles") -->

In the comparison with other libraries (M1 Max, p50), AES-128-CTR at 1 MB takes 88 µs against CommonCrypto's 78 and
BoringSSL's 87, and AES-256-CTR 129 µs against CommonCrypto's 107: behind CommonCrypto 1.13 and 1.21 times, 4.4 cycles
a block against 3.8. That gap is [§9](#9-what-swift-cannot-reach-yet)'s. (This comparison reports p50 and the table above
p25, so compare within a table only.)
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: the final run", Behind table "AES-CTR 1 MB" -->


#### The tail in one pass

**The problem.** A kilobyte is five 192-byte batches and 64 bytes over. Put those 64 bytes through `AES.encrypt(_:)`
one block at a time and you get four passes that wait on each other, and AES-128-CTR at 1 KB takes 252 ns against
BoringSSL's 97, 2.6 times, with only 1.24 times the instructions.<!-- src: CryptoComparison/RESULTS.md "the final run" (M1 Max), Behind table, row "AES-CTR 1 KB": 252 / 349 ns, BoringSSL 97 / 132, 2.6, "1.24× the instructions, 2.6× the time: about 170 ns fixed a call, front-end bound (37% delivery, 13.5% discarded)"; Bytes/Sources/BytesCrypto/AES.swift, doc comment of counterModeTail ("One block at a time, the 64 bytes a kilobyte leaves after the 12-block batches cost four dependent-in-time passes") -->

**The technique.** `AES.counterModeTail` runs what the batches leave, under 128 bytes, as one pass of 1, 2, 4, or 8
blocks, the smallest that holds it. `counterModePass` fills only the slots the length needs from the counter (the
counter advances once per block used), encrypts the pass with `encryptBlocks`, so its blocks are independent chains as in
the batches, XORs the whole blocks, and keeps a partial block's unused keystream as `pending`:

```swift
// AES.counterModePass
let needed = (length &+ 15) &>> 4
for index in 0..<blocks {
    pass[index] = index < needed ? counter.next() : .zero
}
encryptBlocks(&pass)
```

The partial last block is handled once, for every pass size, after the pass: one padded load, two XORs, and at most four
stores (`xorPartialBlock`, §3.2.4), not a byte loop in each of the four passes.<!-- src: Bytes/Sources/BytesCrypto/AES.swift counterModeTail ("A partial last block, once for every pass size"), counterModePass (returns the keystream block after the whole blocks); AESGCM.swift xorPartialBlock -->

The tests cover every pass size's edges, alone and after a 12-block batch (31–33, 47–49, 63–65, … 1,024 bytes), and
splits inside a tail; breaking the pending count makes them fail for every counter layout.<!-- src: CryptoComparison/RESULTS.md "Round 2 in detail", "Step 2, counter mode's tail in one pass" -->

**Measured** (M1 Max). Counted on one core, AES-128-CTR over 1 KiB takes 1,827 instructions and 299 cycles, against
2,801 and about 790 with the tail one block at a time and the round keys indexed by a loop variable (§3.2.5).

| Row (M1 Max, p50) | One block at a time | One pass | BoringSSL | Bytes ÷ best other |
|---|---:|---:|---:|---:|
| AES-128-CTR 1 KB | 252 ns | 99 ns | 99 ns | 1.00 (was 2.60) |
| AES-256-CTR 1 KB | 349 ns | 139 ns | 135 ns | 1.03 (was 2.64) |
<!-- src: CryptoComparison/RESULTS.md "2026-11-29: round 2" and "Round 2 in detail" -->

At 1 KB, Bytes is level with BoringSSL.


#### When not to

- **A loop that is not waiting on chains.** AES-GCM's stitched loop runs about 55 cycles a group, well over its AES chains' bound, so more chains cannot help it (§3.2.1).
- **Short inputs.** The twelve-block loop needs 192 bytes; below that only the eight-block kernel and the tail pass run,
  and more blocks in flight do nothing for a message with fewer blocks than chains.
- **More than twelve.** Sixteen AES-256 states and fifteen keys need 31 of the 32 vector registers before the counter
  and the data: the loop would spill.

Multi-core counter mode, which splits a message into chunks with `AES.Counter.advance(by:)`, is
[§6.2](#62-counter-mode-advance-by-the-chunks-start).

### 3.2 AES-GCM: stitching, aggregated GHASH, and the short path

AES-GCM is counter mode plus GHASH, a polynomial MAC in GF(2¹²⁸) ([CRYPTO-FOUNDATIONS
§4.2](CRYPTO-FOUNDATIONS.md#42-gf2-and-ghash) and [§4.3](CRYPTO-FOUNDATIONS.md#43-aes-gcm-assembled)). Five techniques
shape `AESGCM`: the AES rounds and GHASH share one loop (3.2.1), GHASH multiplies with `pmull` and reduces once per
eight blocks (3.2.2), opening hashes and decrypts in one pass and restores the buffer on a forgery (3.2.3), messages
under 128 bytes, and every message's tail, take a path of their own (3.2.4), and that path reads its round keys and
powers of H at constant indices (3.2.5).

#### 3.2.1 Stitched seal and open

**The problem.** AES runs on the AES units and GHASH on the carry-less multiplier (`pmull`). Counter mode over the whole
message and then GHASH over the ciphertext keep one of them idle at a time: as two passes, the two take 61 and 107 µs a
megabyte.
<!-- src: AESGCM.swift, doc comment of sealBatches -->

**The technique.** `AESGCM.sealBatches` encrypts groups of eight blocks, and in each group's first eight rounds it hashes
one block of the previous group, whose ciphertext is already written and in L1. After the ninth round it reduces the
eight products once. The first group is encrypted alone and the last one hashed alone, so the loop has no test for
either. `openBatches` does the same with the group it is decrypting, reading each block before the group is overwritten.
The sealing loop, for one group:

```swift
// AESGCM.sealGroups, abridged
AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k0); unsafe accumulate(previous, 2)
AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k1); unsafe accumulate(previous, 3)
…
AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k6); unsafe accumulate(previous, 0)
AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k7); unsafe accumulate(previous, 1)
AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k8)
y = sums.reduced()
```
<!-- src: AESGCM.swift sealGroups -->

`accumulate` loads a block, byte-reverses it into a 128-bit integer, XORs the running hash `y` into block 0, and hands it
to the group's three running sums (3.2.2). The blocks go in the order 2 to 7, then 0 and 1: block 0 carries the hash from
the group before, so adding it last keeps the chain from one group to the next to one product, one XOR, and the
reduction. In order 0 to 7 the hash's products go through the whole chain of sums, and sealing, whose hashing waits on
the previous group's encryption, takes 85 cycles a group instead of 55.

The key size is a constant in each loop: `sealGroups` and `openGroups` are inlined once per round count (sealing shares
one body between AES-192 and AES-256), so no round test runs inside the loop for AES-128, TLS's suite.

**What the compiler made of it.** The source interleaves round k with block k; the compiled loop does not. LLVM emits the
previous group's loads and products first, then the reduction, then the group's rounds. The two still run at once,
because nothing in the rounds depends on the products: the out-of-order core issues each as its inputs are ready, as in
§3.1. Stitching here means the two kinds of work share a loop body, close enough for the core's window to hold both; the
order inside the body is the compiler's. AES-128's sealing loop is 299 instructions and its opening loop 300.

<!-- viz: co-gcm-stitch -->
Panel A (schematic, AES-128, one group of eight blocks; steps are AES rounds, not cycles): which unit has work. <!-- web -->The
figure animates it as a data flow. Eight counter blocks<!-- /web --><!-- book: Eight counter blocks --> stream through the AES units into `eor3` (XOR with the key and
the data) and the ciphertext store; the previous group's ciphertext streams from the store to the `pmull` unit, three
products a block against H⁸ … H¹ with y XORed into block 0, and the eight sums are reduced once into the new y.
Stitched, the two flows run in the same ten steps; as two passes, the AES units finish all ten before the `pmull` unit
starts (steps 11–19), and each is idle while the other works.

| Step | AES units (group n) | `pmull`, stitched (group n − 1) | Two passes |
|---|---|---|---|
| 1–8 | round k on blocks 0–7 | one block: three products against its power of H | AES only |
| 9 | round 9 | the eight sums reduced once (two `pmull`) | AES only |
| 10 | last `aese`, `eor3` with the key and the data | idle | AES only |
| 11–19 | (none) | (none) | GHASH of group n, then its reduction |

Panel B (measured, M3 Ultra): AES-128-GCM sealing takes about 55 cycles a 128-byte group, and 1 MB seals in 111 µs.
As two passes, counter mode and GHASH take 61 and 107 µs a megabyte.
<!-- /viz -->
<!-- src: schematic from AESGCM.sealGroups; panel B: CryptoComparison/RESULTS.md "2026-12-21: AES-GCM batch loops"; AESGCM.swift sealBatches doc comment -->

**Measured.** On the M3 Ultra (instructions and cycles on one core, idle):

| AES-GCM | Instructions | Cycles |
|---|---:|---:|
| AES-128 seal 16 KB | 38,868 | 7,117 |
| AES-128 open 16 KB | 42,102 | 7,029 |
| AES-128 seal 1 MB | 2.451 M | 447.4 K |
| AES-128 open 1 MB | 2.683 M | 453.5 K |
<!-- src: CryptoComparison/RESULTS.md "2026-12-21: AES-GCM batch loops", "Quiet re-measure" -->

The loop is bound by its instructions less than you might expect: removing a sixth of them from sealing moved AES-128's
cycles by 1–2% at 1 MB, while AES-192 and AES-256 gained 14%.

**The lesson.** A loop running well over its chain bound looks like a chain problem. Measure first: the CPU Counters
instrument (`xctrace`) says whether the issue slots are busy before you restructure for latency. And a change that
removes instructions can still lose, when it moves work from idle integer pipes to busy vector ones.

**When not to.** Stitching needs whole groups: `sealBatches` and `openBatches` take multiples of 128 bytes, and a message
under 128 bytes never enters them (3.2.4). It also needs two kinds of work on different units; two kinds of vector work
would compete for the same pipes (§3.4's NEON Poly1305).


#### 3.2.2 GHASH by `pmull`: three products, eight blocks, one reduction

**The problem.** GHASH multiplies 128-bit elements of GF(2¹²⁸) and reduces each 256-bit product modulo
x¹²⁸ + x⁷ + x² + x + 1. Done block by block, it is a chain: Y ← (Y ⊕ X)·H, a multiply and a reduction per block
([CRYPTO-FOUNDATIONS §4.2](CRYPTO-FOUNDATIONS.md#42-gf2-and-ghash) has the field and the algebra; the figure there<!-- web -->,
`cf-ghash`,<!-- /web --> steps through it).

**The technique**, in three parts:

- **Three products, not four.** `AESGCM` reads each block as a 128-bit integer (byte-reversed with `rev64` and `ext`) and
  multiplies with Karatsuba: `pmull` of the low halves, `pmull2` of the high halves, and one `pmull` of each half XORed
  with the other. The middle term is corrected by the other two afterwards.
- **Eight products, one reduction.** Reduction is linear, so eight blocks' products against H⁸ … H¹ are XORed unreduced
  and reduced once. `AESGCM.init` computes H¹ … H⁹ and each one's halves XORed (`powers`, `powerSums`), so the middle
  factor of the key is ready-made. The loops hash with H⁸ … H¹; the ninth power serves the short path (3.2.4).
- **The reduction as two more `pmull`s.** `reduceInVectors` shifts the product left by one (the reflected bit order makes
  `pmull`'s product one bit short) and folds the low half twice by the constant c = `0xC200000000000000`,
  x⁶³ + x⁶² + x⁵⁷: T = L × c, M = swap(L) ⊕ T, U = M × c, and the result is H ⊕ swap(M) ⊕ U. A scalar form that does
  the same fold with 64-bit shifts and XORs is the tests' reference, as is SP 800-38D's bit-serial algorithm.

The loops take blocks in pairs: `zip1`, `zip2`, and an XOR give one vector whose two lanes are the two blocks' middle
factors, multiplied against their packed `powerSums` with `pmull` and `pmull2`. A single block's factor, alone in lane 0,
goes through general registers instead, because LLVM's `pmull` takes 64-bit scalars and scalarizes a vector used only
once. The sums use a one-instruction `eor3` wrapper, and lane swaps use `ext`, for the same reason: values stay in vector
registers.

```swift
// AESGCM.reduceInVectors, abridged
let middle = xor3(middle, low, high)
// The 256-bit product as two halves: L and H.
let l = low ^ ext8(zero, middle)
let h = high ^ ext8(middle, zero)
// Shifted left by one.
let shiftedHigh = xor3(h &<< 1, ext8(l, h) &>> 63, zero)
let shiftedLow = xor3(l &<< 1, ext8(zero, l) &>> 63, zero)
let c = SIMD2<UInt64>(0xC200_0000_0000_0000, 0)
let t = bytes_pmull_low(shiftedLow, c)
let m = xor3(swapped(shiftedLow), t, zero)
let u = bytes_pmull_low(m, c)
return xor3(shiftedHigh, swapped(m), u)
```
<!-- src: AESGCM.swift reduceInVectors, GroupSums.add, xor3 -->

**The machine code.** One pair of blocks' low and high products in AES-128's sealing loop:

```asm
; AESGCM.sealBatches, AES-128's loop: the products for one pair of the previous group's blocks
; x9 = a pointer into the group's ciphertext. v23 and v27 = the pair's two powers of H.
; v8 and v9 = the running low and high sums (XOR accumulators). v30 = zero.
; pmull is a carry-less multiply: a 64 x 64 -> 128-bit product with XOR in place of addition (the field's arithmetic).
11a64:	ldp	q21, q10, [x9, #-0x20]	; load two 16-byte blocks
11a68:	rev64.16b	v21, v21	; reverse the bytes in each 64-bit half (GHASH reads blocks big-endian)
11a6c:	ext.16b	v21, v21, v21, #0x8	; swap the halves, completing a 16-byte reversal
11a70:	rev64.16b	v10, v10	; the same for the second block
11a74:	ext.16b	v11, v10, v10, #0x8	; second block, reversed, into v11
11a78:	pmull.1q	v10, v21, v23	; first block: low half x low half of its power
11a7c:	ldr	q27, [sp, #0xe0]	; the second block's power, from the stack
11a80:	pmull.1q	v12, v11, v27	; second block: low x low
11a84:	eor3.16b	v8, v8, v10, v12	; both into the low sum in one instruction
11a88:	zip2.2d	v10, v21, v11	; the two blocks' high halves side by side
11a8c:	mov.16b	v12, v21	; copy the first block
11a90:	mov.d	v12[1], v11[0]	; now the two low halves side by side (what zip1 would give)
11a94:	eor3.16b	v10, v12, v10, v30	; low XOR high in each lane: both middle factors in one register
11a98:	mov.16b	v12, v14	; restore a value the loop keeps
11a9c:	pmull2.1q	v21, v21, v23	; first block: high x high (pmull2 reads the upper halves)
11aa0:	pmull2.1q	v11, v11, v27	; second block: high x high
11aa4:	eor3.16b	v9, v9, v21, v11	; both into the high sum
```
<!-- src: xcrun objdump -d of BytesCrypto.o (release, Xcode 27.3, Swift 6.4.4), AESGCM.sealBatches 0x11a64–0x11aa4 -->

The middle factors in `v10` are then multiplied by the packed power sums, one `pmull` and one `pmull2`. After the eighth
block, the reduction:

```asm
; the same loop: reducing the group's sums. v8 = low, v9 = high, v20 = middle; x10 = the constant c; v30 = zero.
11b0c:	eor3.16b	v20, v20, v8, v9	; middle ^= low ^ high (Karatsuba's correction)
11b10:	ext.16b	v20, v20, v20, #0x8	; swap middle's halves
11b14:	eor.16b	v21, v8, v20	; lane 1 is the low half's upper word (L)
11b18:	eor.16b	v20, v9, v20	; lane 0 is the high half's lower word (H)
11b1c:	ext.16b	v31, v21, v20, #0x8	; the two words whose top bits carry upward in the shift
11b20:	mov.d	v20[1], v9[1]	; assemble H
11b24:	mov.16b	v9, v26	; restore a value the loop keeps
11b28:	ushr.2d	v31, v31, #0x3f	; keep just those top bits
11b2c:	add.2d	v20, v20, v20	; H << 1 (adding a value to itself shifts it left)
11b30:	fmov	x11, d8	; the lowest word, into a general register
11b34:	mov.d	v8[1], v21[1]	; assemble L
11b38:	add.2d	v21, v8, v8	; L << 1
11b3c:	eor3.16b	v20, v20, v31, v30	; H with the carried bits
11b40:	lsr	x11, x11, #63	; the lowest word's top bit
11b44:	movi.2d	v31, #0000000000000000	; clear v31
11b48:	mov.d	v31[1], x11	; that bit, into the upper lane
11b4c:	fmov	d8, x10	; the constant c into a vector register
11b50:	eor3.16b	v21, v21, v31, v30	; L with its carried bit
11b54:	pmull.1q	v31, v21, v8	; T = L's low half x c
11b58:	ext.16b	v21, v21, v21, #0x8	; swap L
11b5c:	eor3.16b	v21, v21, v31, v30	; M = swap(L) ^ T
```
<!-- src: the same object, AESGCM.sealBatches 0x11b0c–0x11b5c -->

The second multiplication by c runs after a few AES rounds of the next group, which the compiler slid in between:

```asm
11bac:	pmull.1q	v8, v21, v8	; U = M's low half x c
11bb0:	ext.16b	v21, v21, v21, #0x8	; swap M
11bb4:	eor3.16b	v20, v20, v21, v8	; the reduced result: H ^ swap(M) ^ U
```
<!-- src: the same object, AESGCM.sealBatches 0x11bac–0x11bb4 -->

**Checked.** Both forms of the reduction give GCM test case 2's X₁ = C·H = `5e2ec746917062882c85b0685353deb7` and
GHASH = `f38cbb1ad69223dcc3457ae5b6b0f885`.<!-- src: test case 2: McGrew and Viega, "The Galois/Counter Mode of Operation (GCM)" (2005), App. B; AESGCMTests vectorReductionMatchesTheScalarOne --> The vector form moves the fold onto the multiplier, which has spare capacity in GHASH-only loops
(`absorbBatches`, the AAD).


<!-- viz: co-ghash-reduce -->
The two reductions of one product, X × H, on GCM test case 2 (McGrew and Viega, App. B: H =
`66e94bd4ef8a2c3b884cfa59ca342b2e`, C = `0388dace60b6a392f328c2b971b2fe78`):

```text
products   low = x₀·h₀,  high = x₁·h₁,  mid = (x₀ ⊕ x₁)·(h₀ ⊕ h₁) ⊕ low ⊕ high      (three pmull)
256 bits   P = high·2¹²⁸ ⊕ mid·2⁶⁴ ⊕ low, then P ≪ 1 = (H, L)
vector     T = L₀ × c,  M = swap(L) ⊕ T,  U = M₀ × c,  result = H ⊕ swap(M) ⊕ U      c = 0xC200000000000000
scalar     d = x₁ ⊕ x₀≪63 ⊕ x₀≪62 ⊕ x₀≪57;  fold x₀ and d by ≫1, ≫2, ≫7;  result = (x₃, x₂) ⊕ (h₁, h₀)
check      C·H = 5e2ec746917062882c85b0685353deb7 both ways and by SP 800-38D's bit-serial product;
           (C·H ⊕ lengths)·H = f38cbb1ad69223dcc3457ae5b6b0f885 = GHASH of test case 2
```


<!-- /viz -->

**When not to.** Without `pmull` (the portable builds), the product comes from integer multiplications instead
([§3.12](#312-the-portable-builds-bitsliced-aes-ghash-by-integer-products-renamed-rounds)). Aggregation needs the powers
of H, so it pays only where blocks come in groups: one block alone multiplies by H¹ and reduces at once.

#### 3.2.3 Open in one pass, with a restore

**The problem.** The safe order for `open` is to compute the tag, compare it, and decrypt only if it matches
([CRYPTO-FOUNDATIONS §4.3](CRYPTO-FOUNDATIONS.md#43-aes-gcm-assembled)). That is two passes over the message: GHASH, then
counter mode.

**The technique.** `openBatches` hashes each group of eight blocks from memory, before the group is overwritten, while
making its keystream: one pass, stitched as in 3.2.1. If the tag then does not match, `open` encrypts the stitched part
back with the same counter, so the buffer holds the ciphertext it was given when the error is thrown:

```swift
// AESGCM.open, hardware build
guard constantTimeEquals(expected.span.bytes, tag) else {
    if done > 0 {
        // The same keystream again: the ciphertext, as it was.
        var restoring = counter
        var stitched = message._mutatingExtracting(0..<done)
        aes.counterMode(&stitched, counter: &restoring)
    }
    throw .mismatch
}
```

The last fewer-than-128 bytes are hashed first and decrypted only after the tag matches. The cost is the contract
[§2.1](#21-aeads-aesgcm-and-chacha20poly1305) states: during the call, a forged message's decryption may be in the buffer,
so nothing else may read it while `open` runs. Below 128 bytes, and in the portable builds at every size, the tag is
checked before anything is decrypted.

**Measured** (instructions, M3 Ultra, the two-pass form against one pass):

| Row | Two passes → one | Change |
|---|---|---|
| AES-128-GCM open 1 KB × 1,024 | 4.64 → 4.10 M | −11.7% |
| AES-128-GCM open 16 KB × 64 | 3.46 → 3.03 M | −12.5% (CryptoKit 3.67 M) |
| TLS open 4 MB, AES-128-GCM, one lane | 14 → 12 M | −14% |
<!-- src: Bytes/Benchmarks/RESULTS.md "Crypto cleanup (2026-11-19): SHA-512 instructions, one-pass AES-GCM open, HKDF expander" (M3 Ultra; p2crypto-before → p2crypto-after, instruction counts; times there are indicative, other agents were building) -->

On the M3 Ultra, AES-128-GCM open at 16 KB and 1 MB takes 0.82 times BoringSSL's time, and AES-256 0.94–0.95.<!-- src: CryptoComparison/RESULTS.md "2026-12-21: AES-GCM batch loops", "Against BoringSSL" -->

**How it is tested.** Forgeries of every kind at 16 lengths and three key sizes, and every Wycheproof vector with its
tag forged, must leave the buffer byte for byte as it was.<!-- src: Bytes/Benchmarks/RESULTS.md "Crypto cleanup (2026-11-19)", bullet "AES-GCM open in one pass" -->
A restore that is never exercised is a restore that may not work: the test is what makes the one-pass form safe to ship.

**When not to.** The one-pass form is not for a buffer another thread may read during the call. The hardware build has
no check-first mode at 128 bytes and up, so in that case decrypt a copy, or into a buffer nothing else can read until
`open` returns.

#### 3.2.4 Short messages and tails

**The problem.** Run short AEAD messages one block at a time (the general `encrypt`, the counter's layout switch, and a
GHASH multiply and reduction per block) and each block costs about 350 instructions against BoringSSL's ~70: a 64-byte
seal takes 2,867 instructions against 1,037.<!-- src: CryptoComparison/RESULTS.md "2026-11-28: the starting point (baseline `cmp-before-optimized`…)" (M1 Max), Behind table row "AES-GCM 0–1,373 B" ("64 B: 2,867 / 1,037") and "Where the gaps come from", bullet "Short AEAD messages" -->
Every message has such a tail: its last fewer-than-128 bytes.

**The technique:**

- **J₀ from two loads** (`AESGCM.j0`): the nonce's eight and four bytes and the constant 1, with no byte loop.
- **One interleaved AES pass for J₀ and the tail.** E(K, J₀), which masks the tag, and the tail's counter blocks are
  encrypted together by `AES.encryptBlocks`, which applies each round to all of them before the next: independent chains,
  as in §3.1. `tailKeystream` picks the smallest pass of 2, 4, 6, or 9 blocks that fits; nine is J₀ and the eight blocks of
  a 127-byte tail.
- **The tail's GHASH aggregated.** The tail's blocks and the lengths block are multiplied against Hᵏ … H¹ and reduced once
  (`absorbTail`, `absorbAggregated`), with its steps written out: LLVM stops unrolling such a loop from six blocks on, and
  a loop indexes the power tables by a variable, which copies them to the stack for every block. Eight tail blocks and the lengths block are nine, which is why `AESGCM.init` keeps
  nine powers of H. The AAD's remainder is hashed the same way.
- **A partial block by overlapping loads.** `loadPaddedWords` reads 1 to 15 bytes without reading past them: two
  overlapping 8-byte loads for 8 or more, two 4-byte loads for 4 to 7, bytes below that, each shifted into place. Inserting
  bytes into a vector one at a time is a chain of dependent lane inserts, which would make a 13-byte TLS header cost more
  than a block's GHASH. One to three bytes take no loop either: the first, the middle, and the last byte, ORed into
  place (they coincide for one and two bytes). One bounds check covers all the loads; checked, each cost four
  instructions.<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift, doc comment of loadPaddedWords ("Inserting the bytes into a vector one at a time was a chain of dependent lane inserts: a 13-byte TLS header cost more than a block's GHASH"; "One bounds check for all the loads (each checked load cost four instructions)"), the 1-to-3-byte branch; LESSONS.md "Inserting bytes into a vector one at a time is a dependent chain" -->
The rest of the tail path:

- **A partial block out by at most four stores.** The tail's ciphertext is the padded load XORed with the keystream, as
  two words, and `storePartialWords` writes it by the bits of the byte count: an 8-byte store if bit 3 is set, then 4, 2,
  and 1, each of the words shifted down for the next, and nothing past the message. Byte by byte, a 15-byte tail takes 15
  loads, XORs, and stores. Counter mode's and ChaCha20's partial blocks use the same pair (`xorPartialBlock`: one padded load, two XORs,
  at most four stores), and a stream resumed mid-block finishes its pending keystream out of line, in the same form.
- **GHASH fed from registers.** `seal` keeps the tail's ciphertext blocks in an `InlineArray<9, SIMD2<UInt64>>` as
  `sealTail` makes them, adds the lengths block, and hands the array to `absorbAggregated`, so the blocks just stored
  are not loaded again from memory.
- **The counters by lane adds.** GCM's counter is always big-endian 32 bits, so `tailKeystream` byte-swaps the counter's
  words to native once and makes each block's counter by a lane add on them, as the batches do, instead of
  `AES.Counter.next()`'s layout switch and memory round trip (31 instructions a block). Slots past the blocks the tail
  needs encrypt counters that are never used.<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift storePartialWords, xorPartialBlock (doc comments: "(Byte by byte, a 15-byte tail took 15 loads, XORs, and stores.)"; "Counter mode's and ChaCha20's partial blocks"), seal's tail ("The ciphertext's blocks go to GHASH from registers, not reloaded from where they were just stored"), tailKeystream doc comment ("a lane add on its words byte-swapped to native … 31 instructions a block"); AES.swift finishPending; CryptoComparison/RESULTS.md "2026-12-05: the M3 Ultra benchmark pass" -->
- **Guard pages for over-reads.** A padded load that reads past the message and masks the extra gives correct results; a
  guard band of bytes in an array, compared after the call, can't see it. A test seals and opens in place flush
  against an inaccessible page on either side (`mmap`, `PROT_NONE`): messages of 0 to 300 bytes for AES-GCM (128-, 192-,
  and 256-bit keys) and 0 to 600 bytes for ChaCha20-Poly1305, each with a fixed list of AAD lengths. Counter mode has its
  own test, in place and out of place, over three pieces and three counter layouts. It faults on an over-read that every result check passes.<!-- src: Bytes/Tests/BytesCryptoTests/GuardPageTests.swift header, `checkAtPageEdges` calls (`lengths: 0...300`, `0...600`, `aadLengths:` lists) and the counter-mode test; LESSONS.md "A benchmark pass on the M3 Ultra" ("Guard pages (`mmap`, `PROT_NONE` either side) catch over-reads a guard band in an array can't … gave correct results and died only there") -->

```swift
// loadPaddedWords, abridged to the 8-to-15-byte case
precondition(offset >= 0 && count >= 1 && count <= bytes.byteCount &- offset, "A partial block past the bytes")
// Unsafe (each load): unchecked. Safe: every load is within the `count` bytes from `offset`, checked above.
low = UInt64(littleEndian: unsafe bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: UInt64.self))
// Bytes count − 8 … count − 1; the first 16 − count of them are low's again, shifted out.
let last = UInt64(littleEndian: unsafe bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: offset &+ count &- 8, as: UInt64.self))
high = count == 8 ? 0 : last &>> UInt64(truncatingIfNeeded: 8 &* (16 &- count))
```

Overlapping loads are the same idea as [OPTIMIZATION.md's odd widths](OPTIMIZATION.md#odd-widths-from-overlapping-loads),
applied to a block's padding. Poly1305 uses the same function for its last block.

**Measured.** On the M3 Ultra, cycles per call with the tail's aggregation as a loop and with its steps written out
(AES-128):

| Bytes | Open, cycles | Seal, cycles |
|---|---|---|
| 16 | 103 → 78 | 82 → 79 |
| 64 | 113 → 96 | 94 → 93 |
| 80 | 228 → 101 | 217 → 95 |
| 127 | 344 → 137 | 319 → 115 |
| 1,350 (a TLS record) | 806 → 682 | 802 → 665 |
<!-- src: Bytes/Benchmarks/RESULTS.md "AES-GCM's tail: nine steps written out, not a loop" -->

**When not to.** This is the only path under 128 bytes; there is nothing to choose. The lesson that carries over: at
short sizes, look for chains, mispredicted exits, and memory traffic in the listing before counting instructions
([FOUNDATIONS §1.5](FOUNDATIONS.md#15-branches-prediction-and-mispredicts)).


#### 3.2.5 Round keys and powers at constant indices

**The problem.** The short path runs `AES.encryptBlocks` over the rounds and `absorbAggregated` over the blocks. Written
as loops reading `roundKeys[round]` and `powers[count − 1 − index]`, both index stored `InlineArray`s by a variable, and
the compiled code copies the whole round-key array to the stack around every round (7 `ldp` and 7 `stp` a round) and both
power tables for every block hashed (17 `ldp`, 16 `stp` a block): about 320 extra loads and stores on a 64-byte seal.
<!-- src: AES.swift, doc comment of encryptBlocks; AESGCM.swift, doc comment of aggregate -->


**Why the compiler behaves so.** A variable index into an `InlineArray` stored in a struct is an access LLVM does not
turn into a register pick: here it copied the whole array to the stack (the `ldp`/`stp` pairs) and loaded the element
from the copy. Each copy's loads then wait on its own stores, so the cost is store-to-load forwarding on every round, far more cycles than the extra
instructions suggest. Two obvious fixes do not work: a local copy (`let keys = roundKeys`) is merged back by LLVM, and
going through the array's `span` copies the whole struct with `memcpy`. Only constant indices remove the copies.<!-- src: LESSONS.md "A stored `InlineArray` indexed by a variable is copied to the stack for the access" (2026-11-29); CryptoComparison/RESULTS.md "Round 2 in detail", step 1 ("Only constant indices remove them") -->
`batches12` (§3.1) is written around the same behavior.

**The technique.** Read the table at constant indices, and switch on the count once:

```swift
// AES.encryptBlocks
let k0 = roundKeys[0], k1 = roundKeys[1], k2 = roundKeys[2], k3 = roundKeys[3], k4 = roundKeys[4]
let k5 = roundKeys[5], k6 = roundKeys[6], k7 = roundKeys[7], k8 = roundKeys[8], k9 = roundKeys[9]
let k10 = roundKeys[10], k11 = roundKeys[11], k12 = roundKeys[12], k13 = roundKeys[13], k14 = roundKeys[14]
AES.round(&blocks, k0)
…
AES.round(&blocks, k8)
switch rounds {
case 10:
    AES.lastRound(&blocks, k9, k10)
case 12:
    AES.round(&blocks, k9)
    AES.round(&blocks, k10)
    AES.lastRound(&blocks, k11, k12)
default:
    …
}
```

`encrypt(_:)` is a one-block pass of `encryptBlocks`. For GHASH, `absorbAggregated` switches on the block count into
`aggregate(_:hash:of:)`, an `@inline(__always)` function with nine steps written out, each guarded by `index < count`,
which folds where the count is a constant, so every `powers[count − 1 − index]` is a constant index:

```swift
// AESGCM.absorbAggregated
switch count {
case 1: aggregate(blocks, hash: hash, of: 1)
case 2: aggregate(blocks, hash: hash, of: 2)
…
default: aggregate(blocks, hash: hash, of: 9)
}
```

The seal's keystream pass then loads the round keys once, at fixed offsets from `self`, and its rounds run on registers
with no store between them:

```asm
// AESGCM.seal(_:nonce:authenticating:), the keystream pass for up to 16 bytes of data
// x20 = self (the AESGCM value, which holds the round-key schedule); v20 = J₀ (the first counter block's state),
// v19 = the second counter block's state; v4-v7, v16-v18, v3, v0, v2, v1 = the eleven round keys (AES-128).
// ldp loads two registers from consecutive addresses; [x20, #0x20] is the address x20 + 0x20 (no register changes).
ca1c: ldp        q4, q5, [x20]             // round keys 0 and 1: 32 bytes from the start of the schedule
ca20: ldp        q6, q7, [x20, #0x20]      // keys 2 and 3, at constant offsets from self
ca24: ldp        q16, q17, [x20, #0x40]    // keys 4 and 5
ca28: ldp        q18, q3, [x20, #0x60]     // keys 6 and 7
ca2c: ldp        q0, q2, [x20, #0x80]      // keys 8 and 9
ca30: ldr        q1, [x20, #0xa0]          // key 10, the last
ca34: ldr        x10, [x20, #0xf0]         // the round count, into a general register (x10)
ca38: ldp        q20, q19, [sp]            // the two counter blocks, built on the stack above
ca3c: aese.16b   v20, v4                   // block J₀, round 1: AddRoundKey, SubBytes, ShiftRows
ca40: aesmc.16b  v20, v20                  // MixColumns
ca44: aese.16b   v19, v4                   // the other block, round 1: the same key, an independent chain
ca48: aesmc.16b  v19, v19                  // its MixColumns
ca4c: aese.16b   v20, v5                   // J₀, round 2, with key 1
ca50: aesmc.16b  v20, v20                  // its MixColumns; the rounds go on with no store to the stack between
```
<!-- src: BytesCrypto.o (release, Swift 6.4.4), AESGCM.seal(_:nonce:authenticating:), 0xca1c–0xca50 -->


**Measured** (M1 Max, per operation, the variable indices against constant ones):

| Operation | Instructions | Cycles |
|---|---:|---:|
| AES-128-GCM seal, empty message | 850 → 546 | 255 → 100 |
| seal, 64 bytes | 1,238 → 769 | 411 → 141 |
| seal, 1,350 bytes | 5,316 → 4,802 | 1,245 → 983 |
<!-- src: CryptoComparison/RESULTS.md "Round 2 in detail", CryptoTiming table -->

At 64 bytes, instructions fall 38% and cycles 66%: the copies cost far more in cycles than in instructions.


**When not to.** A table read once, outside any loop, costs one copy at most: the constant-index form pays where the
read sits inside a loop over rounds or blocks. And the `switch` grows code by one specialization per case, so it suits
small, fixed counts: three key sizes, nine block counts. The check is in the listing: `ldp`/`stp` pairs of q-registers
around each round mean the table is going through memory.

#### 3.2.6 The key schedule's SubWord on `aese`

ARM has no key-expansion instruction, but the key schedule's SubWord (each byte of a word through the S-box) is what `aese`
computes. With the instructions, `AES.subWord` puts the word in all four columns of a register and runs `aese` with a zero
round key: SubBytes on every byte, and ShiftRows, which moves bytes between columns, changes nothing when the columns are
equal. That is about ten instructions a word, against about 600 for the arithmetic S-box (the field inversion and affine map on
sixteen lanes, constant time), with which a 128-bit key's schedule takes 7,269 instructions. Portable builds use the
arithmetic S-box here, where `aese` doesn't exist.<!-- src: Bytes/Sources/BytesCrypto/AES.swift subWord doc comment ("About ten instructions a word; the arithmetic S-box below took about 600 (a 128-bit key schedule 7,269 instructions)") and the file header; CryptoComparison/RESULTS.md "2026-12-05: the M3 Ultra benchmark pass" ("the AES key schedule's SubWord on `aese`") -->

### 3.3 ChaCha20: eight blocks across lanes, and the three short paths

#### The problem

A ChaCha20 quarter round is twelve dependent steps: add, XOR, rotate, four times
([CRYPTO-FOUNDATIONS §4.4](CRYPTO-FOUNDATIONS.md#44-chacha20-add-rotate-xor)). A block's four column quarter rounds are
independent of each other, and so are its four diagonal ones, but every block is independent of every other. Four
blocks in `SIMD4<UInt32>` lanes give four chains, which keep the vector pipes only half busy.<!-- src: Bytes/Benchmarks/RESULTS.md "ChaCha20-Poly1305 against CryptoKit (µs per iteration; `pipe-1` → `final-1`)" (2026-11-15 section, M3 Ultra), first bullet ("four blocks are four dependent quarter-round chains and leave half the vector pipes idle") -->

#### The technique

One block per lane, sixteen state-word vectors, and eight lanes. `ChaCha20.xor` holds word w of blocks 0 to 7 in one
`SIMD8<UInt32>` (two registers), so each step of the quarter round is one vector instruction for all eight blocks, and
the sixteen words fill all 32 vector registers. The constants and the key are splatted again at the end of the rounds
instead of being kept in registers:

```swift
// ChaCha20.xor: the eight-block loop's start and its first steps
let counters = SIMD8(repeating: blockCounter) &+ eightLanes
var x0 = SIMD8(repeating: c.0), x1 = SIMD8(repeating: c.1), x2 = SIMD8(repeating: c.2), x3 = SIMD8(repeating: c.3)
var x4 = SIMD8(repeating: key[0]), x5 = SIMD8(repeating: key[1]), x6 = SIMD8(repeating: key[2]), x7 = SIMD8(repeating: key[3])
var x8 = SIMD8(repeating: key[4]), x9 = SIMD8(repeating: key[5]), x10 = SIMD8(repeating: key[6]), x11 = SIMD8(repeating: key[7])
var x12 = counters, x13 = SIMD8(repeating: nonce.0), x14 = SIMD8(repeating: nonce.1), x15 = SIMD8(repeating: nonce.2)
for _ in 0..<10 {
    x0 &+= x4; x12 ^= x0; x12 = rotate(x12, 16); x8 &+= x12; x4 ^= x8; x4 = rotate(x4, 12)
    x0 &+= x4; x12 ^= x0; x12 = rotate(x12, 8); x8 &+= x12; x4 ^= x8; x4 = rotate(x4, 7)
    …
}
```

The rotations compile to `shl` and `usra` (shift left, then shift right and accumulate), and the rotation by 16 to one
`rev32.8h`. At the end, lane b of word w is word w of block b, so `xorTransposed` transposes each group of four words
with constant lane picks (`zip`/`trn`) and XORs each block's 16 bytes at its own offset. After the last whole 512
bytes, a remainder of 256 bytes or more takes one pass of the same code on `SIMD4<UInt32>`, four blocks, and what is
left, under 256 bytes, one more four-block pass (`blocks4`). Our build check requires `add`, `eor`, `usra`, and `rev32`
in `ChaCha20.xor`'s vector loops and forbids calls.<!-- src: Bytes/codegen-gates.tsv, row "ChaCha20\.xor\(	vector128,add,eor,usra,rev32	bl,blr" -->

The four-block pass in the machine code, one quarter round on four blocks interleaved with the start of the next:

```asm
// ChaCha20Poly1305.seal, the four-block pass (122 instructions a double round)
// Each v register holds one of ChaCha20's 16 state words for four blocks at once (four 32-bit lanes, suffix .4s),
// so one instruction advances all four blocks. The ARX steps, as the listing shows them:
//   add.4s: a += b      eor.16b: d ^= a (bitwise, so the lane width does not matter)      rotation left by n:
//   shl.4s #n then usra.4s #(32 - n) (shift left, then shift right and accumulate: the two halves ORed together),
//   except the rotation by 16, which is one rev32.8h (swap the two 16-bit halves of each 32-bit lane).
// The compiler interleaves the quarter rounds, so the registers do not follow one quarter round in order.
25648: add.4s     v25, v25, v9         // a += b on four blocks (one quarter round)
2564c: add.4s     v28, v28, v21        // the same step of another quarter round
25650: add.4s     v31, v31, v30        // and another
25654: add.4s     v11, v8, v22         // and another
25658: eor.16b    v23, v31, v23        // d ^= a
2565c: rev32.8h   v23, v23             // d <<<= 16: swap the 16-bit halves of every 32-bit lane
25660: add.4s     v26, v23, v26        // c += d
25664: eor.16b    v27, v28, v27        // d ^= a, for another quarter round
25668: rev32.8h   v12, v27             // its rotation by 16, written to a new register
2566c: add.4s     v10, v12, v10        // its c += d
25670: eor.16b    v27, v26, v30        // b ^= c
25674: shl.4s     v30, v27, #0xc       // b <<<= 12, first half: shift left by 12 (0xc)
25678: usra.4s    v30, v27, #0x14      // second half: shift right by 20 (0x14) and add in; together a rotation
2567c: add.4s     v31, v30, v31        // a += b
25680: eor.16b    v27, v31, v23        // d ^= a
25684: shl.4s     v23, v27, #0x8       // d <<<= 8: shift left by 8
25688: usra.4s    v23, v27, #0x18      // and shift right by 24 (0x18), accumulating
2568c: add.4s     v26, v23, v26        // c += d
25690: eor.16b    v30, v26, v30        // b ^= c
25694: shl.4s     v27, v30, #0x7       // b <<<= 7: shift left by 7
25698: usra.4s    v27, v30, #0x19      // and shift right by 25 (0x19), accumulating
```

The eight-block double round is 261 instructions: 64 `add.4s`, 64 `eor.16b`, 48 `shl.4s`, 48 `usra.4s`, and 16
`rev32.8h`, twice the four-block pass's work, and 21 others, 15 of them loads and stores: with the state in all 32
registers, the temporaries of the rotations do not all fit, and the loop spills.<!-- src: BytesCrypto.o (release, Swift 6.4.4): ChaCha20.seal(_:key:counter:nonce:mac:) 0x27bec–0x27ffc, 261 instructions; ChaCha20Poly1305.seal 0x25648–0x2582c, 122 -->
The lane layout and the transpose are drawn in [CRYPTO-FOUNDATIONS §4.4](CRYPTO-FOUNDATIONS.md#44-chacha20-add-rotate-xor)
(figure `cf-chacha`) and [§8.5](CRYPTO-FOUNDATIONS.md#85-neon-for-arx-chacha20-across-lanes).

#### Measured

Eight blocks seal 1 MB at 1.34 GB/s where four reach 1.00 GB/s (M3 Ultra).<!-- src: Bytes/Benchmarks/RESULTS.md "ChaCha20-Poly1305 against CryptoKit (µs per iteration; `pipe-1` → `final-1`)" (2026-11-15 section, M3 Ultra), first bullet ("ChaCha20 eight blocks at a time (`SIMD8<UInt32>`, all 32 NEON registers …) 1.00 → 1.34") -->

**Rejected: ChaCha20's rotate by 8 as `tbl`.** A byte shuffle is one instruction where `shl` + `usra` is two. But the
eight-block state already fills the 32 registers, so the shuffle's index vector is rebuilt every round (`dup`, `mov.b`,
`zip1`): in a trial, the double round grew from 264 to 323 instructions.<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-18, crypto in Swift …" (M3 Ultra), "Tried and reverted: ChaCha20's rotate by 8 as a `tbl` (double round 264 → 323 instructions: the table's register forced spills)"; Bytes/Sources/BytesCrypto/ChaCha20Poly1305.swift, comment before `rotate(_: SIMD8<UInt32>, _:)` -->
An instruction that needs a register costs more than its own slot when there is no register left.

#### The paths by size

Eight blocks need 512 bytes. A short message pays for every block it computes and does not use, and for the length of
the chain that computes them. `ChaCha20Poly1305.seal` and `open` choose by size:

| Message | Poly1305 key (block 0) | Keystream (blocks 1…) | Authentication |
|---|---|---|---|
| empty | `ChaCha20.keyBlock`: scalar, one block | none | the AAD and lengths only |
| 1–192 bytes | `ChaCha20.blocks4` with counter 0: one four-block vector pass gives the key and blocks 1–3 | from the same pass | open: before decrypting |
| 193–511 bytes | `keyBlock` | `xorShort`: one four-block pass up to 256 bytes, else `ChaCha20.xor` | open: before decrypting; not stitched |
| 512 bytes and up | `keyBlock` | the stitched eight-block loop (§3.4), then the rest | stitched; open restores on a forgery |
<!-- src: Bytes/Sources/BytesCrypto/ChaCha20Poly1305.swift: ChaCha20Poly1305.seal and open (count 1…192: blocks4 with counter 0; else keyBlock, then xorShort below 512 bytes or ChaCha20.seal/open from 512), xorShort (blocks4 up to 256 bytes, else ChaCha20.xor) -->

```mermaid
flowchart TD
    A["message length"] --> B{"empty?"}
    B -->|yes| C["keyBlock: scalar key block"]
    B -->|no| D{"1 to 192 bytes?"}
    D -->|yes| E["blocks4: key and keystream in one 4-block pass"]
    D -->|no| F["keyBlock"]
    F --> G{"512 bytes or more?"}
    G -->|no| H["xorShort, Poly1305 apart"]
    G -->|yes| I["stitched 8-block loop"]
```

Two observations drive the table:

- **The shortest chain wins at the shortest sizes.** `keyBlock` computes one block in scalar code: four independent
  quarter rounds of 1-cycle operations (98 instructions a double round: 32 `add`, 32 `eor`, 32 `ror`). One block from the
  four-lane vector pass is one chain of 2- and 3-cycle vector operations. For an empty message the scalar block wins; from
  16 bytes on, the vector pass wins, because it also makes the keystream.<!-- src: LESSONS.md "At short sizes, the shortest chain wins, not the fewest instructions"; Tools/loops listings/BytesCrypto.o: "specialized static ChaCha20.keyBlock(key:counter:nonce:)" loop 1, 98 instructions, "32 add, 32 eor, 32 ror" -->
- **One pass for the key and the keystream.** Computed one block at a time in scalar code, a 64-byte seal runs five
  blocks' rounds in series. `blocks4` with counter 0 makes the Poly1305 key and blocks 1 to 3 in one four-lane pass, enough for 192 bytes.

#### Measured at short sizes

An empty message seals in 0.183 µs with the scalar key block and in 0.295 µs when the key comes from a vector
pass.<!-- src: Bytes/Sources/BytesCrypto/ChaCha20Poly1305.swift, doc comment of ChaCha20.keyBlock ("an empty message sealed in 0.183 µs with this, 0.295 with the key from a vector pass") -->

#### The fixed calls inlined

**The problem.** `@inline(__always)` alone leaves `ChaCha20Poly1305.seal` calling `Poly1305.blocks(_:)` out of line
three times, and `Poly1305.lengths` and `Poly1305.tag()` too. A `place` function nested in `blocks4` that captures a
`var` costs a `swift_beginAccess` call on every message of 1 to 511 bytes. Each is a fixed cost a message, which at 64
bytes is a large share.<!-- src: Tools/calls listings/BytesCrypto.o 'ChaCha20Poly1305\.seal\(_:nonce:authenticating:\)' (object before the fix): call 3 Poly1305.blocks(_:), call 2 Poly1305.lengths(aad:ciphertext:), call 1 Poly1305.tag(), call 2 _swift_beginAccess; CryptoComparison/RESULTS.md "Round 2 in detail", "Step 3, ChaCha20-Poly1305's fixed costs" -->

**Why.** `@inline(__always)` is a hint the SIL inliner may decline when the caller has grown past its limit; here it
declines three times in one function. A nested function that captures a `var` makes the variable an access the compiler
checks dynamically.<!-- src: LESSONS.md "`@inline(__always)` on a function a caller grew past was ignored three times in one function" -->
[OPTIMIZATION.md §5](OPTIMIZATION.md#5-inlining-and-specialization) has the inliner's limits.

**The technique.** `Poly1305.blocks` is `@inline(always)`, which is not a hint, and has no capturing nested function (it
calls the static `absorb` with the locals); `lengths` and `tag` are `@inline(__always)`; `place` is a static function
taking the array `inout`:

```swift
// Poly1305
/// `@inline(always)`: with `@inline(__always)` the SIL inliner left three calls to it in
/// `ChaCha20Poly1305.seal`, a fixed cost on every short message.
@inline(always)
mutating func blocks(_ data: RawSpan) {
```

The result is a `seal` that calls no Poly1305 function and no `swift_beginAccess`: its only calls are `keyBlock`,
`ChaCha20.seal`, `ChaCha20.xor`, and the stack guard, and the 31-instruction Poly1305 loop appears in it four times,
inlined.<!-- src: Tools/calls listings/BytesCrypto-r2.o 'ChaCha20Poly1305\.(seal|open)\(_:nonce:authenticating:' (FILE form): seal calls ___stack_chk_fail, specialized static ChaCha20.keyBlock, static ChaCha20.seal, static ChaCha20.xor; Tools/loops listings/BytesCrypto.o ChaCha20Poly1305.seal(_:nonce:authenticating:): four 31-instruction loops -->

**Measured** (M1 Max, our timing driver, the two builds alternated):

| Operation | Instructions before → after | Cycles before → after |
|---|---:|---:|
| Seal, 0 bytes | 1,520 → 1,441 | 376 → 364 |
| Seal, 64 bytes | 2,356 → 2,097 | 980 → 912 (−7%) |
| Seal, 1,350 bytes | 13,957 → 13,707 | 4,432 → 4,354 |
<!-- src: CryptoComparison/RESULTS.md "Round 2 in detail", CryptoTiming table, rows chacha-seal-0, chacha-seal-64, chacha-seal-1350 (M1 Max, idle, 20,000 iterations) -->

Against BoringSSL (M1 Max, p50), with the carry change of §3.4 ("Carries that became branches") also in:

| Row | Bytes | BoringSSL | Bytes ÷ BoringSSL |
|---|---:|---:|---:|
| ChaCha20-Poly1305 seal 0 / 16 / 64 B | 157 / 278 / 305 ns | 209 / 221 / 258 ns | 0.75 / 1.26 / 1.18 |
| ChaCha20-Poly1305 seal 1,350 / 1,373 B | 1,358 / 1,371 ns | 1,034 / 1,042 ns | 1.31 / 1.32 |
| ChaCha20-Poly1305 open 0 / 16 / 64 B | 136 / 284 / 311 ns | 223 / 237 / 252 ns | 0.61 / 1.20 / 1.23 |
| ChaCha20-Poly1305 open 1,350 / 1,373 B | 1,200 / 1,214 ns | 1,190 / 1,204 ns | 1.01 / 1.01 |
<!-- src: CryptoComparison/RESULTS.md "2026-11-29: round 2 …", paragraph "Poly1305's carries without branches" (baseline `cmp-round2-chacha`); every cell read with Tools/bench-table CryptoComparison --metric 'Time \(wall clock\)' --filter '^ChaCha20-Poly1305 (seal|open) (0|16|64|1,?350|1,?373) B: (Bytes|BoringSSL)' cmp-round2-chacha (µs, shown here in ns) -->

The calls are a small share of the gap. Seal at 16 to 1,373 bytes is still 1.18 to 1.32 times BoringSSL and open at 16
and 64 bytes 1.20 and 1.23; open at 1,350 bytes is level. The rest is the four-block vector pass's latency.<!-- src: CryptoComparison/RESULTS.md "2026-11-29: round 2", "What's left, with the cause known" -->
**When not to:** `@inline(always)` forces the body into every caller, so keep it for small functions on fixed-cost
paths, and check the object for the call (`xcrun objdump -d` shows each `bl`): a declined hint leaves no warning.

#### When not to

More lanes do not help a message with fewer blocks than lanes: below 192 bytes the four-block pass, and for an empty
message the scalar block. The eight-block loop is for 512 bytes and more.

### 3.4 Poly1305: limbs, and stitching with ChaCha20

#### The problem

Poly1305 computes h ← (h + block)·r mod 2¹³⁰ − 5 for each 16-byte block ([CRYPTO-FOUNDATIONS
§4.5](CRYPTO-FOUNDATIONS.md#45-poly1305-the-field-2--5)): one chain of multiplications on the integer units. Run after
ChaCha20's vector pass, it leaves the vector pipes idle; run during it, it needs instructions that interleave with
ChaCha20's.

#### Limbs: fewer, wider products

`Poly1305` keeps h in radix 2⁶⁴: two 64-bit limbs and a few bits more (`h0`, `h1`, `h2`), as OpenSSL's 64-bit code
does. A block is four 64 × 64 → 128-bit products and two 64-bit ones. Clamping zeroes r1's two low bits, so the
products that pass 2¹³⁰ fold back exactly as r1 + (r1 >> 2) (`s1`):

```swift
// Poly1305.absorb
// h × r, folding the products past 2^130 back (2^130 ≡ 5).
let d0 = UInt128(a0) &* UInt128(r0) &+ UInt128(b1) &* UInt128(s1)
let d1 = UInt128(a0) &* UInt128(r1) &+ UInt128(b1) &* UInt128(r0) &+ UInt128(h2 &* s1) &+ (d0 &>> 64)
let top = h2 &* r0 &+ UInt64(truncatingIfNeeded: d1 &>> 64)
// Partial reduction: top × 2^128 = (top >> 2) × 2^130 + (top & 3) × 2^128, and 2^130 ≡ 5.
let fold = (top &>> 2) &+ (top & ~3)
```

With 44-bit limbs (poly1305-donna-64) a block takes nine 128-bit products. Moving to radix 2⁶⁴ took our loop from 56 to 43
instructions per 16 bytes and sealing 1 MB from 1.34 to 1.50 GB/s (M3 Ultra).<!-- src: Bytes/Benchmarks/RESULTS.md "ChaCha20-Poly1305 against CryptoKit (µs per iteration; `pipe-1` → `final-1`)" (2026-11-15 section, M3 Ultra), first bullet ("Poly1305 in radix 2^64 … 56 to 43 instructions per 16 bytes) 1.34 → 1.50") -->
The current build compiles the loop to 31 instructions, in each of the four copies inlined into `ChaCha20Poly1305.seal` (§3.3,
"The fixed calls inlined"): six `mul`, four `umulh`, and the carries in `adds`/`adc`:

```asm
// ChaCha20Poly1305.seal, a Poly1305 block: the products
// x11, x12, x13 = the accumulator's limbs h0, h1, h2 (after adding the block); x8 = r0, x10 = r1, x9 = s1.
// A 64 × 64 -> 128-bit product is two instructions: mul gives the low 64 bits, umulh the high 64 bits.
// adds adds and sets the carry flag; adc adds the carry flag in, so an adds/adc pair is a 128-bit addition.
24db0: umulh      x16, x11, x8         // high half of h0 × r0
24db4: mul        x17, x11, x8         // low half of h0 × r0
24db8: umulh      x0, x12, x9          // high half of h1 × s1
24dbc: mul        x1, x12, x9          // low half of h1 × s1
24dc0: adds       x17, x1, x17         // d0 = h0 × r0 + h1 × s1, low words: sets the carry flag
24dc4: adc        x16, x0, x16         // high words plus the carry: d0 is now the 128-bit pair x16:x17
24dc8: umulh      x0, x11, x10         // high half of h0 × r1
24dcc: mul        x11, x11, x10        // low half of h0 × r1 (overwrites h0, whose last use this is)
24dd0: umulh      x1, x12, x8          // high half of h1 × r0
24dd4: mul        x12, x12, x8         // low half of h1 × r0 (overwrites h1)
24dd8: adds       x11, x12, x11        // h0 × r1 + h1 × r0, low words, carry set
24ddc: adc        x12, x1, x0          // high words plus carry: the 128-bit pair x12:x11 (part of d1)
24de0: mul        x0, x13, x9          // h2 × s1: only 64 bits are needed (h2 is a few bits), so no umulh
```
<!-- src: BytesCrypto.o (release, Swift 6.4.4), ChaCha20Poly1305.seal(_:nonce:authenticating:), loop 0x24da0–0x24e18, 31 instructions; 0x24db0–0x24de0 -->

Three smaller choices keep the loop at that size. The accumulator lives in locals inside `blocks(_:)` and the stitched
loop, so it stays in registers. Whole blocks are read through a typed view, `data.chunks(of: InlineArray<16,
UInt8>.self)`, each block two words by `bitCast`, with no check inside a block ([OPTIMIZATION.md, typed spans of
blocks](OPTIMIZATION.md#typed-spans-of-blocks-one-bounds-check-for-the-whole-loop)). The last partial block comes from
`loadPaddedWords` (3.2.4).

#### Carries that became branches

**The problem.** Written with `Bool` carries, the same loop's partial reduction compiles, in this inlined copy, to
branches:

```asm
// ChaCha20Poly1305.seal built from the `Bool`-carry source: the end of a block
// x12, x13, x11 = the accumulator's limbs h0, h1, h2. adds sets the flags (including carry); a following b.lo
// reads them: "lo" means the carry flag is clear, so b.lo jumps when the addition did NOT carry.
// 0x14228 is the start of the loop (the next block), so the no-carry path loops back from here.
142bc: adds       x12, x0, x12         // h0 += the folded top bits; the carry flag says whether it wrapped
142c0: b.lo       0x14228              // no carry: back to the top of the loop. A branch on secret data
142c4: adds       x13, x13, #0x1       // carry: add 1 to h1 and set the flags again
142c8: b.lo       0x14228              // no second carry: back to the top of the loop
142cc: add        x11, x11, #0x1       // second carry: add 1 to h2
```
<!-- src: listings/chacha-seal.txt, loop 3, 0x142bc–0x142cc (Xcode 27.3, Swift 6.4.4) -->

`adds` adds the folded top bits into the low limb, and `b.lo` jumps on "no carry"; only when a carry occurs does the
code go on to add it into the next limb and, on a second carry, into `h2`. The accumulator h depends on the secret r, so
whether these branches are taken depends on secret state, and so can the code's timing. The whole-block loop has them,
and so does every place `lengths` and `tag` are inlined.<!-- src: CryptoComparison/RESULTS.md "2026-11-29: round 2", paragraph "Poly1305's carries without branches"; "Round 2 in detail", "The code review's fixes" -->
§4 states the rule this breaks: no branch on secret data ([§4.1](#41-the-rules-in-the-sources)).

**Why the compiler does it.** The carries are `Bool`s turned into integers, `c ? 1 : 0`:

```swift
// Poly1305.absorb with Bool carries: what we do not write
let (a0, c0) = h0.addingReportingOverflow(t0)
let (a1, c1) = h1.addingReportingOverflow(t1)
let (b1, c2) = a1.addingReportingOverflow(c0 ? 1 : 0)
h2 &+= 1 &+ (c1 ? 1 : 0) &+ (c2 ? 1 : 0)
…
let (e0, c3) = UInt64(truncatingIfNeeded: d0).addingReportingOverflow(fold)
let (e1, c4) = UInt64(truncatingIfNeeded: d1).addingReportingOverflow(c3 ? 1 : 0)
h2 &+= c4 ? 1 : 0
```

Swift makes no promise about how a `Bool` becomes an integer. LLVM compiles this source to `cset` (a flag copied into a
register, no branch) in some inlined copies and to `adds; b.lo` in others, depending on the code around each
copy.<!-- src: LESSONS.md "A carry written as a `Bool` can become a branch, depending on where it's inlined" -->
A branch the predictor gets right is cheaper than a serial data dependency, so the choice is reasonable for speed and
wrong for a secret.

**The technique.** Take every carry as the top word of a 128-bit sum, so it is data, never a `Bool`:

```swift
// Poly1305.absorb
let sum0 = UInt128(h0) &+ UInt128(t0)
let sum1 = UInt128(h1) &+ UInt128(t1) &+ (sum0 &>> 64)
let a0 = UInt64(truncatingIfNeeded: sum0), b1 = UInt64(truncatingIfNeeded: sum1)
h2 &+= 1 &+ UInt64(truncatingIfNeeded: sum1 &>> 64)
…
let e0 = UInt128(UInt64(truncatingIfNeeded: d0)) &+ UInt128(fold)
let e1 = UInt128(UInt64(truncatingIfNeeded: d1)) &+ (e0 &>> 64)
h0 = UInt64(truncatingIfNeeded: e0)
h1 = UInt64(truncatingIfNeeded: e1)
h2 &+= UInt64(truncatingIfNeeded: e1 &>> 64)
```

`tag()` takes its carries the same way and selects between h and h − p with a mask. The check is a list of the object's
conditional branches: in `ChaCha20Poly1305.seal` and `open` and in `ChaCha20.seal` and `open`, every `b.lo`/`b.hs`
tests a length or an offset, none is fed by an accumulator's `adds`.<!-- src: Bytes/Sources/BytesCrypto/ChaCha20Poly1305.swift, Poly1305.absorb and tag() (comments: "Every carry here is a 128-bit sum's top word, never a Bool"); CryptoComparison/RESULTS.md "2026-11-29: round 2", paragraph "Poly1305's carries without branches" -->
The block step adds the block with `adds`/`adcs`/`adc` and takes the partial reduction's carries with `adcs` and `cinc`;
the only branch is the loop's own:

```asm
// ChaCha20Poly1305.seal: a Poly1305 block step
// x11, x12, x13 = the accumulator's limbs h0, h1, h2; x14 = the cursor in the input; x15 = the pad bit (1);
// x22 = blocks left. adds/adcs/adc chain the carry flag through the limbs: the flag is the carry between them.
// adcs is adc that also sets the flags; xzr is the always-zero register, so adcs x12, x16, xzr only adds the carry.
24da0: ldp        x16, x17, [x14, #-0x8]  // the block's two 64-bit words (x14 points 8 bytes into the block)
24da4: adds       x11, x16, x11           // h0 += word 0, setting the carry flag
24da8: adcs       x12, x17, x12           // h1 += word 1 + carry, setting the carry flag again
24dac: adc        x13, x13, x15           // h2 += pad bit + carry
24db0: umulh      x16, x11, x8            // the products with r start (some instructions omitted)
…
24df8: and        x12, x11, #0xfffffffffffffffc  // x11 now holds the top word: clear its low two bits (top & ~3)
24dfc: add        x12, x12, x11, lsr #2           // plus top >> 2 (the operand's shift is part of the add): the fold
24e00: and        x13, x11, #0x3                  // h2 = top & 3: only two bits stay in the top limb
24e04: adds       x11, x17, x12                   // h0 = the product's low word + the fold: carry flag set
24e08: adcs       x12, x16, xzr                   // h1 = the next word + the carry (adding zero plus the flag)
24e0c: cinc       x13, x13, hs                    // h2 += 1 if the carry flag is set ("hs": carry set): no branch
24e10: add        x14, x14, #0x10                 // advance the cursor by 16 bytes, the next block
24e14: subs       x22, x22, #0x1                  // one fewer block; subs sets the flags
24e18: b.ne       0x24da0                         // loop while the count is not zero (reads the flags subs set)
```
<!-- src: BytesCrypto.o (release, Swift 6.4.4), ChaCha20Poly1305.seal(_:nonce:authenticating:), 0x24da0–0x24db0 and 0x24df8–0x24e18 -->

Compare 0x24e04–0x24e0c with the `adds; b.lo; adds; b.lo` above. Additions through `UInt128` compile to `adds`/`adcs`,
flags carried from one to the next with no branch.<!-- src: LESSONS.md "Borrows through UInt128's bit 127 compile badly" ("Additions through UInt128 compile fine (`adcs`)") -->

**The cost.** Constant time is not free here. On an M1 Max the empty seal takes 448 cycles against 378 with the
branches, the carry chains being serial where predicted branches let the core run ahead; the 64- and 1,350-byte seals
are faster, 894 and 4,273 cycles. Against BoringSSL the empty seal takes 157 ns, 20 ns more than with branches, and is
still ahead (0.75).<!-- src: CryptoComparison/RESULTS.md "Round 2 in detail", "The code review's fixes" ("the empty seal +70 cycles, 378 → 448, and 64 and 1,350 bytes faster, 894 and 4,273 cycles"); "2026-11-29: round 2", paragraph "Poly1305's carries without branches"; 137 ns: the same section's table (`cmp-round2-optimized`), 157 ns: `cmp-round2-chacha` -->

**The lesson.** Constant time is a property of the machine code, not of the source. Code that handles secret state needs
its branch list checked in every inlined copy, again whenever its inlining changes: inlining `lengths` and `tag` puts
three more such branches into `seal` ([§4.5](#45-reviewing-branches-and-table-loads-in-the-disassembly)).

**When not to.** On public data (RSA and ECDSA verification, §3.10 and §3.11) a predicted branch is the faster choice,
and nothing needs hiding.

#### Stitching

ChaCha20 and Poly1305 are independent: Poly1305 reads ciphertext, and ChaCha20 does not read the tag state. So
`ChaCha20.seal` and `ChaCha20.open` run Poly1305 blocks between the double rounds: three after each of the ten, two at
the end, 32 a 512-byte batch. Sealing authenticates the batch before the one being encrypted (its ciphertext exists only
once its XOR is done); opening authenticates the batch it decrypts, reading it during the rounds and writing it after
them, and XORs again on a forgery, as AES-GCM's open does (3.2.3).<!-- src: Bytes/Sources/BytesCrypto/ChaCha20Poly1305.swift, ChaCha20.xor(_:key:counter:nonce:authenticating:sealing:) doc comment and body; Bytes/Benchmarks/RESULTS.md "ChaCha20-Poly1305, stitched" (2026-11-17, M3 Ultra) -->

```swift
// ChaCha20.xor(_:key:counter:nonce:authenticating:sealing:), inside the ten double rounds
if stitched {
    // The batch's bytes are whole (512 of them), so every 16-byte load is in bounds.
    absorb(message.bytes, at: p)
    absorb(message.bytes, at: p &+ 16)
    absorb(message.bytes, at: p &+ 32)
    p &+= 48
}
```

`sealing` is a constant at each of the two `@inline(never)` wrappers, `ChaCha20.seal` and `ChaCha20.open`, so each gets
its own specialization ([OPTIMIZATION.md, specializing on a constant](OPTIMIZATION.md#specialize-on-a-constant-as-a-copy)).
[OPTIMIZATION.md §7](OPTIMIZATION.md#independent-chains-chacha20-and-poly1305) has the before-and-after code and its own
figure of the units; the figure below steps through one batch.

<!-- viz: co-chacha-stitch -->
One 512-byte batch, in steps of one double round (schematic). <!-- web -->The figure animates it as a data flow: the eight blocks'
state<!-- /web --><!-- book: The eight blocks' state --> streams into the vector pipes and out through the XOR to the output, while the Poly1305 blocks stream from the
batch's data (the previous batch's ciphertext when sealing, this batch's ciphertext before the XOR overwrites it when
opening) into the integer multiplier and its accumulator h. Stitched, three blocks of Poly1305 move with each double
round; as two passes, the multiplier waits for the whole ChaCha20 pass.

| | Vector pipes | Integer multiplier |
|---|---|---|
| Two passes | ten double rounds and the XOR, then idle | idle, then 32 Poly1305 blocks |
| Stitched | ten double rounds and the XOR | three Poly1305 blocks with each double round, two at the end: 32 |

Sealing hashes the previous batch's ciphertext; opening hashes this batch's before the XOR overwrites it. Measured, 1 MB,
on an M3 Ultra: 691–764 → 419–421 µs (−40%), 8.77 → 8.64 M instructions; the loop is the
261-instruction double round plus 94 for the three Poly1305 blocks.
<!-- /viz -->
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-17, the proposals pass …" (M3 Ultra), "Results, t0 → final" row "ChaCha20-Poly1305 seal 1 MB, time (interleaved A/B, 3 rounds)" and "ChaCha20-Poly1305, stitched"; current loop: BytesCrypto.o ChaCha20.seal(_:key:counter:nonce:mac:), 0x27be8–0x28174, 356 instructions, double round 0x27bec–0x27ffc 261 -->

#### Measured

| Row (M3 Ultra) | Two passes | Stitched | Change |
|---|---|---|---|
| ChaCha20-Poly1305 seal 1 MB, time (interleaved A/B, 3 rounds) | 691–764 µs | 419–421 µs | −40% (1.52 → 2.50 GB/s) |
| ChaCha20-Poly1305 seal 16 KB × 64, time | 717 µs | 433 µs | −40% |
| ChaCha20-Poly1305 seal 1 MB, instructions | 8.77 M | 8.64 M | −1.5% |
| Protecting TLS records in our MQTT socket client, time | 1,162 µs | 715 µs | −38% |
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-17, the proposals pass … (baselines `trk-t0` … `trk-final` …)" (M3 Ultra), "Results, t0 → final" rows; "ChaCha20-Poly1305, stitched" ("Instructions for 1 MB: 8.77 → 8.64 M; time −40%") -->

The instructions barely move and the time falls 40%: by instruction counts alone, stitching looks like a failure
([FOUNDATIONS §5.1](FOUNDATIONS.md#51-instructions-cycles-and-time)). On the same machine, sealing
1 MB takes 443 µs against CryptoKit's 1,241.<!-- src: Tools/bench-table BytesCompression --filter 'ChaCha20-Poly1305 seal 1 MB' m3-final (M3 Ultra): "ChaCha20-Poly1305 seal 1 MB (x1): Bytes" Time 443, ": CryptoKit" Time 1241 (µs) -->
On an M1 Max, ChaCha20-Poly1305 at 16 KB and 1 MB is ahead of every other implementation (with 0 bytes, 0.67 to 0.90
times the best).<!-- src: CryptoComparison/RESULTS.md "the final run" (M1 Max), Ahead paragraph -->

#### When not to

- **NEON Poly1305: not pursued.** Poly1305 in 26-bit limbs across vector lanes would compete with eight-block ChaCha20
  for the vector pipes, while the scalar chain runs in ChaCha20's shadow on units that are otherwise idle.<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-17 …", "Reverted or not done, with the measurement" row "NEON Poly1305" ("would compete with eight-block ChaCha20 for the vector pipes in the stitched loop", "not pursued") -->
- **Below 512 bytes.** The stitched loop's split tail costs 180 instructions more per 64-byte seal, so shorter messages
  take two passes.<!-- src: Bytes/Sources/BytesCrypto/ChaCha20Poly1305.swift, ChaCha20Poly1305.seal ("the stitched path's split tail cost 180 instructions more per 64-byte seal") -->
- **A chain with nothing to stitch it to.** scrypt's Salsa20/8 is one chain with no independent work beside it, and
  there the right form is scalar (§3.7).

Combining Poly1305 across cores, which needs rᴸ and a general product in 26-bit limbs because rᴸ is not clamped, is
[§6](#6-multi-core-parallelciphers-tls-lanes-scrypt-lanes).

### 3.5 SHA: hardware rounds, constants, and the register-assignment limit

#### Hardware rounds

On Apple silicon, `SHA256.compressWithInstructions` runs four rounds per `sha256h`/`sha256h2` pair and extends the
schedule four words per `sha256su0`/`sha256su1` ([CRYPTO-FOUNDATIONS §8.4](CRYPTO-FOUNDATIONS.md#84-sha-instructions);
the rounds themselves are [§5.2](CRYPTO-FOUNDATIONS.md#52-sha-256-schedule-rounds-and-sha-512s-pairing)). SHA-1 has the
same shape with `sha1c`/`sha1p`/`sha1m`/`sha1h`, and SHA-512 with `sha512h`/`sha512h2`, two rounds a pair. The whole
block is written out as sixteen calls of one `@inline(__always)` function, in a block function that the byte path and
PBKDF2's word loop (§3.6) share:

```swift
// SHA256.rounds
@inline(__always) func quad(_ w: SIMD4<UInt32>, _ c: SIMD4<UInt32>) {
    let wk = w &+ c
    let previous = current
    current = bytes_sha256h(current, currentEFGH, wk)
    currentEFGH = bytes_sha256h2(currentEFGH, previous, wk)
}
quad(w0, c.c0); w0 = bytes_sha256su1(bytes_sha256su0(w0, w1), w2, w3)
quad(w1, c.c1); w1 = bytes_sha256su1(bytes_sha256su0(w1, w2), w3, w0)
…
```

Two techniques give this loop its form:

- **Round constants as sixteen vector constants, loaded once.** `ConstantVectors` builds `c0` … `c15` from the table
  before the block loop. Built inside a loop from the table, with the schedule's conditional, the loop stays rolled: 5.5 M
  instructions a megabyte against 2.07 M (M3 Ultra), 2.8 times CryptoKit's.<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-18, crypto in Swift …" (M3 Ultra), "Along the way: … SHA-256 5.5 M → 2.07 M instructions (round constants as vector literals)"; Bytes/Sources/BytesCrypto/SHA.swift, doc comment of SHA256.ConstantVectors -->
- **Typed blocks.** `SHA.wholeBlocks(_:of:)` views the input as `Span<InlineArray<64, UInt8>>`: one bound for the loop,
  and each block read by `bitCast` with no check inside it. With four or eight checked loads a block, SHA-256's loop is
  126 instructions with 8 compares and 9 branches. With typed blocks it is 100 instructions, with the loop's own branches
  only.<!-- src: Bytes/Sources/BytesCrypto/SHA.swift, doc comment of SHA.wholeBlocks ("SHA-256's loop was 126 instructions with 8 compares and 9 branches"); listings/sha-instructions.txt, SHA256.compressWithInstructions loop 1, 100 instructions; CryptoComparison/RESULTS.md "2026-12-21: PBKDF2 word loop and MD5" (100 instructions unchanged) -->

SHA-512 needs one more: **state in structs, not captured variables.** State and schedule held in variables that
`@inline(__always)` nested functions mutate live in memory behind 12 `swift_beginAccess` calls a block. Structs with
mutating methods, `SHA512Pairs` and `SHA512Window`, fix it: the loop goes from 638 instructions to 519
([OPTIMIZATION.md §1](OPTIMIZATION.md#1-keep-hot-state-in-registers) has this example), and a loop condition that does
not test `byteCount - offset >= 128` saves 30 more. With the SHA-512 instructions, 1 MB takes 4.01 M instructions where
portable code takes 38 M, against CryptoKit's 4.34 M (M3 Ultra).<!-- src: Bytes/Benchmarks/RESULTS.md "Crypto cleanup (2026-11-19)" (M3 Ultra; p2crypto-before → p2crypto-after), table row "SHA-512 1 MB: Bytes" (38 M → 4.01 M, CryptoKit 4.34 M) and bullet "SHA-512/384 on ARM's SHA-512 instructions" (489 instructions a block; 12 `swift_beginAccess` calls; 519 / 638) -->
The SHA-512 loop is 462 instructions.<!-- src: BytesCrypto.o (release, Swift 6.4.4), SHA512Core.compressWithInstructions, 0xbd454–0xbdb88 -->

One quad of the SHA-256 loop:

```asm
// SHA256.compressWithInstructions, the block loop
// A quad is four SHA-256 rounds. v8 = the hash state half ABCD, v26 = the other half EFGH (each four 32-bit words);
// v29, v28, v27, v30 = sixteen words of the message schedule, four to a register; v3 = four round constants.
// The q9 and q26 in sha256h are the same registers as v9 and v26 viewed as 128-bit values: that is how the
// instruction's syntax writes them.
bcef4: add.4s       v31, v29, v3     // add the four constants to the four schedule words (the rounds' W + K)
bcef8: mov.16b      v9, v8           // copy ABCD: sha256h overwrites its first operand, but sha256h2 needs the old one
bcefc: sha256h.4s   q9, q26, v31     // four rounds on the copy: new ABCD in v9
bcf00: sha256h2.4s  q26, q8, v31     // the same rounds' EFGH half, from the old ABCD in v8: new EFGH in v26
bcf04: sha256su0.4s v29, v28         // message schedule, first part: the next four schedule words, into v29
bcf08: sha256su1.4s v29, v27, v30    // the schedule's second part, completing them
```

#### The limit: which register `sha256h` writes

**The problem.** SHA-256 over 1 MB takes 92.8 cycles a block against about 82 to 83 for the libraries, with fewer
instructions: 100 a block against BoringSSL's 116 (M1 Max).<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 5, the hashes" (M1 Max) -->
SHA-1, SHA-224, and SHA-256 at 1 MB are 1.07 to 1.13 times the best other implementation.<!-- src: CryptoComparison/RESULTS.md "the final run" (M1 Max), Behind row "SHA-1/224/256 1 MB (and HMACs)": 455–476 µs against 423–436, 1.07–1.13, "`sha256h`'s register assignment (inline asm)" -->

**Why.** `sha256h` overwrites its first operand with the new ABCD, and `sha256h2` needs the ABCD from before. So one copy
a quad is unavoidable; the question is which register gets it. `sha256h` has 4 cycles of latency and issues one every 2
cycles, and each quad's `sha256h` needs the last one's ABCD: the hash is one chain of sixteen
`sha256h`s a block.<!-- src: Bytes/Benchmarks/RESULTS.md "What the cores can do" (M1 Max), row "sha256h, sha512h, sha1c": latency 4, 2, 4; throughput 0.5, 0.5, 0.25 -->
The M3 Ultra measures the same: 4.03, 2.00, and 4.01 cycles, 0.50, 0.50, and 0.25 a cycle.<!-- src: Tools/probes/results/M3-Ultra-2026-11-29/insn.tsv (sha256h 4.03/0.50, sha512h 2.00/0.50) and extra/cpu-probe-insn.tsv (sha1c 4.01/0.25); same within noise as M3-Ultra-2026-11-20 -->

- **LLVM** copies ABCD into a fresh register and runs `sha256h` on the copy: `mov.16b v9, v8` then `sha256h.4s q9, …`,
  with `sha256h2` reading the untouched `v8`. The copy sits on the chain, between one quad's `sha256h` and the next.
- **BoringSSL** copies ABCD for `sha256h2`'s source and runs both instructions in place:

```asm
// BoringSSL's sha256_block_data_order_hw, as generated in swift-crypto 5.2.0
// (sha256-armv8-apple.S)
// This is assembler source, not a disassembly: the register arrangement is on the operands (v0.16b), the older
// spelling of what the other listings write as a suffix on the mnemonic (`sha256h.4s q0, ...`). The `.long` lines are
// instructions written as raw 32-bit words (for assemblers that predate them); the comment names the instruction.
// v0 = ABCD, v1 = EFGH, v2 = a scratch copy of ABCD, v17 = four schedule words plus round constants.
	orr	v2.16b,v0.16b,v0.16b	// copy ABCD into v2: orr of a register with itself is a register move
.long	0x5e114020	//sha256h v0.16b,v1.16b,v17.4s: four rounds in place, new ABCD overwrites v0
.long	0x5e115041	//sha256h2 v1.16b,v2.16b,v17.4s: the EFGH half from the copy of the old ABCD in v2
```

Here the chain runs from `sha256h` to `sha256h` on `v0`, and the copy into `v2` branches off it.

**Measured.** A C probe that pins BoringSSL's assignment with inline assembly runs 85.1 cycles a block, against 93.4 for
the same C without it (M1 Max). No source order changes LLVM's choice: BoringSSL's instruction order exactly, or
`sha256h2` first, changes nothing. SHA-1 is the same (89 cycles against about 82); SHA-384 and SHA-512 are at parity.<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 5, the hashes" ("A C probe with that assignment pinned by inline assembly: 85.1 cycles a block against 93.4 …"); LESSONS.md "A destructive instruction run on a just-copied register costs latency" -->
These measurements compare the two assignments; they do not isolate the copy's own latency. The fix is a
three-instruction inline-assembly helper, and BytesCrypto does not write assembly
([§9.2](#92-the-levers-that-exist-and-are-not-pulled)).<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 5, the hashes"; Bytes/Sources/BytesCrypto/SHA.swift, comment before the first `quad` call in SHA256.rounds -->

<!-- viz: co-sha-assignment -->
Four quads in each assignment, and the ABCD chain through them.

```asm
// Bytes, as LLVM assigns the registers (SHA256.compressWithInstructions)
// v8, v9 = ABCD in turn (the state half), v26 = EFGH; v31 = a quad's schedule words plus round constants.
// Each quad (four rounds) needs ABCD twice: sha256h overwrites its first operand, sha256h2 reads the old ABCD.
add.4s       v31, v29, v3        // schedule words + round constants for this quad
mov.16b      v9, v8              // copy of ABCD: sha256h then writes v9
sha256h.4s   q9, q26, v31        // new ABCD in v9
sha256h2.4s  q26, q8, v31        // reads the old ABCD in v8
…
add.4s       v31, v28, v4        // the next quad's words + constants
mov.16b      v8, v9              // the next quad's copy waits for the sha256h above
sha256h.4s   q8, q26, v31        // new ABCD in v8: this chain, sha256h to copy to sha256h, is the loop's critical path
sha256h2.4s  q26, q9, v31        // the old ABCD (in v9) for the EFGH half
```

```asm
// BoringSSL (sha256-armv8-apple.S)
// v0 = ABCD, v1 = EFGH, v2 = the scratch copy, v16 and v17 = two quads' words plus constants
orr      v2.16b,v0.16b,v0.16b    // copy of ABCD, for sha256h2 only
sha256h  v0.16b,v1.16b,v16.4s    // in place on v0
sha256h2 v1.16b,v2.16b,v16.4s    // EFGH half, from the old ABCD in the copy
…
orr      v2.16b,v0.16b,v0.16b    // the next copy branches off v0 and is not on the chain
sha256h  v0.16b,v1.16b,v17.4s    // waits only for the sha256h above
sha256h2 v1.16b,v2.16b,v17.4s    // the second quad's EFGH half
```

ABCD chain per quad: LLVM, a copy and `sha256h`; BoringSSL, `sha256h` alone (4 cycles of latency). Cycles a block
(M1 Max): Bytes 92.8; C probe 93.4 with LLVM's assignment, 85.1 with BoringSSL's pinned.
<!-- /viz -->
<!-- src: BytesCrypto.o (release, Swift 6.4.4), SHA256.compressWithInstructions, 0xbcef4–0xbcf18; TestData/swift-crypto/Sources/CCryptoBoringSSL/gen/bcm/sha256-armv8-apple.S lines 1077–1086 (swift-crypto 5.2.0, fetched by Tools/test-data); cycles: CryptoComparison/RESULTS.md "2026-11-28: phase 5, the hashes" (M1 Max). The comments in both blocks are this document's -->

#### Two streams in one loop

A single hash is one chain of `sha256h`, so the instructions' latency sets its speed. Two independent hashes are two
chains: `SHA256.compress(_:blocks:_:blocks:)` interleaves them instruction by instruction, and each `sha256h` has an
independent one to run beside it while it waits. The pair hashes 1.5x the bytes a second of one stream.
`HMAC<SHA256>.update(_:with:_:with:)` offers this for two messages under their own keys, and NativeAEA (our Apple
Encrypted Archive reader) uses it to authenticate two segments at once: on the archive we measured, 46–50 ms paired
against 62–65 ms one at a time. It pays only when there are more segments than tasks: four segments on four tasks run
slower in pairs, and a MAC that runs beside a decoder on the same core stays a single stream.<!-- src: Bytes/Sources/BytesCrypto/SHA.swift, `compress(_:blocks:_:blocks:)` doc comment (1.5x) and `update(_:with:_:with:)`; NativeAEA/Sources/NativeAEA/Authenticate.swift (`HMAC.update(&first, with:, &second, with:)`); NativeAEA/RESULTS.md, `--authenticate` bullet (62–65 ms, 46–50 ms, M3 Ultra) and "Rejected or not done" -->

#### Portable rounds

Without the instructions, the portable builds rename the working variables instead of shifting them: each round of
SHA-256 changes two of eight, so `compressPortably` writes eight rounds at a time with the variables' roles rotated,
the schedule in sixteen words with constant indices. SHA-1 writes out its sixteen groups of five rounds with constant
round numbers, so that each group's function, constant, and schedule slots fold. A loop over the groups that chooses the
function and indexes the schedule at run time takes 43.3 M instructions a megabyte against 16.6 M written out (M3
Ultra).<!-- src: CryptoComparison/RESULTS.md "2026-12-21: PBKDF2 word loop and MD5", "Portable SHA-1 (review fix)" table (43.3 M → 16.6 M, 5.81 M → 3.14 M cycles); Bytes/Sources/BytesCrypto/SHA.swift, SHA1.portableRounds comment and SHA256.portableRounds ("Eight rounds at a time with the variables renamed") -->
SHA-512's portable function, five groups of sixteen rounds with the schedule in sixteen locals, is about 2,570
instructions a block against about 4,600 for the rolled loop (M3 Ultra).<!-- src: Bytes/Benchmarks/RESULTS.md "Crypto cleanup (2026-11-19)" (M3 Ultra), bullet "The portable SHA-512 block function" -->
The portable builds as a whole are [§3.12](#312-the-portable-builds-bitsliced-aes-ghash-by-integer-products-renamed-rounds).

#### When not to

Nothing here is a reason to leave the instructions: they are the fastest SHA on these cores, and the remaining gap on a
single stream is one register assignment. Interleaving is for callers that have two messages in hand and a core with
nothing else to do; a single message gains nothing from it.

### 3.6 HMAC, HKDF, PBKDF2: reuse the keyed state

#### The problem

HMAC hashes the key XORed with an inner pad, then the message, then hashes the key with an outer pad and the inner
digest ([CRYPTO-FOUNDATIONS §5.3](CRYPTO-FOUNDATIONS.md#53-hmac)). Keying costs two compressions, one per pad block,
before any message byte. PBKDF2 makes thousands of HMACs under one key, and HKDF's expand makes one per output block.

#### The technique

The hash functions are plain values (`InlineArray`s of words and a count), so a keyed state can be copied. `HMAC.init`
hashes each pad block once and keeps the two states, `inner` and `outer`; a message starts from a copy.
`HKDF<H>.Expander` keys the HMAC with the pseudorandom key once and copies it for each `expand(info:into:)`. TLS 1.3's
traffic keys expand the key and the IV from one expander, which saves two compressions a direction.<!-- src: Bytes/Benchmarks/RESULTS.md "Crypto cleanup (2026-11-19)", bullet "`HKDF<H>.Expander`" -->
[CRYPTO-FOUNDATIONS §5.4](CRYPTO-FOUNDATIONS.md#54-hkdf) and [§5.5](CRYPTO-FOUNDATIONS.md#55-pbkdf2) define both.

**PBKDF2 iterates on words.** An iteration is Uⱼ = HMAC(password, Uⱼ₋₁): two compressions, the inner and the outer, each
of a 32-byte message (20 for SHA-1) after a block of padded key. So the block is known in advance except for those
words: the digest, then constant padding and the length. For SHA-1 and SHA-256, `PBKDF2.Chain.iterate` skips the HMAC
object and runs the two block functions on words held in vector registers, from the keyed states:

```swift
// SHA256.pbkdf2Iterate, the loop (hardware builds)
for _ in 0..<count {
    var abcd = innerABCD, efgh = innerEFGH
    rounds(&abcd, &efgh, u0, u1, pad, length, constants)
    let (digest0, digest1) = (abcd, efgh)
    abcd = outerABCD
    efgh = outerEFGH
    rounds(&abcd, &efgh, digest0, digest1, pad, length, constants)
    u0 = abcd
    u1 = efgh
    t0 ^= u0
    t1 ^= u1
}
```

Nothing is copied, buffered, padded, or byte-swapped per iteration. Other hashes keep the plain loop, one copy of the
keyed HMAC per iteration.<!-- src: Bytes/Sources/BytesCrypto/SHA.swift, SHA256.pbkdf2Iterate; KeyDerivation.swift, PBKDF2.Chain.iterate -->
`Chain` also exposes the value at any count, so one chain serves several keys (RAR5's key, hash key, and password check
come from one run), and a long derivation can stop for cancellation or progress between steps.<!-- src: Bytes/Sources/BytesCrypto/KeyDerivation.swift, PBKDF2.Chain doc comment -->

#### Measured

Per iteration, 1,000-iteration chains on an M3 Ultra, the HMAC-object loop against the word loop:

| Operation | Instructions | Cycles |
|---|---:|---:|
| PBKDF2-HMAC-SHA256 | 767 → 187.7 (−75.5%) | 250 → 197.7 (−21%) |
| PBKDF2-HMAC-SHA1 | 719 → 199.6 (−72%) | 227 → 178.6 (−21%) |
<!-- src: CryptoComparison/RESULTS.md "2026-12-21: PBKDF2 word loop and MD5", table (M3 Ultra) -->

Cycles fall far less than instructions because the loop is now at its block function's latency floor: about 6.2 cycles
for each of the 32 quads of SHA-256, on the chain of dependent `sha256h`. An iteration's two blocks depend on each other
and each iteration on the last, so only interleaving separate chains would go further.<!-- src: CryptoComparison/RESULTS.md, same section -->

On an M1 Max, HKDF is 0.65 times the best other implementation and HMAC at 64 bytes 0.64 to
0.78.<!-- src: CryptoComparison/RESULTS.md "the final run" (M1 Max), Ahead paragraph ("HKDF (0.65), HMAC at 64 B (0.64–0.78)") -->

#### The cost of hygiene

`HMAC.init` clears the padded key with `secureZero` (a store the optimizer keeps; [§4.6](#46-wiping-secrets)) once it
has hashed the two pads. That is a `memset_s` call per HMAC made, about 60 instructions, and it shows where a MAC is
keyed per message (instructions, M1 Max):

| Row | Without the wipe | With it | Change |
|---|---:|---:|---:|
| HMAC-SHA256, 64-byte messages, a MAC made per message (16,384 messages) | 21.0 M | 22.0 M | +4.8% |
| HKDF-SHA256, 32 bytes, × 1,000 | 2.43 M | 2.55 M | +5.2% |
| HMAC-SHA256 1 MB | | | unchanged |
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-28, latest: …", paragraph "HMAC clears its padded key"; Tools/bench-table BytesCompression --metric Instructions --filter 'HMAC|HKDF|PBKDF2' cc-hmac-nowipe cc-hmac-wipe-block -->

We keep the wipe: the buffer holds the key itself, and TLS's secrets pass through it. Even with it, HMAC-SHA256 over
64-byte messages runs 22.0 M instructions against CryptoKit's 341 M for the same 16,384 messages. Clearing only the 64
bytes of the block that are written, instead of the buffer's 128, saves 10 K of the 137 K: the call is the cost.<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-28, latest", paragraph "HMAC clears its padded key" -->

#### When not to

A single HMAC over a long message gains nothing from the copy: the two pad blocks are noise beside the message's
compressions. The technique pays where one key serves many short messages: PBKDF2's iterations, HKDF's outputs, TLS's
labels.

### 3.7 scrypt: memory, and a chain that stays scalar

#### The problem

scrypt's ROMix fills a table V of N blocks of 128·r bytes, then reads it back N times at an index taken from the block
it is computing ([CRYPTO-FOUNDATIONS §5.6](CRYPTO-FOUNDATIONS.md#56-scrypt), figure `cf-romix`). For N = 2¹⁴ and r = 8
the table is 16 MiB.<!-- src: Bytes/Sources/BytesCrypto/Scrypt.swift, doc comment of Scrypt ("ROMix's table is `N × 128 × r` bytes (16 MiB for N = 2¹⁴, r = 8; 1 GiB for N = 2²⁰)") -->
Two costs follow:

- **Memory latency that cannot be hidden.** The second loop reads V[j] at a j known only when the previous BlockMix ends,
  so the hardware cannot prefetch it, and the first two cache lines of the block are needed at once: one DRAM and TLB
  miss per BlockMix is exposed. Time per Salsa20/8 grows from 29 ns (N ≤ 2¹⁴) to 35–36 ns at N = 2¹⁶ and above (M3
  Ultra).<!-- src: Bytes/Benchmarks/RESULTS-scrypt-x509.md "Against OpenSSL" (M3 Ultra): "Time per Salsa20/8 grows from 29 ns (N ≤ 2^14) to 35–36 ns at 2^16 and above: ROMix's second loop reads V[j] at a data-dependent j, and the first two cache lines of each block are needed at once, so one DRAM (and TLB) miss per BlockMix is exposed; it can't be prefetched, j is known only when the previous BlockMix ends" -->
  [FOUNDATIONS §1.4](FOUNDATIONS.md#14-the-memory-hierarchy-cache-lines-and-prefetching) has the latency ladder and
  [the TLB](FOUNDATIONS.md#pages-and-the-tlb).
- **One chain end to end.** With p = 1 there is no independent work: every Salsa20/8 starts from the previous one's
  output, and inside it the 32 steps of the four double rounds are one chain (four quarter rounds side by side).<!-- src: Bytes/Benchmarks/RESULTS-scrypt-x509.md "Salsa20/8: scalar beats vector here" (M3 Ultra) -->

#### The technique

- **The caller's scratch.** `Scrypt.scratchByteCount(cost:blockSize:parallelism:lanes:)` gives the size, and
  `deriveKey(…, scratch:into:)` allocates nothing. The other `deriveKey` allocates exactly that one buffer, clears it
  when done, and frees it.
- **The table is not zeroed first.** Zeroing the N × 128 × r bytes costs a pass over them (16 MiB at N = 2¹⁴, r = 8) and
  their page faults up front. Every byte is written before it is read: PBKDF2 writes B, ROMix copies its block into V[0],
  BlockMix writes V[1…N − 1] and X, and Y is written before it is read. The scratch span therefore starts over
  uninitialized bytes, which a `MutableRawSpan` is meant to view only once initialized; that is safe here because nothing
  loads a byte before a store has written it. A test derives the same key from scratch of zeros, of 0xFF, and of random
  bytes. Instruction counts are within ±0.3% of the zeroing form.<!-- src: Bytes/Sources/BytesCrypto/Scrypt.swift deriveKey (comment on `buffer`, `keyIndependentOfScratchContents`); CryptoComparison/RESULTS.md "2026-12-05: the M3 Ultra benchmark pass" (scrypt rows within ±0.3% in instructions) -->
- **Lanes for p.** The p ROMix runs are independent, so they run on up to `lanes` threads
  (`DispatchQueue.concurrentPerform`), each with its own table. For p = 4 and N = 2¹⁴: 70 ms on one lane, 17 ms on four,
  4.1 times, with the same 775 M instructions (M3 Ultra).<!-- src: Bytes/Benchmarks/RESULTS-scrypt-x509.md "Against OpenSSL" (M3 Ultra): "p = 4, N = 2^14: 70 ms on one lane, 17 ms on four (4.1x; same 775 M instructions)" -->
  [§6.6](#66-tls-records-and-scrypt) covers the lanes with the other multi-core forms.
- **Scalar Salsa20/8.** `SalsaState` keeps the sixteen words in general-purpose registers. Each step is two
  instructions, an `add` and an `eor` with a rotated operand, and the four quarter rounds of a round run side by side on
  the integer pipes. The loop is 66 instructions a double round: 32 `add`, 32 `eor`, and the loop's two (each
  `eor` takes the rotated operand: `eor …, ror #k`).<!-- src: Tools/loops listings/BytesCrypto.o 'Scrypt\.romix' --forbid mov.s,fmov,ins,umov (FILE form): innermost loops 66 instructions, "32 add, 32 eor, 1 b.ne, 1 subs" -->

#### Measured

| ROMix kernel, N = 2¹⁴, r = 8 (M3 Ultra, min of 20) | Time | A Salsa20/8 |
|---|---:|---:|
| Scalar: 16 words in general registers (`add` + `eor …, ror #k` a step) | 16.5 ms | ~127 cycles |
| `SIMD4<UInt32>` diagonals (`add.4s`, `shl` + `usra`, `eor3`, `ext` for the lane rotations) | 49.2 ms | ~380 cycles |
<!-- src: Bytes/Benchmarks/RESULTS-scrypt-x509.md "Salsa20/8: scalar beats vector here" (M3 Ultra), table -->

**Rejected: SIMD4 Salsa20/8.** The vector form compiles to clean vector code, 176 instructions a block with no lane
moves, and runs three times slower: each step is four dependent vector instructions of 2 to 3 cycles, where the scalar
step is two instructions, about 3 cycles (32 steps × ~3 cycles ≈ 96 cycles, plus the block boundary, against the ~127
measured). Vectors pay only with four or more independent blocks, p ≥ 4 on one thread, and threads already give
that.<!-- src: Bytes/Benchmarks/RESULTS-scrypt-x509.md "Salsa20/8: scalar beats vector here" (M3 Ultra); LESSONS.md "Vectorize independent work, not a dependent chain" -->
This is the opposite case of §3.3 and §3.4, and
[OPTIMIZATION.md tells it as a chain that should not be vectorized](OPTIMIZATION.md#and-the-opposite-a-chain-that-should-not-be-vectorized).

**SLP's trap.** A scalar version that loads and stores the sixteen words as consecutive `UInt32`s invites LLVM's SLP
vectorizer to turn the XOR before the rounds and the add after them into vector operations, moving every word between
the register files: 24 `mov.s`/`fmov` a block, on the chain from one block to the next. `SalsaState` loads and stores
64-bit pairs and splits them with a shift, which keeps them scalar: median 17.1 ms against 18.2 (−6%), the same as
compiling with `-vectorize-slp=false` (17.0 ms), though instructions are 194 M against 181 M for the splits (M3
Ultra).<!-- src: Bytes/Benchmarks/RESULTS-scrypt-x509.md "Salsa20/8: scalar beats vector here", last paragraph (M3 Ultra) -->
A check on the disassembly that forbids `mov.s`, `fmov`, `ins`, and `umov` in ROMix keeps it so.
[FOUNDATIONS §4.10](FOUNDATIONS.md#410-the-two-vectorizers-and-their-remarks) explains the two vectorizers.

Against OpenSSL 4.1.0 through Python's `hashlib.scrypt`, N = 2¹⁴, r = 8, p = 1 takes 17.0 ms against 25.6 (OpenSSL 1.51
times as long), and the ratio holds to N = 2²⁰ (1.50 to 1.53) (M3 Ultra).<!-- src: Bytes/Benchmarks/RESULTS-scrypt-x509.md "Against OpenSSL" (M3 Ultra), table, rows N = 2^14 … 2^20, column "Bytes vs hashlib" -->
On an M1 Max, scrypt is 0.77 to 0.78 times the best other implementation.<!-- src: CryptoComparison/RESULTS.md "the final run" (M1 Max), Ahead paragraph ("scrypt (0.77–0.78)") -->

#### Not constant time, by design

ROMix's second loop reads the table at an index derived from the password, so an attacker who shares the CPU's caches
can learn about the password from the access pattern. Every scrypt implementation has this property. Argon2i
addresses its memory independently of the data throughout; Argon2id does so only in the first two slices of its first
pass and is data-dependent after them ([RFC 9106 §3.4.1.3](https://www.rfc-editor.org/rfc/rfc9106#section-3.4.1.3)).
BytesCrypto clears the scratch it allocates; scratch passed in is the caller's to clear.<!-- src: Bytes/Sources/BytesCrypto/Scrypt.swift, doc comment of Scrypt ("Not constant-time, by design: …"); RFC 9106 §3.4.1.3 ("If the pass number is 0 and the slice number is 0 or 1, then compute J_1 and J_2 as for Argon2i, else compute J_1 and J_2 as for Argon2d", as quoted in reviews/rv-3.md finding 5) -->
[§4.7](#47-what-is-variable-time-deliberately) lists it with the other deliberately variable-time operations.

#### When not to

Across blocks, vectors would help when p > 1 on one thread; the lanes already run those blocks on separate cores, so
the scalar form stays. For a password hash that must also resist cache-timing observers, scrypt is the wrong primitive:
Argon2i is data-independent throughout, and Argon2id (RFC 9106's recommendation) only in its first half-pass. Neither
is implemented in BytesCrypto.

### 3.8 P-256: a field written for p, a comb, masked selection, signed windows

P-256 is the curve where the generic arithmetic is furthest from BoringSSL: with it, key generation takes 10.3× and
signing 5.2× BoringSSL's time, ECDH 1.9×, and verification 1.7×.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: the starting point (baseline cmp-before-optimized)" (M1 Max), "Behind" table -->
BoringSSL's `ecp_nistz256` has two things generic Swift lacks: assembly field arithmetic, and precomputed tables for
multiplying the generator G. This section takes the operations apart: the field product, its subtraction, the inversion,
the generator's comb and its table scan, the variable-base ladder, the order's arithmetic, and a cost that comes from
none of them. The group law, the coordinates, and the proof that the masked special cases cannot arise are in
[CRYPTO-FOUNDATIONS §6.3](CRYPTO-FOUNDATIONS.md#63-coordinates-affine-projective-jacobian) and
[§6.4](CRYPTO-FOUNDATIONS.md#64-scalar-multiplication); Montgomery form is
[§2.3](CRYPTO-FOUNDATIONS.md#23-montgomery-form).

Every operation is built from the same few pieces:

```mermaid
flowchart TD
  F["P256Field: *, squared, +, −"] --> D["doubled: 3M + 5S"]
  F --> A["addingReportingDoubling: 11M + 5S"]
  F --> M["addingAffine: 7M + 4S"]
  F --> I["inverted: 255S + 12M"]
  S["combSelect: NEON scan of 64 entries"] --> C["combMultiply: k·G, 37 windows"]
  M --> C
  D --> L["multiply: k·P, 52 Booth windows"]
  A --> L
  C --> I
  L --> I
```

#### The field product, written for p's shape

**The problem.** A field product is the innermost operation: an ECDH runs about 3,300 of them (the count is in the
figure `co-ec-windows` below). The generic `Residue<4, P256FieldModulus>` computes it by CIOS (coarsely integrated
operand scanning), a row of a·bᵢ followed by a reduction step that multiplies by all four limbs of p: about 200
instructions a product.<!-- src: Bytes/Sources/BytesCrypto/P256Field.swift, header comment -->

**Why.** P-256's prime has a shape a generic reduction ignores. Its limbs are `FFFFFFFFFFFFFFFF`, `00000000FFFFFFFF`, `0`,
`FFFFFFFF00000001`, so −p⁻¹ mod 2⁶⁴ is 1: the Montgomery multiplier m of a round is the low limb itself, with no
multiplication to find it. And m·p splits into pieces the CPU makes cheaply:

```text
m·p₀ = m·(2⁶⁴ − 1)        clears the low limb and carries m into the next one
m·p₁ = m·(2³² − 1)        with that carry: m·2³², two shifts (m ≪ 32 here, m ≫ 32 one limb up)
m·p₂ = 0
m·p₃ = m·(2⁶⁴ − 2³² + 1)  one full-width multiply in the source (the compiler makes its low half a shift
                          and a subtraction, and keeps umulh for the high half)
```

**The technique.** `P256Field` holds the four limbs as stored properties and computes the full 512-bit product first,
row by row (each row's products summed in one `adcs` chain and added at its offset in another: `P256Field.row`), then
runs four reduction rounds, each adding m·2³² and m·p₃ with no subtraction (`P256Field.reductionRound`), then one
conditional subtraction of p chosen by a mask. A product is about 120 instructions.
<!-- src: Bytes/Sources/BytesCrypto/P256Field.swift, header comment ("this one about 120") -->

```swift
// P256Field.reductionRound
let (high, low) = m.multipliedFullWidth(by: p3)
var c: UInt64 = 0
s1 = adc(s1, m &<< 32, &c)
s2 = adc(s2, m &>> 32, &c)
s3 = adc(s3, low, &c)
s4 = adc(s4, high, &c)
return c
```

**A square of its own.** `P256Field.squared` is BoringSSL's dedicated square: the six cross products in three chains,
doubled as x + x by `adds`/`adcs`, the diagonal in one chain, then the same reduction. It is 102 instructions against
109 for the product used as a square, and saves an ECDH 3.8% of its instructions and 2.0% of its cycles. The doubling
matters: done by shifts it is one serial chain, which costs more cycles than the saved multiplies
return.<!-- src: CryptoComparison/RESULTS.md "2026-12-21: P-256 order and field products", bullet "#13b, BoringSSL's dedicated square"; P256Field.squared comment -->

**The carries.** `P256Field.adc` and `sbb` are LLVM's overflow intrinsics, reached through Swift's `Builtin` module
(`Builtin.uadd_with_overflow_Int64`, `Builtin.or_Int1`, `Builtin.zextOrBitCast_Int1_Int64`): two overflow additions and
the OR of their overflow bits, which is exactly what clang emits for `__builtin_addcll`. The difference is measurable.
`UInt128` additions compile to `adcs`, but where two carry chains interleave, LLVM saves and restores the flags between
them, and a product built that way takes 12% more cycles an ECDH than the intrinsic
form.<!-- src: LESSONS.md "Interleaved carry chains make LLVM save the flags"; Bytes/Sources/BytesCrypto/P256Field.swift header comment; CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves" -->

Every specialized P-256 function inlines the product fully unrolled: `JacobianPoint.doubled` for P-256 is 1,158
straight-line instructions, with no loop and no call, and the nine words of the running value stay in registers. One
reduction round inside it:

```asm
; One Montgomery reduction round of P-256's field product (inlined into JacobianPoint.doubled).
; x16 = m, the word being cleared (z_i); x17, x10, x11, x12, x13, x14, x15 = the next words of z (z_{i+1} and up);
; p3 = 2^64 - 2^32 + 1 is P-256's top prime word; the next round's work (x20, x26) is already interleaved here.
; adds/adcs chain the carry flag from one word to the next; xzr is the always-zero register, so adcs ..., xzr
; just adds the carry. w16 is the low 32 bits of x16 (writing a w register zeroes the upper 32 bits).
mov	x2, #-0xffffffff        ; x2 = p3 as a 64-bit constant (0xffffffff00000001)
umulh	x0, x16, x2             ; high 64 bits of m × p3 (umulh: the high half of a 64 × 64 product)
lsl	x20, x16, #32           ; m << 32
sub	x25, x16, x20           ; m - (m << 32): the low 64 bits of m × p3 (no mul needed)
adds	x17, x17, x20           ; z_{i+1} += m << 32: starts the carry chain (z_i itself becomes zero)
lsr	x16, x16, #32           ; m >> 32
lsl	x20, x17, #32           ; the next round's m << 32, from the word just updated
sub	x26, x17, x20           ; the next round's low half of m × p3
adcs	x10, x10, x16           ; z_{i+2} += m >> 32, plus the carry
adcs	x11, x11, x25           ; z_{i+3} += the low half of m × p3, plus the carry
adcs	x12, x12, x0            ; z_{i+4} += the high half of m × p3, plus the carry
adcs	x13, x13, xzr           ; carry on into the next word: add zero plus the carry
adcs	x14, x14, xzr           ; and the next
adcs	x15, x15, xzr           ; and the next, up to the top word
cset	w16, hs                 ; w16 = 1 if the last addition carried out (carry set), else 0
```

m is in x16 here: `m ≪ 32` and `m ≫ 32` are the two shifts, `m − (m ≪ 32)` is the low half of m·p₃ (p₃ = 2⁶⁴ − 2³² + 1),
`umulh` by p₃ its high half, and the `adcs` chain carries through to the top word. The next round's shifts of x17 are
already interleaved into this one.

<!-- web -->The figure runs the product on two field elements you type, stepping through the rows, the four rounds, and the final
subtraction, and checks the result against a·b·R⁻¹ mod p computed with `BigInt`.<!-- /web -->

<!-- viz: co-p256-field -->
The P-256 Montgomery product (`P256Field.*`), for a and b below p in Montgomery form:

1. z₀…z₈ = 0. For i = 0…3 (a row): the four products a₀bᵢ…a₃bᵢ (`mul` and `umulh` each); their high halves added to the
   next product's low half in one 3-link carry chain; the row added to zᵢ…zᵢ₊₄ in a second, 5-link chain. Now z = a·b.
2. For i = 0…3 (a round): m = zᵢ. Add m ≪ 32 to zᵢ₊₁, m ≫ 32 to zᵢ₊₂, the low and high halves of m·p₃ to zᵢ₊₃ and
   zᵢ₊₄, in one chain; carry on through z₈. zᵢ is now 0 (z + m·p ≡ z mod p).
3. t = z₄…z₈ is below 2p. Compute t − p with borrows; if it borrowed, keep t (a mask, no branch).
4. The result is a·b·2⁻²⁵⁶ mod p. Check: `G.x` and `G.y` in Montgomery form (the code's constants) give the same value
   as `BigInt`'s a·b·R⁻¹ mod p.
<!-- /viz -->

#### Borrows: one instruction a limb, not five

The subtraction, and the conditional subtraction at the end of every product, need a borrow chain. Written through
`UInt128`, with the borrow read from bit 127 of `(a − b − borrow)`, it takes five instructions a limb. The overflow
intrinsic form, two `usub_with_overflow`s and the OR of their borrow bits, makes one `sbcs`, and removes 13% of an
ECDH's instructions.
<!-- src: LESSONS.md "Borrows through UInt128's bit 127 compile badly"; CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves" ("−13% of ECDH's instructions"), idle M1 Max -->

```swift
// subtractWithBorrow, which P256Field.sbb calls
let (difference, under1) = Builtin.usub_with_overflow_Int64(a._value, b._value, false._value)
let (total, under2) = Builtin.usub_with_overflow_Int64(difference, borrow._value, false._value)
return (UInt64(total), UInt64(Builtin.zextOrBitCast_Int1_Int64(Builtin.or_Int1(under1, under2))))
```
<!-- src: Bytes/Sources/BytesCrypto/ECField.swift, subtractWithBorrow -->

The two forms on a four-limb subtraction, compiled with `swiftc -O` (Swift 6.4.4). The `UInt128` form, per limb after
the first:

```asm
; One limb of a - b through UInt128: x1 = a's limb, x5 = b's limb, x10 = the previous limb's borrow (0 or -1).
; subs subtracts and sets the flags; on ARM the carry flag after a subtraction means "no borrow".
subs	x11, x1, x5             ; a - b, setting the flags (carry clear if it borrowed)
ngc	x12, xzr                ; x12 = 0 if no borrow, -1 (all ones) if it borrowed: the high word
adds	x11, x10, x11           ; add the previous borrow to the difference, setting the flags
adc	x10, x10, x12           ; add the high words and the carry
asr	x10, x10, #63           ; arithmetic shift right by 63: copies the sign bit (bit 127) over the whole word
```

and the overflow-intrinsic form, all four limbs:

```asm
; a - b on four limbs: x0-x3 = a's limbs (low to high), x4-x7 = b's limbs, x9-x12 = the difference.
subs	x9, x0, x4              ; limb 0: a0 - b0, setting the flags (the carry flag records "no borrow")
sbcs	x10, x1, x5             ; limb 1: a1 - b1 - the borrow from the flags, setting the flags again
sbcs	x11, x2, x6             ; limb 2, the same
sbcs	x12, x3, x7             ; limb 3; the final flags say whether the whole subtraction borrowed
```

Additions through `UInt128` compile to `adcs` already; only the borrow needs the other spelling.
<!-- src: LESSONS.md "Borrows through UInt128's bit 127 compile badly" ("Additions through UInt128 compile fine (`adcs`)") -->

#### Inversion by an addition chain

Leaving Jacobian coordinates takes one inversion, a^(p − 2) by Fermat (constant time: the same operations for every a).
The generic `Residue.power` scans the exponent four bits at a time. `P256Field.inverted` uses an addition chain built
from p − 2's bits instead: it computes xₖ = a^(2ᵏ − 1) for k = 1, 2, 3, 6, 12, 15, 30, 32, then shifts by squaring and
fills each run of ones with one product, 255 squarings and 12 products in all. The derivation is
[CRYPTO-FOUNDATIONS §6.5](CRYPTO-FOUNDATIONS.md#65-field-inversion-and-square-roots).

On this exponent the chain saves less than it might seem. `Residue.power` on p − 2 takes 252 squarings and 46 products
(14 for the table a²…a¹⁵, and one for each of the 32 nonzero nibbles after the first: p − 2 has 31 zero nibbles, which
the loop skips because the exponent is public). So the chain replaces 298 field products with 267: 31 fewer, about one
ECDH product in a hundred.
<!-- src: counts computed by the figure co-inversion and probes/co-c/check-math.mjs from P256Field.power's and P256Field.inverted's loops; Bytes/Sources/BytesCrypto/P256Field.swift, `inverted` doc comment -->

<!-- viz: co-inversion -->
P256Field.inverted: a^(p − 2) for p − 2 = 2²⁵⁶ − 2²²⁴ + 2¹⁹² + 2⁹⁶ − 3. xₖ = a^(2ᵏ − 1).

| Step | Exponent after the step | Squarings | Products |
|---|---|---:|---:|
| x₂ = x₁²·x₁ | 2² − 1 | 1 | 1 |
| x₃ = x₂²·x₁ | 2³ − 1 | 1 | 1 |
| x₆ = x₃^(2³)·x₃ | 2⁶ − 1 | 3 | 1 |
| x₁₂ = x₆^(2⁶)·x₆ | 2¹² − 1 | 6 | 1 |
| x₁₅ = x₁₂^(2³)·x₃ | 2¹⁵ − 1 | 3 | 1 |
| x₃₀ = x₁₅^(2¹⁵)·x₁₅ | 2³⁰ − 1 | 15 | 1 |
| x₃₂ = x₃₀^(2²)·x₂ | 2³² − 1 | 2 | 1 |
| r = x₃₂^(2³²)·x₁ | 32 ones, 31 zeros, a one | 32 | 1 |
| r = r^(2¹²⁸)·x₃₂ | then 96 zeros, 32 ones | 128 | 1 |
| r = r^(2³²)·x₃₂ | then 32 ones | 32 | 1 |
| r = r^(2³⁰)·x₃₀ | then 30 ones | 30 | 1 |
| r = r^(2²)·x₁ | then a zero and a one: p − 2 | 2 | 1 |
| **Total** | | **255** | **12** |

The 4-bit window on the same exponent: 252 squarings, 14 table products, and 32 more for the nonzero nibbles: 298
field products against the chain's 267.
<!-- /viz -->

#### The generator's comb

**The problem.** Key generation, public keys, and signing all multiply the generator G by a secret scalar. The ladder
that ECDH needs would take about 256 doublings and the additions, for a point known in advance.

**The technique.** A fixed-base comb (`JacobianPoint.multiplyGenerator`): the scalar's 256 bits in 37 signed 7-bit
windows (Booth recoding, BoringSSL's `booth_recode_w7`: digits −64…64), and for window i a table of 1·2⁷ⁱG … 64·2⁷ⁱG in
affine coordinates. Each window adds its entry with one mixed addition (`addingAffine`, 7M + 4S), 37 in all; there are
no doublings between windows, because the windows' weights are in the tables. The last window computes and selects one
doubling, defensively: the case where the accumulator equals the entry, which an exhaustive check found unreachable for
P-256. The tables are literal data, generated by a small tool and checked against the arithmetic by the tests: 37 × 64
entries of 8 limbs, 18,944 words, which compile in 1.3 s into `__DATA,__const`. A lazily computed `static let` would
put a `swift_once` check in every use.
<!-- src: Bytes/Sources/BytesCrypto/ECCurve.swift (`combWindows`, `combEntries`, `multiplyGenerator`, `ECGeneratorTables`); CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves" ("no `swift_once`: an 18,944-entry literal compiles in 1.3 s into `__DATA,__const`") -->

**Selecting an entry without an index.** Reading `window[digit − 1]` would load from an address that depends on the
secret digit. `JacobianPoint.combSelect` reads all 64 entries instead: each entry's eight limbs as four 128-bit vectors,
ANDed with a mask that a vector compare (`cmeq`) of a running index with the digit makes all ones for one entry and
zero for the rest, and ORed into four accumulators.

```swift
// JacobianPoint.combSelect
for entry in 0..<64 {
    index &+= one
    let mask = SIMD2<UInt64>.zero.replacing(with: allOnes, where: index .== target)
    let base = entry &* vectors &* 16
    for vector in 0..<vectors {
        sum[vector] |= unsafe raw.loadUnaligned(fromByteOffset: base &+ vector &* 16, as: SIMD2<UInt64>.self) & mask
    }
}
```

The loop compiles to 14 instructions an entry, with no branch but the loop's own (Xcode 27.3, Swift 6.4.4):

```asm
; JacobianPoint.combSelect, one table entry per iteration. v2 = the running index, v1 = the constant 1 in both lanes,
; v0 = the secret digit in both lanes; v16, v7, v17, v6 = the four accumulators; x8 = the cursor in the table
; (64 bytes an entry); x9 = entries left. The suffix .2d: the 128-bit register as two 64-bit lanes.
; The loads use no address that depends on the digit: every entry is read, and a mask keeps only the chosen one.
add.2d	v2, v2, v1              ; index += 1, in both 64-bit lanes
cmeq.2d	v3, v2, v0              ; v3 = all ones in each lane where index == digit, else all zeros: the mask
ldp	q4, q5, [x8, #-0x20]    ; load two 16-byte vectors of the entry (ldp: a pair); x8 is not changed
and.16b	v4, v3, v4              ; mask the first vector: kept if this is the chosen entry, zero otherwise
orr.16b	v16, v16, v4            ; OR it into accumulator 0
and.16b	v4, v3, v5              ; mask the second vector
orr.16b	v7, v7, v4              ; OR it into accumulator 1
ldp	q4, q5, [x8], #0x40     ; the entry's last two vectors, then x8 += 64 afterwards (post-increment)
and.16b	v4, v3, v4              ; mask the third vector
orr.16b	v17, v17, v4            ; OR it into accumulator 2
and.16b	v3, v3, v5              ; mask the fourth vector (v3 itself is free now)
orr.16b	v6, v6, v3              ; OR it into accumulator 3
subs	x9, x9, #0x1            ; one fewer entry; sets the flags
b.ne	0x79d24                 ; the loop's only branch: back to the top while entries remain (reads subs's flags)
```

Selecting limb by limb through the field type's `select` takes twice the instructions. The sign is applied afterwards by
another mask (y or −y), and the addition's special cases (an accumulator still at the identity, a zero digit, and in the
last window equal points) are chosen by masks too. At 14 instructions an entry, a window's scan is 896 instructions and
a k·G's 37 windows 33,152 (arithmetic on the listing's count).

<!-- viz: co-p256-select -->
The comb window's select (`JacobianPoint.combSelect`), as pseudo-code:

```text
sum[0…3] = 0                          four 128-bit accumulators (x's limbs, then y's)
index = 0
for each of the 64 entries:
    index = index + 1                 add.2d
    mask = (index == digit) ? all ones : 0      cmeq.2d
    load the entry's four vectors     2 ldp
    sum[v] |= vector[v] & mask        4 and.16b, 4 orr.16b
selected = sum                        the entry |d|; zeros for d = 0
y = d < 0 ? p − y : y                 by a mask, after the loop
```

14 instructions an entry, 896 a window, every entry loaded whatever the digit.
<!-- /viz -->

#### The variable-base ladder: signed 5-bit windows

ECDH multiplies the peer's point, which no table can anticipate. `JacobianPoint.multiply` builds 1P…16P per call (8
doublings, 7 additions), then walks the scalar in 52 signed 5-bit windows (Booth recoding, BoringSSL's
`booth_recode_w5`: digits −16…16): 255 doublings (every window but the top one starts with five) and 52 additions,
whatever the digits. The entry is read by visiting all 16 entries under masks and negated under a mask. The addition's
special cases are selected by masks: an accumulator still at the identity, a zero digit, and the last window's equal
points, a doubling that is provably unreachable for both curves' orders but still computes and
selects, so the ladder stays right for any order. Unsigned 4-bit windows take 64 additions, 12 more, about 5% of an
ECDH's products.
<!-- src: Bytes/Sources/BytesCrypto/ECCurve.swift, `JacobianPoint.multiply` doc comment; CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves" ("52 additions instead of 64: −5%") -->

```swift
// JacobianPoint.multiply, one window
var entry = Self.identity
for index in 1...16 {
    entry = select(entry, table[index], mask: zeroMask(UInt64(index) ^ digit))
}
entry = Self(x: entry.x, y: C.Field.select(entry.y, entry.y.negated, mask: 0 &- (sign & 1)), z: entry.z)
let (sum, doubling) = accumulator.addingReportingDoubling(entry)
var result = sum
if window == 0 {
    result = select(sum, accumulator.doubled, mask: doubling)
}
result = select(result, entry, mask: accumulator.z.zeroMask)
accumulator = select(result, accumulator, mask: zeroMask(digit))
```

The `if window == 0` tests the public loop counter. Jacobian coordinates with masked special cases beat complete
formulas, which need no masks: in our measurements an ECDH takes 28% fewer instructions (820 K against 1,138 K, M3
Ultra, the two versions differing in other ways too). A Jacobian doubling is 3M + 5S against the complete formulas'
8M + 3S.
<!-- src: Bytes/Benchmarks/RESULTS-ecc.md "Optimization log" (v1 1,138, v6 820, P-256 ECDH, thousands of instructions) and "What worked, what didn't" -->

#### The 2.4× regression nobody saw

An access level can cost 2.4×. With point doubling and addition inlined into the ladder, making `Residue` and the moduli
`package` moved the inliner's decisions: the ladder grew past the inliner's budget, and
`specialized InlineArray<>._checkIndex` stayed a call at 5,383 sites, even for constant indices that would otherwise
fold. P-256's ECDH went from 818 K to 1,943 K instructions with no change to the curve code.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 0, the curves' 2.4× regression"; LESSONS.md "A function past the inliner's budget keeps `InlineArray`'s index checks as calls" -->

`JacobianPoint.doubled` and `addingReportingDoubling` are therefore `@inline(never)`: each is small enough for its field
arithmetic to fold its checks. A check on the object code forbids `_checkIndex` calls anywhere in the curve code.<!-- src: Bytes/codegen-gates.tsv, `none` row for `_checkIndex` -->

| Instructions per operation (idle M1 Max) | Inlined into the ladder | Out of line |
|---|---:|---:|
| P-256 ECDH | 1.94 M | 0.816 M |
| P-384 ECDH | 7.91 M | 2.95 M |
| P-256 signing | 2.01 M | 0.89 M |
| P-384 signing | 8.23 M | 3.24 M |
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 0, the curves' 2.4× regression" -->

Two lessons come out of it. An access-level change is a performance change: compare instruction counts against stored
baselines after any sweeping edit. And look at the history of baselines first: it finds the step in seconds, where one
day's numbers invite blaming the whole gap on missing tables. The general mechanism is
[OPTIMIZATION.md Part II §5](OPTIMIZATION.md#forcing-has-a-ceiling-the-inliners-caller-limit) and
[§2](OPTIMIZATION.md#2-remove-the-checks-the-compiler-cannot-prove-away).

#### The order's own type, and carries that are ORed

Signing also runs about 300 products mod the group order n. The generic `Residue<4, P256OrderModulus>` spends about 195
instructions on each. `P256Scalar` is the order's `P256Field`: four limbs as properties and CIOS rows written for n's
shape. n₂ is all ones and n₃ is 2⁶⁴ − 2³², so m·n₂ + m·n₃·2⁶⁴ = (m·2⁶⁴ + m·2¹²⁸) − (m + m·2⁹⁶) is one borrow chain, and
only m·n₀ and m·n₁ multiply. k⁻¹ is an addition chain for n − 2 (x₂…x₃₂ for its top 128 bits, 4-bit windows over
self¹…self¹⁵ for the rest): 53 products and 253 squarings against the window power's 69 and 252.

The product interleaves multiplication and reduction a row at a time, where `P256Field`'s does not. Here each round's m
needs a multiplication (−n⁻¹ is not 1), so four reduction rounds after the product would be one dependent chain with
nothing beside it: that form takes 0.8% fewer instructions a signature and 1.8% more cycles.

**OR, not add.** Each row is two `Builtin` carry chains per half, and the first half's top carry joins the second's
last. The two cannot both be set, so OR them: added, LLVM turns the carry into a `cinc` on flags saved through general
registers (`mrs`/`msr`); ORed, it stays in a register. `Residue`'s generic row gets the same treatment, which takes 14%
off P-384's instructions and cycles.

Together these take P-256 signing from 195.4 K to 176.2 K instructions and from 53.1 K to 49.0 K cycles (M3 Ultra).

**A table passed by value hides in the noise.** The inversion's window steps must not take their 512-byte table by
value: LLVM copies it with `memcpy` at every step, 32 copies an inversion, whose cost follows the stack's alignment, so
the same secret counts 180,104 or 180,296 instructions a signature depending on the size of the environment. A mode
that size sits in the noise of a constant-time count check (§4.4) and can hide a real leak about three times as large.
The steps read the table through a `Span`, and a check forbids `bl` in every loop of `P256Scalar.inverted`.
<!-- src: Bytes/Sources/BytesCrypto/P256Scalar.swift, ECField.swift (`Residue.montgomeryRow`); CryptoComparison/RESULTS.md "2026-12-21: P-256 order and field products" (M3 Ultra); LESSONS.md "Montgomery rows without saved flags, and a table copy that hid in the noise" -->

#### Measured and rejected

Each row compares a variant with the form it was measured against; the baselines differ from row to row.

| Variant | Result |
|---|---|
| A dedicated square with `UInt128` carries | 787 K instructions an ECDH against 776 K, 239 K cycles against 223 K |
| A rolling-window reduction with m·p₃ by a borrow chain | ECDH 505.1 K → 510.0 K instructions, cycles unchanged |
| `P256Scalar` as the 512-bit product, then four reduction rounds | 0.8% fewer instructions a signature, 1.8% more cycles |
| A 6-limb square for P-384 with two-chain rows | ECDH +31% instructions, +15% cycles |
| A dedicated square in C, doubling by shifts | 520 K instructions an ECDH against 537 K, but 170 K cycles against 164 K |
| The reduction's carries folded into one chain | −10% instructions (the flags' saves gone), +3.5% cycles |
| m·p₃ by shifts (m·2⁶⁴ − m·2³² + m) | 203 K cycles an ECDH against 186 K: its borrow chain brings the flags' saves back |
| CIOS in C (each row's reduction right after it) | 721 K instructions and 215 K cycles an ECDH, against 537 K and 164 K |
| A C row helper with loops over computed bounds, the reduction taking limbs by pointer | twice the instructions; +8% cycles |
| P-256's special reduction inside the generic `Residue` (M3 Ultra) | +5% verification, +7% ECDH instructions |
| Rows as LLVM wide integers, `Builtin.Int384` (M3 Ultra) | a standalone multiply 284 → 185 instructions, but +10–16% inlined into the point formulas |
<!-- src: Bytes/Sources/BytesCrypto/P256Field.swift (comments on `squared`, `reduce`, `reductionRound`); CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves" and "2026-12-21: P-256 order and field products"; Bytes/Benchmarks/RESULTS-ecc.md v2, v3; LESSONS.md "Dedicated squares and fewer instructions can lose" -->

The pattern across them: carry chains and serial shifts are latency, so fewer instructions can take more cycles, and a
carry-chain change has to be judged by cycles. SHA-256's `sha256h` meets the same limit from another side, a destructive
instruction on a just-copied register
([§3.5](#35-sha-hardware-rounds-constants-and-the-register-assignment-limit)). And a field multiply measured alone does
not predict it inlined into the point formulas (the wide-integer row).

#### Result

On a quiet M3 Ultra, against BoringSSL with its assembly (p50):

| Operation | Bytes | BoringSSL | Bytes ÷ BoringSSL | Instructions ÷ BoringSSL's |
|---|---:|---:|---:|---:|
| P-256 ECDH | 32 µs | 26 µs | 1.23 | 1.02 |
| P-256 sign a digest | 13 µs | 11 µs | 1.18 | 1.17 |
| P-256 sign a message | 13 µs | 11 µs | 1.18 | 1.17 |
<!-- src: CryptoComparison/RESULTS.md "2026-12-21: P-256 order and field products", "Against BoringSSL, quiet" (baseline quiet-1221) -->

ECDH runs 1.02× BoringSSL's instructions, so what remains is register allocation and scheduling, not extra work.

The step from the generic code to the comb, the windows, and the dedicated product is larger than the step after it.
On an M1 Max, measured before the dedicated square and the order type (both of which lower Bytes' figures further):

| P-256, µs per operation (M1 Max) | Generic code | Bytes | BoringSSL | CryptoKit |
|---|---:|---:|---:|---:|
| Key generation | 75 | 12 | 7.4 | 348 |
| Public key from private | 74 | 12 | 6.9 | 120 |
| Sign a digest | 83 | 21 | 16 | 122 |
| ECDH | 74 | 49 | 39 | 116 |
| Verify a digest | 69 | 50 | 41 | 112 |
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves (baseline cmp-phase3-curves)" (M1 Max) -->

Key generation and public keys end at 1.09× BoringSSL on the M1 Max (12 µs against 11), and verification at 1.17–1.26×.<!-- src: CryptoComparison/RESULTS.md "2026-11-28: the final run" (M1 Max), "Behind" rows -->

Counted per operation, the same work looks like this; the figure lets you switch operations:

<!-- viz: co-ec-windows -->
P-256 per operation: field products from the formulas (doubling 3M + 5S = 8, addition 11M + 5S = 16, mixed addition
7M + 4S = 11, inversion by the chain 267), and instructions per operation with the generic code and with the comb,
windows, and dedicated product (idle M1 Max).

| Operation | Scalar multiplication | Field products | Instructions, generic | Instructions, specialized (cycles) |
|---|---|---:|---:|---:|
| Public key | comb: 37 mixed additions, no doublings between windows, 1 defensive doubling computed and selected in the last; affine (inversion + 4) | 686 | 817 K | 133 K (39.9 K) |
| Signing | comb as above, x only (inversion + 2), k⁻¹ mod n by the addition chain (253S + 53M), s (2M) | 992 | 890 K | 206 K (64.6 K) |
| ECDH | table 8 doublings + 7 additions; 255 doublings, 52 additions, 1 doubling computed and selected in the last window; x only (inversion + 2) | 3,325 | 816 K (237 K cycles) | 513 K (156 K) |
| Verification | Shamir on NAFs: about 256 doublings, about 29 mixed additions (width 7), about 43 additions (width 4), Q's table; s⁻¹ by binary Euclid | about 3,170 | 828 K | 572 K (169 K) |

The measured signing figure predates the order's own type, which takes about another 10% off it. Verification's
additions depend on the scalars <!-- web -->(the figure counts them for random ones)<!-- /web --><!-- book: (these counts are for random ones) -->. Signing's count leaves out RFC 6979's HMAC
nonce and the scalar conversions.
<!-- /viz -->
<!-- src: field-product counts computed by the figure co-ec-windows from the formulas in ECCurve.swift and the loops of `multiply`, `combMultiply`, `ECVerification.linearCombination`, P256Field.inverted, and P256Scalar.inverted (probes/co-c/check-math.mjs: NAF densities over 500 random scalars); instructions and cycles from CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves" (idle M1 Max); −9.8% signing: "2026-12-21: P-256 order and field products" (M3 Ultra) -->

| Technique | Problem it solves | Measured effect |
|---|---|---|
| `P256Field`: the product for p's shape (−p⁻¹ = 1) | a generic CIOS product, about 200 instructions | about 120 |
| Carries as overflow intrinsics | flags saved between interleaved carry chains | −12% cycles an ECDH (M1 Max) |
| Borrows by the overflow intrinsic | five instructions a limb through `UInt128`'s bit 127 | −13% of an ECDH's instructions (M1 Max) |
| A dedicated square | sixteen products where ten do | ECDH −3.8% instructions, −2.0% cycles (M3 Ultra) |
| Inversion by an addition chain | 298 field products in the window power | 267 (counted) |
| The generator's comb, literal tables | k·G by the variable-base ladder | public key 817 K → 133 K instructions, with the dedicated product (M1 Max) |
| The comb's scan in NEON | limb-by-limb selection | half the instructions; 14 an entry |
| Signed 5-bit windows | 64 additions with unsigned 4-bit windows | 52: about 5% of an ECDH's products |
| `P256Scalar` and ORed carries | about 195 instructions an order product | signing −9.8% instructions (M3 Ultra) |
| Point operations out of line | 5,383 `_checkIndex` calls in the ladder | ECDH 1.94 M → 0.816 M instructions (M1 Max) |
<!-- src: the sources cited in each part of this section above -->

**When not to.** The portable builds compile the same Swift, so there is no second field to maintain. The comb pays
where the base point is fixed and known when the code is compiled; P-384 has none (§3.9). Signed windows pay where the
table read costs less than the additions saved; that was measured on P-256 only.

### 3.9 P-384 in Swift

*A result, not a technique: the same generic code at six limbs, with changes that pay only there or pay most there.*

P-384's field is `Residue<6, P384FieldModulus>`, the generic Montgomery arithmetic with CIOS rows. These changes make it
fast without a dedicated type:

- **The row loop written out.** LLVM keeps Montgomery's row loop rolled even with a constant trip count, so the
  accumulator `t` lives in memory, loaded and stored in every row. Six explicit calls of an `@inline(__always)` row
  keep it in registers: −3 to −4% instructions per step, −13 to −15% time (M3 Ultra). Written-out rows do nothing for
  four limbs, where `P256Field` replaces the generic code.
  <!-- src: Bytes/Benchmarks/RESULTS-ecc.md "What worked, what didn't" ("Written-out Montgomery rows") and "Optimization log" v8, M3 Ultra; LESSONS.md "Write out fixed-count loops of multi-limb arithmetic" -->
- **Rows without saved flags.** The two `Builtin` carry chains per half with the top carries ORed (§3.8) take 14% off
  P-384's instructions and cycles.
  <!-- src: CryptoComparison/RESULTS.md "2026-12-21: P-256 order and field products", P-384 rows -->
- **A dedicated square for six limbs only** (`montgomerySquare`: the cross products once, doubled, then the reduction
  written out). It saves P-384 3–4% of its instructions and costs P-256 3–5%, so `Residue.squared` uses it only above
  four limbs.
  <!-- src: Bytes/Sources/BytesCrypto/ECField.swift, `Residue.squared` doc comment; Bytes/Benchmarks/RESULTS-ecc.md "Optimization log" v5, v9, v10 (M3 Ultra) -->
- **The borrow chain in the `sbcs` form.** The conditional subtraction after every product and the field's `-` use
  `subtractWithBorrow`, one `sbcs` a limb in a chain
  ([§3.8](#38-p-256-a-field-written-for-p-a-comb-masked-selection-signed-windows) has the listing), not the five
  instructions a limb of the `UInt128` form. Where only the borrow is kept, a comparison, the form is different on
  purpose ([§4.2](#42-masks-over-branches-in-the-instruction-stream)).
- **Zeros from copies, squares from a literal.** `InlineArray(repeating: 0)` at a generic length is a call, and P-384's
  full point addition would make 50 of them. The field's sums, differences, selections, and products start from a copy
  of an array whose limbs the next loop overwrites (the product's accumulator, from a copy of `a` cleared limb by limb),
  and the square's double-width array is a literal of twelve zeros.
  <!-- src: Bytes/Sources/BytesCrypto/ECField.swift subtractWithBorrow, subtractModulusIfAbove, montgomeryProduct, montgomerySquare -->

The last two, the `sbcs` borrow chain and the arrays that are not zeroed, take 15 to 17% of the instructions of every
P-384 operation (key generation, ECDH, signing, verification, and the X.509 G3 parse and check; M3 Ultra, instructions
per call).
<!-- src: CryptoComparison/RESULTS.md "2026-12-05: the M3 Ultra benchmark pass", instruction table row "Every P-384 operation" −15 to −17% -->
P-384 has no comb (`multiplyGenerator` falls back to `multiply`), and neither has BoringSSL. Its ladder is the same
signed 5-bit ladder as P-256's, over 77 windows.

On a quiet M3 Ultra, P-384 signing is half of BoringSSL's time (p50):

| Operation | Bytes | BoringSSL | CryptoKit | Bytes ÷ BoringSSL | Bytes ÷ CryptoKit |
|---|---:|---:|---:|---:|---:|
| P-384 sign a digest | 135 µs | 267 µs | 232 µs | 0.51 | 0.58 |
| P-384 sign a message | 137 µs | 266 µs | 232 µs | 0.52 | 0.59 |
<!-- src: CryptoComparison/RESULTS.md "2026-12-21: P-256 order and field products", "Against BoringSSL, quiet" -->

The other operations, on an M1 Max, measured before the ORed carries (which lower Bytes' figures further):

| P-384, µs per operation (M1 Max) | Bytes | BoringSSL | CryptoKit | Security | Bytes ÷ best other |
|---|---:|---:|---:|---:|---:|
| ECDH | 249 | 336 | 317 | 320 | 0.79 |
| Key generation | 254 | 319 | 965 | 5,279 | 0.80 |
| Sign a digest | 277 | 363 | 328 | 336 | 0.84 |
| Verify a digest | 245 | 367 | 327 | 317 | 0.77 |
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves (baseline cmp-phase3-curves)" (M1 Max) -->

P-384 is ahead of every competitor on every operation.

**When not to.** P-384 has no field or order type of its own, and its 6-limb square still saves and restores the flags;
a form of it with two chains per row costs more than it saves (§3.8's table).

### 3.10 ECDSA verification and signing

#### Verification is public, so it may branch

**The problem.** Verification computes u₁G + u₂Q for public u₁, u₂, Q, and checks x mod n = r. Constant-time machinery
(masked tables, fixed windows, Fermat inversions) would cost here and protect nothing: nothing in a verification is
secret.

**The technique.** `ECVerification.linearCombination` runs Shamir's trick: one chain of doublings, adding an odd
multiple of G where u₁'s NAF has a digit and one of Q where u₂'s does. u₁'s NAF has width 7 in the code's convention
(digits below 2⁷, BoringSSL's), over a literal table of 64 odd multiples of G in affine coordinates, so each of its
additions is mixed; u₂'s has width 4, over 8 odd multiples of Q made per call. The formulas (`+`, `adding`) branch on
their special cases. The x check compares r·Z² with X instead of inverting Z (`combinationMatches`). And s⁻¹ is the
binary extended Euclidean algorithm (`Residue.invertedVariableTime`): a few hundred shifts and subtractions whose
branches follow s's bits, in place of the roughly 250 squarings and dozens of products of a Fermat inversion.

**Measured** (P-256 verification, instructions, M3 Ultra, with the generic field):

| Form | P-256 verify |
|---|---:|
| Complete projective formulas, Fermat inversions | 1,422 K |
| Jacobian coordinates, NAF of u₁ (width 7, static table) and u₂ (width 4) | 890 K (−37%) |
| and s⁻¹ by binary extended Euclid | 825 K (−8%) |
| and written-out rows | 812 K |
<!-- src: Bytes/Benchmarks/RESULTS-ecc.md "Optimization log" (P-256 verify column), v1, v4, v7, v9, Apple M3 Ultra -->

With the P-256 field work of §3.8, verification is 572 K instructions (169 K cycles) on the M1 Max.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves" -->
The literal odd-multiples table matters here too: a lazily computed one puts a `swift_once` in every verification.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: the starting point", harness paragraph -->

#### Signing: RFC 6979, hedged, under DIT

Signing (`ECPrivateKeyCore.signatureSteps`) computes r = x(k·G) mod n with the comb, k⁻¹ by Fermat over n (for P-256
`P256Scalar`'s addition chain, for P-384 `Residue`'s window; both branch only on the public exponent), and
s = k⁻¹(e + r·d). The nonce k comes from RFC 6979's HMAC_DRBG keyed by the private key and the digest
(`DeterministicNonces`; [RFC 6979 §3.2](https://www.rfc-editor.org/rfc/rfc6979#section-3.2)); the public
`signature(for:)` adds 32 random bytes as RFC 6979 §3.6's additional data, the hedged form. Draw those as four 64-bit
words (`randomFill`), not 32 single bytes from the system generator: 0.15 µs against 1.27 µs, the latter 7% of
BoringSSL's whole signature.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves" (M1 Max) -->
The whole loop, nonce generation and conversions included, runs inside `withDataIndependentTiming` (§4.3). The algebra,
and why the nonce is the secret that matters, is [CRYPTO-FOUNDATIONS
§6.7](CRYPTO-FOUNDATIONS.md#67-ecdsa-and-its-nonces).

#### The partial-specialization trap

**The problem.** A public generic entry, `signature<H: HashFunction>(digest:hashedWith:additionalData:)`, written
plainly costs 14.9 M instructions a P-256 signature against 2.04 M for the concrete forms.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-28, latest: …" ("first cost 14.9 M instructions a P-256 signature … 2.04 M") -->

**Why.** Called from another module with `H` generic, the function runs unspecialized, and so does everything it calls,
the curve arithmetic included, although the curve itself is concrete. Swift does not specialize a callee partially: one
unbound generic parameter keeps the whole body generic, with every field product going through witness tables.

**The technique.** Split the function: the part that needs `H` alone (the nonce generator's HMAC) stays generic, and the
curve arithmetic is called from where every type is known. And for the hashes the library has, do not stay generic at
all:

```swift
// P256.Signing.PrivateKey
public func signature<H: HashFunction>(digest: RawSpan, hashedWith hash: H.Type, additionalData: RawSpan = RawSpan()) -> Signature {
    if let signed = core.signature(digest: digest, knownHash: hash, additionalData: additionalData) {
        return Signature(core: signed)
    }
    // Another hash: the curve arithmetic called from here, where the curve is concrete.
    let e = ECPublicKeyCore<P256Curve>.digestScalar(digest)
    var nonces = core.nonces(e: e, hash: hash, additionalData: additionalData)
    defer { nonces.wipe() }
    return Signature(core: core.signature(e: e) { nonces.next() })
}
```

`signature(e:nonces:)` takes the nonce generator as a closure, so it has no `H` and is specialized for `P256Curve`
wherever it is compiled. `signature(digest:knownHash:additionalData:)` is not generic (it matches the hash by its
metatype) and calls the concrete form for SHA-1, SHA-224, SHA-256, SHA-384, and SHA-512, so RFC 6979's HMAC is
specialized whatever the caller's `H`. That saves a P-256 signature 16.5 K instructions (8%). To find this kind of gap,
look for `specialized` and witness calls in the disassembly and count instructions per operation. The general rule is
[OPTIMIZATION.md Part II §5](OPTIMIZATION.md#a-public-generic-that-is-not-inlinable-runs-unspecialized).

Inlining across the module boundary has the same split elsewhere in BytesCrypto: non-generic code that clients inline
is `@inlinable`, and generic code and the internal stored properties of public types it reads (`AES.roundKeys`,
`AESGCM.aes`) are `@export(implementation)`, which gives clients the same code and stops the library emitting
unspecialized generic copies ([OPTIMIZATION.md](OPTIMIZATION.md)). Members of `package` and internal types keep
`@usableFromInline` and `@inlinable`: a 6.5-dev compiler crashes on `@export(implementation)` there in every debug build
(swiftlang/swift#90225).<!-- src: Bytes/Sources/BytesCrypto/NISTCurves.swift (`signature(digest:hashedWith:additionalData:)`: "+16.5 K instructions, 8%, a signature"), ECDSASigning.swift `signature(digest:knownHash:additionalData:)`; AES.swift, AESGCM.swift; LESSONS.md "A benchmark pass on the M3 Ultra" -->

**When not to.** The binary inversion, the NAFs, and the branching formulas are for public values only. Signing and
ECDH never use them.

### 3.11 RSA verification

RSA in BytesCrypto is verification: s^e mod n for a public key, with e = 65537 in practice, 16 squarings and one
product in Montgomery form ([CRYPTO-FOUNDATIONS §7.3](CRYPTO-FOUNDATIONS.md#73-rsa-in-montgomery-form-and-entering-it-by-division)).
Everything is public, so everything may be variable time. At 2048 bits the work is some 30,000 64-bit products (60,000
`mul` and `umulh`), so it is the product loop.
<!-- src: Bytes/Benchmarks/RESULTS-rsa.md "Optimization log", "v6 → v8" bullet ("about 30,000 products") -->

#### Montgomery products in blocks of four limbs

<!-- src: CryptoComparison/RESULTS.md "2026-12-21: RSA Montgomery products" (M3 Ultra, Xcode 27.3, Swift 6.4.4); LESSONS.md "RSA's products at the multipliers' bound" -->

**The technique.** Operand scanning in blocks of four limbs. One block, `RSAModulus.row`, adds four products x[k…k+3]·y
plus the row's own carry limb into a window of four limbs held in registers: the row's five limbs x·y + carry in one
`adds`/`adcs` chain, then their sum into the window in a second, the top limb carried to the same row's next window (it
can't overflow). A row a limb higher reads x a limb lower, so four rows land in one window: 16 products, 85–88
instructions, 5.3–5.5 a product, no stack operands, all through `Builtin` carries.

The kernel is short enough to read. This is the first of a window's four rows, inside `square` or `multiply`:

```asm
; One row of RSAModulus.row: four products by y, added into the window. x17 = y; x21, x23, x27, x2 = x's four limbs;
; x14 = the row's carry limb from the previous window; x25, x26, x1, x13 = the window's four limbs.
; umulh is the high 64 bits of a 64 x 64-bit product and mul the low 64; adcs adds with the carry flag and sets it.
umulh	x28, x21, x17           ; product 0, high half
mul	x30, x21, x17           ; product 0, low half
umulh	x8, x23, x17            ; product 1, high half
mul	x10, x23, x17           ; product 1, low half
umulh	x4, x27, x17            ; product 2, high half
mul	x3, x27, x17            ; product 2, low half
ldr	x2, [x24, #0x18]        ; load x's fourth limb
umulh	x11, x2, x17            ; product 3, high half
mul	x2, x2, x17             ; product 3, low half (overwrites the limb)
ldp	x1, x13, [x20, #0x30]   ; load two of the window's limbs
adds	x14, x30, x14           ; first chain, the row's own five limbs: low 0 + the carry limb
adcs	x10, x10, x28           ; low 1 + high 0 + carry
adcs	x8, x3, x8              ; low 2 + high 1 + carry
adcs	x2, x2, x4              ; low 3 + high 2 + carry
cinc	x11, x11, hs            ; high 3, plus 1 if the carry flag is set: the fifth limb
adds	x3, x25, x14            ; second chain, into the window: its first limb
adcs	x10, x26, x10           ; second limb + carry
adcs	x8, x1, x8              ; third limb + carry
…                               ; the next row's products start here
adcs	x13, x13, x2            ; fourth limb + carry
…
cinc	x14, x11, hs            ; the fifth limb and the last carry: this row's carry limb for the next window
```
<!-- src: BytesCrypto.o (release, Swift 6.4.4), specialized RSAModulus.multiply (first of RSAModulus.reduce/multiply specializations), 0xb0168–0xb01d4; Bytes/Sources/BytesCrypto/RSA.swift, RSAModulus.row -->

The four products come first and the two carry chains after them, so no `mul` waits on a flag, and the only values that
cross from one window to the next are the window's limbs and one carry limb a row.

- **`multiply`**: CIOS two limbs of b a pass (rows a·bᵢ, a·bᵢ₊₁, n·m₀, n·m₁), the multipliers chosen in a peeled first
  window, t shifted down two limbs as it is written back, the window loop walking pointers.
- **`square`**: the cross products aᵢaⱼ (i < j) four rows to a window, doubled with the diagonal added in one chain,
  then `reduceWide` (four rows of n a pass, m₀…m₃ from a peeled first window). `reduce` is `reduceWide` alone.
- Every product may write over its operand, so the exponentiation runs in place, and every limb count (16, 24, 32, 48,
  64) is a multiple of 4: no remainder loops.

Limbs go through pointers into one stack workspace (`RSAModulus.withWorkspace`). With `InlineArray` subscripts LLVM
cannot prove the indices in range, and keeps two compares and a branch on every product; so the code takes pointers and
states each index's range at its `unsafe`.

Each product takes 1.05–1.13 cycles, the bound of the two multipliers (a product is a `mul` and a `umulh`, two of each a
cycle). That is why cycles fall less than instructions against product scanning (below):

| Function (2048 bits, M3 Ultra) | Instructions, scanning → blocks | Cycles, scanning → blocks |
|---|---:|---:|
| `multiply` | 17,702 → 11,687 | 2,694 → 2,160 |
| `square` | 14,788 → 9,073 | 2,140 → 1,747 |
| `reduce` | 9,327 → 5,859 | 1,454 → 1,173 |
| `toMontgomery` (four limbs a step) | 17,859 → 10,801 | 3,693 → 2,914 |

A verification takes 185.2 K instructions and 37.4 K cycles at 2048 bits, against 293.4 K and 45.4 K by product
scanning; at 4096 bits 683 K and 136.4 K, against 1,019 K and 156.1 K. Going beyond the multipliers' bound takes fewer
multiplications (Karatsuba, or NEON `umull` for part of a row), which we have not tried.

#### The alternative: Montgomery by product scanning

**Product scanning** (finely integrated product scanning in Koç, Acar, and Kaliski's survey of Montgomery
multiplication) is the other natural form: one column of a·b + q·n at a time in a three-limb accumulator, choosing the
reduction multipliers q column by column to clear the low limbs. It beats a CIOS whose row carries go through memory and
one chain, and loses to the blocks above, but two refinements it needs are worth knowing. Unrolling the inner loop by
four lets loads pair into `ldp` and pays the loop's own instructions once per four products (7.25 instructions a product
against 9). And two accumulators per column help, because each product's `adds`/`adcs` otherwise waits on the previous
one's flags: alternating between two chains takes 3–5% fewer cycles at 2048 bits and 8–10% at 4096, for 2–3% more
instructions. At 6.2 instructions a cycle, fewer instructions have stopped paying.
<!-- src: Bytes/Benchmarks/RESULTS-rsa.md "v1 → v2, product scanning" and "Optimization log" bullets "v4, bounds checks", "v5–v6, unrolling", "v6 → v8, two carry chains" (M3 Ultra) -->

**Measured** (one verification, M3 Ultra):

| Form | 2048-bit instructions | 2048-bit cycles | 4096-bit instructions |
|---|---:|---:|---:|
| CIOS with one chain, `InlineArray` subscripts | 385 K | 66.8 K | 1,517 K |
| Product scanning | 366 K | 61.1 K | 1,423 K |
| with pointers into a workspace | 315 K | | 1,180 K |
| unrolled ×4 | 275 K | 44.2 K | 969 K |
| two accumulators per column | 283 K | 41.9 K | 984 K |
| CIOS in blocks of four limbs, `toMontgomery` by division | 185 K | 37.4 K | 683 K |
<!-- src: Bytes/Benchmarks/RESULTS-rsa.md "Optimization log" table (v1, v2, v4, v6, v8; Apple M3 Ultra); last row CryptoComparison/RESULTS.md "2026-12-21: RSA Montgomery products" -->

#### Entering Montgomery form by long division

**The problem.** The signature s must enter Montgomery form as s·R mod n. The textbook way is one Montgomery product
with R² mod n, and precomputing R² when a key is made costs about a third of a verification, paid at parse time. A
certificate chain or a `.xip` uses each key once, so parse time is verification time. BoringSSL computes R² at a key's
first verification and caches it in the key.
<!-- src: Bytes/Sources/BytesCrypto/RSA.swift, `RSA.PublicKey` doc comment and `RSAModulus.toMontgomery` doc comment; Bytes/Benchmarks/RESULTS-rsa.md "v9, R² instead of R^e" -->

**The technique.** `RSAModulus.toMontgomery` computes s·R mod n directly: s·2⁶⁴ mod n, once per limb, by long division.
It normalizes n (shifts it left until its top limb's top bit is set) and s with it; estimates each quotient digit from
the top two limbs by a 2-by-1 division with the reciprocal of n's top limb, computed once (Möller and Granlund,
"Improved division by invariant integers", IEEE Transactions on Computers, 2011, algorithm 4: arm64 has no
128-by-64 divide); refines it with the third limb (Knuth's step D3, which leaves it at most one too big); subtracts q·n′
four limbs at a time; and adds n′ back in the rare case the subtraction went negative.

```swift
// RSAModulus.toMontgomery, the quotient digit
if top == d {
    // x < n′ allows top = d: q̂ = 2⁶⁴ − 1, r̂ = top·2⁶⁴ + next − q̂·d = next + d.
    q = .max
    (r, rOverflowed) = next.addingReportingOverflow(d)
} else {
    (q, r) = divide(top, next, by: d, reciprocal: reciprocal)
    rOverflowed = false
}
while !rOverflowed {
    let (high, low) = q.multipliedFullWidth(by: d2)
    guard high > r || (high == r && low > third) else { break }
    q &-= 1
    (r, rOverflowed) = r.addingReportingOverflow(d)
}
```

For random input the add-back's probability is of order 2/b (Knuth, *The Art of Computer Programming*, vol. 2, §4.3.1,
Algorithm D), about once in 2⁶³ steps with 64-bit limbs, so random tests never reach it. Hacker's Delight's divmnu
case does every time (normalized top limbs 2⁶³ − 1 and 2⁶³ over a divisor of 2⁶³, 0, …, 1), and our tests use it: the
test fails when the add-back is removed. The figure runs the algorithm on 16-bit limbs, where the same constructed case
reaches the add-back in its first step.
<!-- src: LESSONS.md "Constructed inputs reach "rare" branches"; Bytes/Tests/BytesCryptoTests/RSATests.swift, `publicOperationMatchesSecurity`; the 16-bit case checked by probes/co-c/check-math.mjs -->

**Measured.** Parsing a key, M1 Max (µs):

| Row | With R² at parse | Bytes | BoringSSL | Security | Bytes ÷ best other |
|---|---:|---:|---:|---:|---:|
| RSA-2048 / 3072 / 4096 key parse | 6.4 / 13 / 22 | 0.124 / 0.133 / 0.145 | 0.295 / 0.302 / 0.322 | 6.9 / 11 / 17 | 0.42 / 0.44 / 0.45 |
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 4, RSA (baseline cmp-phase4-rsa-division)" (M1 Max), row "public key parse" -->

Parsing a key costs less than half of BoringSSL's. Verification, with the block products, on a quiet M3 Ultra (p50):

| Row | Bytes | BoringSSL | Bytes ÷ BoringSSL |
|---|---:|---:|---:|
| RSA-2048 verify PKCS #1 v1.5 SHA-256 | 8.888 µs | 9.175 µs | 0.97 |
| RSA-2048 verify PSS SHA-256 | 9.224 µs | 9.503 µs | 0.97 |
| RSA-4096 verify PKCS #1 v1.5 SHA-256 | 33 µs | 34 µs | 0.97 |
| RSA-4096 verify PSS SHA-256 | 35 µs | 34 µs | 1.03 |
<!-- src: CryptoComparison/RESULTS.md "2026-12-21: RSA Montgomery products", "Against BoringSSL, quiet" (baseline quiet-1221) -->

RSA verification ties BoringSSL's assembly, and Security is 14–15× slower.

<!-- viz: co-rsa-division -->
Montgomery form by long division (`RSAModulus.toMontgomery`), x below n, limbs of b bits (64 in the code), L limbs:

1. Normalize: shift n left by its top limb's leading zeros into n′, and x by the same amount.
2. d = n′'s top limb, d₂ the one below it; the reciprocal v = ⌊(2²ᵇ − 1)/d⌋ − 2ᵇ, once.
3. Repeat L times, x ← x·2ᵇ mod n′:
   1. From x's top three limbs (top, next, third): if top = d, q̂ = 2ᵇ − 1; else q̂, r̂ = (top·2ᵇ + next) ÷ d by
      Möller and Granlund's algorithm 4 with v.
   2. D3: while q̂·d₂ > r̂·2ᵇ + third (and r̂ has not overflowed), q̂ ← q̂ − 1 and r̂ ← r̂ + d.
   3. x ← x·2ᵇ − q̂·n′. If negative (q̂ was one too big), x ← x + n′: the add-back.
4. Shift x back right: x·R mod n, R = 2^(b·L).

Worked on 16-bit limbs: n = `8000000000000001`, x = `7FFF800000000000` takes the add-back in its first step and ends
at x·2⁶⁴ mod n, as the R² route (REDC(x·R²)) gives.
<!-- /viz -->

| Technique | Problem it solves | Measured effect |
|---|---|---|
| Blocks of four limbs, rows in one window | product scanning's 7.9–9.5 instructions a product | 5.6–5.9 a product; a verification −37% instructions, −18% cycles at 2048 bits (M3 Ultra) |
| Pointers into a stack workspace | two compares and a branch per product from `InlineArray` subscripts | 366 K → 315 K in product scanning (2048, M3 Ultra) |
| Long division into Montgomery form | R² mod n computed at parse | key parse 6.4–22 µs → 0.12–0.15 µs (M1 Max) |
<!-- src: CryptoComparison/RESULTS.md "2026-12-21: RSA Montgomery products", "2026-11-28: phase 4, RSA"; Bytes/Benchmarks/RESULTS-rsa.md "Optimization log" -->

**When not to.** Everything here is variable time and for public values; none of it may touch a private exponent.

### 3.12 The portable builds: bitsliced AES, GHASH by integer products, renamed rounds

Without `HardwareCrypto`, the C shim's instructions are gone and BytesCrypto's portable builds run Swift alone
([§1.3](#13-three-builds-and-the-c-shim)); for crypto both portable builds compile the same Swift. The curves,
ChaCha20, Poly1305, and RSA are the same code in every build. AES, GHASH, and SHA need replacements
([CRYPTO-FOUNDATIONS §8.7](CRYPTO-FOUNDATIONS.md#87-what-the-portable-builds-do-instead)), and the competitor for them
is BoringSSL's portable C (`NoAsm`).

#### Bitsliced AES

**The problem.** A portable cipher that computes SubBytes by inversion in GF(2⁸) on 16 lanes is constant time and slow:
85 ms a megabyte in counter mode, 14.5× behind BoringSSL's portable C.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 9, the portable builds" ("AES was 14.5× behind (field inversion per byte on 16 lanes, 85 ms a megabyte)"); CryptoComparison/RESULTS.md "phase 9" (M1 Max), row "AES-128-CTR 1 MB" Before 85 ms -->
A table S-box would be fast and would leak the key through the cache ([CRYPTO-FOUNDATIONS
§9](CRYPTO-FOUNDATIONS.md#9-constant-time)).

**The technique.** `AESBitsliced`, a port of BearSSL's `aes_ct64` (after Käsper and Schwabe): four blocks are spread
and transposed (`interleaveIn`, `ortho`) into eight 64-bit planes, plane i holding bit i of all 64 bytes. SubBytes is
then Boyar and Peralta's circuit of AND and XOR gates applied to whole planes, 64 S-boxes for each instruction;
ShiftRows is a mask-and-shift per plane, MixColumns rotations and XORs. The round keys are bitsliced once, when the key
is set up (`AESBitsliced.roundKeys`), and counter mode runs four blocks at a time. As `AESBitsliced.substitute` writes
the circuit, it is 115 two-input gates: 32 AND, 79 XOR, 4 XNOR, each one 64-bit instruction for 64 S-boxes.
<!-- src: Bytes/Sources/BytesCrypto/AESBitsliced.swift (header comment, 2026-11-29: "115 two-input gates as written here (32 AND, 79 XOR, 4 XNOR)"); counted again by the figure co-bitsliced-aes and probes/co-c/check-math.mjs on the port of `substitute` -->

**The lesson in it.** Planes held in an `InlineArray<8, UInt64>` passed `inout` through the round helpers run at 22 ms a
megabyte: the compiler copies the array with `memcpy`, 33 calls a batch. As a struct's eight stored properties
(`BitPlanes`), the planes stay in registers through every inlined helper: 4.3 ms, ahead of BoringSSL's C at 5.7. The
round keys, a large constant table, are read through a pointer taken once.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 9, the portable builds"; LESSONS.md "A struct's fields stay in registers; an `InlineArray` passed through helpers is copied" -->

```swift
// AESBitsliced
/// The eight bit planes of four blocks.
struct BitPlanes {
    var q0: UInt64 = 0, q1: UInt64 = 0, q2: UInt64 = 0, q3: UInt64 = 0
    var q4: UInt64 = 0, q5: UInt64 = 0, q6: UInt64 = 0, q7: UInt64 = 0
}
```

<!-- web -->The figure runs the port on four blocks you type, plane by plane, and checks every block against a byte-wise AES; with<!-- /web --><!-- book: With -->
FIPS 197 App. B's input and key, block 0 gives App. B's output.

<!-- viz: co-bitsliced-aes -->
The plane layout after `interleaveIn` and `ortho`: byte j (row j mod 4, column ⌊j/4⌋) of block b sits at bit
16·(j mod 4) + 4·⌊j/4⌋ + b of every plane qᵢ, and plane qᵢ holds that byte's bit i. Two bytes:

| Byte | Bit position in q₀…q₇ |
|---|---:|
| block 0, byte 0 (row 0, column 0) | 0 |
| block 1, byte 0 | 1 |
| block 0, byte 1 (row 1, column 0) | 16 |
| block 2, byte 5 (row 1, column 1) | 22 |

So each 16-bit quarter of a plane is one row of the four states, and a state row is 4 bits per column, one per block:
ShiftRows rotates within a quarter, MixColumns rotates quarters (by 16 and 32 bits). With FIPS 197 App. B's key
`2b7e151628aed2a6abf7158809cf4f3c`, input `3243f6a8885a308d313198a2e0370734` encrypts to
`3925841d02dc09fbdc118597196a0b32` in block position 0. Planes in an `InlineArray`: 22 ms a megabyte (33 `memcpy` a
batch); as struct fields: 4.3 ms (M1 Max).
<!-- /viz -->
<!-- src: plane positions computed by probes/co-c/check-math.mjs (`planePosition` over all 64 bytes); FIPS 197 (2001), Appendix B (https://csrc.nist.gov/pubs/fips/197/final), checked by the probe against node:crypto AES-128 on 200 random keys in every block position -->

#### GHASH by integer products

Without `pmull`, `FieldElement.multiplyByIntegerProducts` (BearSSL's `ghash_ctmul64`) builds each 64 × 64 carry-less
product from ordinary integer multiplies of operands masked to every fourth bit, so that a carry cannot reach the next
counted bit: 16 multiplies for a product's low half, the high half from the bit-reversed operands, Karatsuba over the
halves (six such products, 96 multiplies a block), then the shift by one and the reduction. It replaces the bit-serial
product (128 iterations a block), which stays as a test reference, and is tested against it on random and on every
single-bit input. It is constant time as far as integer multiplication is on the CPUs it runs on (the function's doc
comment). The algebra of GF(2¹²⁸) is [CRYPTO-FOUNDATIONS §4](CRYPTO-FOUNDATIONS.md#4-authenticated-encryption-gcm-chacha20-poly1305).
<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift, `FieldElement.multiplyByIntegerProducts` (six `carrylessLow` calls of 16 multiplies each, counted from the code) and its doc comment; CryptoComparison/RESULTS.md "2026-11-28: phase 9, the portable builds" (the tests) -->

#### Renamed rounds

The portable SHA rounds rename their variables instead of shifting them, five or eight rounds at a time, with the
schedule in sixteen words at constant indices:
[§3.5](#35-sha-hardware-rounds-constants-and-the-register-assignment-limit).

#### Results

| Portable build, M1 Max | Portable before | Bytes | BoringSSL `NoAsm` | Bytes ÷ BoringSSL |
|---|---:|---:|---:|---:|
| AES-128-CTR 1 MB | 85 ms | 4.3 ms | 5.7 ms | 0.76 |
| AES-128-GCM seal 1 MB | 94 ms | 5.7 ms | 7.9 ms | 0.73 |
| AES-128-GCM seal 64 B | 7.4 µs | 0.74 µs | 1.07 µs | 0.69 |
| ChaCha20-Poly1305 seal 1 MB | | 555 µs | 3,099 µs | 0.18 |
| P-256 ECDH / sign / public key | | 55 / 27 / 14 µs | 75 / 65 / 33 µs | 0.73 / 0.42 / 0.42 |
| RSA-2048 verify | | 16 µs | 20 µs | 0.80 |
| SHA-1 1 MB | 2,163 µs | 1,858 µs | 1,542 µs | 1.20 |
| SHA-256 1 MB | 3,195 µs | 3,131 µs | 2,904 µs | 1.08 |
| SHA-512 1 MB | | 1,890 µs | 1,795 µs | 1.05 |
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 9, the portable builds" (M1 Max), baselines cmp-portable-noasm (before), cmp-portable-noasm-aes2 and -sha (after), every row of its table but AES-256-GCM -->

The hashes are the remaining gap: Swift's code for the unrolled rounds against BoringSSL's C. The SHA-1 row predates its
written-out rounds, which take 62% fewer instructions (§3.5). The portable costs against the optimized build are in
[§8.3](#83-results-the-portable-builds).

**When not to.** Never choose a portable build on Apple silicon for speed: the optimized build encrypts AES-128-CTR's
megabyte in 88 µs against the portable 4.3 ms, about 49× (arithmetic on two M1 Max measurements).
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: the final run" (M1 Max), "Behind" row "AES-CTR 1 MB" 88 µs (AES-128), and "phase 9" row "AES-128-CTR 1 MB" 4.3 ms; 4,300 ÷ 88 = 48.9 -->

### 3.13 Parsing without allocating: ASN.1, DER, PEM, X.509

*A result, not a technique.*

An `ASN1Element` is a tag and two ranges, the whole element and its contents, as byte offsets into the span its reader
reads. Nothing is copied, so parsing allocates nothing. The element type and the DER reader are internal to the package;
what you reach for is `X509Certificate`, which is `~Escapable`: it borrows the DER, and every field is a view of it,
found in one pass. The same strict DER reader parses keys, signatures, and certificates, and strictness is part of the
design: definite shortest-form lengths, minimal integers, `00` or `FF` booleans, no field equal to its `DEFAULT` written
out, nothing after any element.

The cost of parsing one certificate (M3 Ultra): a parser that walks the whole certificate's structure before parsing it,
and checks each extension for duplicates by parsing every earlier extension again (which is quadratic), takes 14 K
instructions for Apple Root CA - G3 (583 bytes, P-384, 3 extensions) and 28 K for ACCVRAIZ1 (2,007 bytes, 9
extensions). Walking only what the parse does not read, and keeping the extensions' identifier ranges on the stack, takes
8.1 K and 12 K: −42% and −57%.
<!-- src: Bytes/Benchmarks/RESULTS-scrypt-x509.md "Parsing, per certificate" table and the paragraph after it, Apple M3 Ultra; Bytes/Sources/BytesCrypto/X509Certificate.swift, `X509Layout.init(parsing:)` comment -->
A duplicate check that re-reads earlier extensions is also a denial of service: 16,000 extensions (a 192 KB
certificate, parsed before its signature is checked) take 2.6 s. So a certificate may have at most 64 extensions, more
is `invalidValue`, and all their identifiers' ranges are kept in an `InlineArray<64, Range<Int>>`.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-24: X.509 extensions capped at 64"; Bytes/Sources/BytesCrypto/X509Certificate.swift, `parseExtensions` -->

On an M1 Max, X.509 parsing takes 0.12–0.25× the best other's time, P-256 key DER parsing 0.38×, and PEM 0.09×. PEM is
the one Bytes row that allocates: 3 mallocs, against CryptoKit's 27; BoringSSL's X.509 parse makes 178–236.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: the final run (baseline cmp-final-optimized)" (M1 Max), "Allocations and system calls" and "Ahead" -->
The APIs are [§2.9](#29-encodings-and-certificates).

## 4. Constant time in practice

[CRYPTO-FOUNDATIONS §9](CRYPTO-FOUNDATIONS.md#9-constant-time) says what constant time means and why. This section is
the same subject from the code: the rules BytesCrypto follows, what the compiled code shows, how it sets the processor's
DIT bit, how we check all of it, how secrets are wiped, and what is variable time on purpose. None of this is an audit
(the `ChaCha20Poly1305` documentation says so plainly: "Not independently audited"), and the claims go only as far as
the checks described here.

### 4.1 The rules in the sources

| Rule | Where it applies |
|---|---|
| No table indexed by a secret | AES by `aese` or bitslicing (`AESBitsliced`); the comb and the ladder scan every entry (`combSelect`, `JacobianPoint.multiply`) |
| Masks instead of branches | `zeroMask` and the `select` functions of `Residue`, `P256Field`, `P256Scalar`, and `JacobianPoint` |
| A fixed sequence of operations per scalar | the ladder: five doublings in every window but the top one, one addition in every window; the comb: one mixed addition every window |
| Special cases computed and selected | point doubling and addition return a doubling mask, and the caller selects among sum, doubling, entry, and accumulator |
| Carries and borrows as arithmetic | the field and scalar products' carry chains; Poly1305's carries as the top words of 128-bit sums (§4.2) |
| Conditional subtraction by a mask | `reduceOnce` and the final subtraction of every Montgomery product |
| Exponents public | inversion and square roots branch only on the exponent's bits (p − 2, n − 2, (p + 1)/4) |
| Tags compared without an early exit | `constantTimeEquals`, in every AEAD `open`, the `lanes:` forms included |
| No lazy global or bounds-check call in a hot function | checked on the compiled code: no `swift_once`, `swift_allocObject`, or `_checkIndex` calls (§4.5) |
| Secrets wiped | `secureZero` (§4.6) |
| DIT around private-key and nonce work | `withDataIndependentTiming` (§4.3) |
<!-- src: the code named in each row (Bytes/Sources/BytesCrypto); Bytes/codegen-gates.tsv -->

`constantTimeEquals` is written without an early exit:

```swift
public func constantTimeEquals(_ a: RawSpan, _ b: RawSpan) -> Bool {
    guard a.byteCount == b.byteCount else { return false }
    var difference: UInt8 = 0
    for offset in 0..<a.byteCount {
        difference |= a.byte(at: offset) ^ b.byte(at: offset)
    }
    return difference == 0
}
```

The compiler vectorizes the loop (64 bytes a pass, then 8, then 1), and the function has no data-dependent branch: every
conditional branch tests the length or a loop counter, and the result is `tst w9, #0xff` followed by `cset w0, eq`. The
function is `@inlinable`, so it is also compiled into each `open` that calls it.
<!-- src: Bytes/Sources/BytesCrypto/SHA.swift `constantTimeEquals`; Bytes/codegen-gates.tsv (`^constantTimeEquals\(`: vector `eor`/`orr`, `nobranch cbnz|tbn?z`) -->

### 4.2 Masks over branches, in the instruction stream

A mask is all ones or zero, made from a value without a branch:

```swift
/// All ones if `value` is zero, else zero, without a branch.
@inline(__always)
func zeroMask(_ value: UInt64) -> UInt64 {
    // `value | −value` has its top bit set exactly when value ≠ 0.
    ((value | (0 &- value)) &>> 63) &- 1
}
```

A selection is `a & ~mask | b & mask` per limb (`P256Field.select`), which the compiler turns into `csel` or `bit`. The
ladder's 16-entry table read compiles to `cmp`, `csel`, and `bit` over all 16 entries, and the comb's scan to the
14-instruction NEON loop of §3.8.
<!-- src: Bytes/Sources/BytesCrypto/ECField.swift (`zeroMask`), ECKeys.swift header, ECCurve.swift (`combSelect`) -->

The source can be right and the compiler can still add a branch, so the source is not the thing to check. In the
compiled ladder, comb, inversions, and signing steps, every forward branch tests something public: a loop counter, the
first window, a bounds trap, the stack guard, a public exponent's bit, or an outcome that the signature makes public
anyway (x(kG) ≥ n, r = 0, s = 0).

**A carry can become a branch.** Poly1305's accumulator depends on the secret key r. Writing its carries as a `Bool`
turned into a number, `(c ? 1 : 0)`, looks branch-free, but the same function compiles to `adds` followed by `b.lo` in
some inlined copies and to `cset` in others: whether the carry stays arithmetic depends on where the code is inlined,
not on the source. `Poly1305.absorb` and `tag` therefore take every carry as the top word of a 128-bit sum:

```swift
// Poly1305.absorb
let sum0 = UInt128(h0) &+ UInt128(t0)
let sum1 = UInt128(h1) &+ UInt128(t1) &+ (sum0 &>> 64)
let a0 = UInt64(truncatingIfNeeded: sum0), b1 = UInt64(truncatingIfNeeded: sum1)
h2 &+= 1 &+ UInt64(truncatingIfNeeded: sum1 &>> 64)
```

With this form, no branch in ChaCha20-Poly1305 or ChaCha20 follows an `adds` on the accumulator: each remaining `b.lo`
or `b.hs` follows a compare of a length or an offset. The rule to take away: write carries on secret data as arithmetic
with no `Bool` in it, and check every function the code is inlined into, because each inlined copy is compiled on its
own.

Constant time has a price here. A serial carry chain replaces branches the processor would predict and run ahead of, and
on the M1 Max the empty ChaCha20-Poly1305 seal costs 448 cycles with the chain against 378 with the branches. The empty
seal is still ahead of BoringSSL (§8.5).
<!-- src: Bytes/Sources/BytesCrypto/ChaCha20Poly1305.swift (`Poly1305.absorb`); CryptoComparison/RESULTS.md "2026-11-29: round 2", "Poly1305's carries without branches" and "Round 2 in detail"; LESSONS.md "A carry written as a `Bool` can become a branch, depending on where it's inlined" -->

**A borrow kept alone becomes a comparison.** The field's borrow chain has the same hazard. Written with two
`subtractingReportingOverflow`s, a subtraction is one `sbcs` a limb wherever the differences are used (§3.8, §3.9). The
range check that compares a scalar with the curve's order keeps only the borrow out of the chain, and LLVM turns that
form into a limb-by-limb comparison with an early `b.lo`: a branch on a secret (a nonce candidate, an imported private
key). The check therefore takes the borrow through bit 64 of a `UInt128`, `(a − b − borrow) >> 64 & 1`. Bit 127 holds
the same value but still leaves a branch on P-384's order, whose top three limbs are all ones; bit 64 leaves one test of
the final borrow and no `b.lo` or `b.hs`.
<!-- src: Bytes/Sources/BytesCrypto/ECField.swift (`borrowOut`, `Residue.init(canonicalWords:)`); CryptoComparison/RESULTS.md "2026-12-05"; LESSONS.md "A benchmark pass on the M3 Ultra" -->

When you trace branches by hand, remember that disassembler operands are not positional by kind: in
`tbz w0, #0x3, 0x38` the branch target is the last operand. The general technique is
[OPTIMIZATION.md Part II §3, "Branches become arithmetic masks"](OPTIMIZATION.md#branches-become-arithmetic-masks).

### 4.3 Data Independent Timing

Arm's FEAT_DIT adds a processor state bit, PSTATE.DIT. Apple's "Writing ARM64 code for Apple platforms"
(https://developer.apple.com/documentation/xcode/writing-arm64-code-for-apple-platforms), in its section "Enable DIT
for constant-time cryptographic operations", says that with DIT enabled "the processor uses the longer, worst-case
amount of time to complete the instruction, regardless of the input data", for "certain instructions on ARM64,
including but not limited to" Arm's DIT list, and that "you need additional programming practices": branches and memory
addresses must not depend on secrets. It names `timingsafe_enable_if_supported()` and
`timingsafe_restore_if_supported(_:)` (macOS 15.2 and iOS 18.2) as the preferred API; the manual route checks
`hw.optional.arm.FEAT_DIT`, sets the bit, then issues a speculation barrier (`sb`, or `dsb nsh; isb sy` without
FEAT_SB), and restores the previous value; the bit is per thread. Apple's own cryptography in the OS (CryptoKit among
it) enables DIT internally. [CRYPTO-FOUNDATIONS §9.3](CRYPTO-FOUNDATIONS.md#93-data-independent-timing) covers this in
full.

**What BytesCrypto does.** `withDataIndependentTiming` (internal, `@inline(__always)`) follows Apple's preferred route:
it calls `timingsafe_enable_if_supported()` before the body and `timingsafe_restore_if_supported(_:)` with its token
after, so the CPU check, the speculation barrier after the write, and per-thread nesting are Apple's. Swift's `Darwin`
module doesn't export the two functions, so BytesCrypto's small C module wraps them (Bytes targets macOS 27 and iOS 27,
where the API always exists):

```swift
@inline(__always)
func withDataIndependentTiming<R: ~Copyable, E: Error>(_ body: () throws(E) -> R) throws(E) -> R {
    #if HardwareCrypto && arch(arm64) && !Portable && canImport(Darwin)
    let token = bytes_timingsafe_enable()
    defer { bytes_timingsafe_restore(token) }
    #endif
    return try body()
}
```

```c
#include <timingsafe.h>

__attribute__((warn_unused_result)) BYTES_CRYPTO_INLINE uint64_t bytes_timingsafe_enable(void) {
    return timingsafe_enable_if_supported();
}

BYTES_CRYPTO_INLINE void bytes_timingsafe_restore(uint64_t token) {
    timingsafe_restore_if_supported(token);
}
```

It wraps key derivation from a private scalar, ECDH (`sharedSecret(with:)`, which HPKE uses), and ECDSA signing, the
nonce generator included. Apple marks the API unavailable from async code, and every caller is synchronous. Tests and
our timing harness read and write the register directly, through clang's one-instruction `__builtin_arm_rsr64` and
`__builtin_arm_wsr64` builtins (`mrs` and `msr` of the register named `S3_3_C4_C2_5`), so no inline assembly is needed.
<!-- src: Bytes/Sources/BytesCrypto/DataIndependentTiming.swift, ECKeys.swift, ECDSASigning.swift; Bytes/Sources/CBytesCrypto/include/CBytesCrypto.h (`bytes_timingsafe_enable`, `bytes_dit_read`) -->

**What it costs.** An enable and restore pair takes about 38 ns on the M1 Max, against 20 ns for a bare `msr` pair and
29 ns with an `sb` added to that. On a P-256 signature that is noise: 61,638–61,659 cycles with the bare pair and
61,602–61,846 with Apple's calls.
<!-- src: CryptoComparison/RESULTS.md "Round 2 in detail", step 4 and the CryptoTiming table (M1 Max) -->

**What is still open.** DIT is not set around the AEADs, the hashes, or HMAC. At about 38 ns a call it would be 30–37%
of a 0-byte AEAD message, and we leave the symmetric ciphers without it; CryptoKit, by Apple's account, enables DIT
internally. DIT is also per thread: every operation that sets it runs on the caller's thread, and the multi-core entry
points, all of them symmetric ciphers, set none in their workers.
<!-- src: CryptoComparison/RESULTS.md "Round 2 in detail", step 4 -->

**The test.** A test checks that DIT is set inside a `withDataIndependentTiming` scope, still set after a nested scope's
restore, and back to its earlier state after the outer scope. It runs where the CPU has FEAT_DIT and the build uses
hardware cryptography, and is reported as skipped elsewhere.

Two rules follow. Wrap the whole loop that touches secrets, nonce generation and conversions included, and check the
compiled code for arithmetic after the restore: a write to the register orders memory accesses, not register arithmetic.

### 4.4 Constant time by instruction counts

**The idea.** If a function's work doesn't depend on a secret, it retires the same number of instructions whichever
secret you give it. So run one operation many times with a chosen secret, count the instructions, and compare the counts
across secrets. On macOS `proc_pid_rusage` returns the retired instructions and cycles of a process; reading it before
and after a measured loop, after an unmeasured warm-up pass, is enough. Choose secrets that stress different paths: 1,
2, the group order minus 1 and minus 2, all low bits set, only the top bit set, and a few random values. Run every
operation whose secret is a key, a scalar, a password, or the data a cipher or hash takes: signing with a given or a
derived nonce, ECDH, public-key derivation, AEAD seal and open, AES key scheduling, counter mode and CBC, the MACs,
HKDF, TLS's key schedule, PBKDF2, scrypt, BLAKE2, MD5, and the tag comparison. We run 39 such cases, in the hardware
build and in the portable one.

**The traps.** Kernel work billed to the process only adds instructions, so each secret's count is its minimum over
several runs, and the noise is the largest gap between a secret's two smallest runs (the widest spread of any secret's
runs would let one interrupted run hide a real 500-instruction difference). Run the secrets round-robin, every secret's
first run and then every second, so that a drift over time doesn't land on the secrets run last. The verdict is "same"
when the spread of the minima is within the larger of 3 × the noise and a floor of a few hundred instructions a run; a
dependence inside the operation repeats with every operation, so it still shows. Also keep the harness itself from
depending on the secret: give every secret's arguments the same length (they sit at the top of the stack, and a shorter
name moves the buffers), fill test data with a byte that is never zero (`memset` of zeros uses `dc zva` and retires
fewer instructions), and don't branch on the result of the comparison under test.
<!-- src: Tools/ct-check (`--gates`, `--floor`); Bytes/ct-gates.tsv (39 rows); CryptoComparison/RESULTS.md "2026-12-21: gates (G1, G2)" and "wave 3 gate fixes"; LESSONS.md "Noise as the widest spread lets one outlier hide the signal" -->

**What it finds.** On an idle M3 Ultra, the P-384 operations (about 2 million instructions each) spread by 12–24
instructions between secrets against noise of 17–21, the AEAD rows keyed by the secret by 0.1 or less an operation, and
the tag comparison by nothing. A positive control, ECDSA verification over different digests, which is variable time by
design, differs by 3,459 instructions against noise of 63 (M1 Max), so the check can see a difference of that size.
<!-- src: CryptoComparison/RESULTS.md "wave 3 gate fixes" (quiet machine: default P-384 spreads 11.8–24.3, noise 16.6–21.0; GCM keyed rows 0.0–0.1; `tag-compare` 0.0); Bytes/Benchmarks/RESULTS.md "2026-11-28, latest" (control 3,459 against 63, M1 Max) -->

The figure explains the method on an invented dataset, then shows the two real rows.

<!-- viz: co-ct-check -->
Each secret's minimum over the repeats; noise = the largest gap between a secret's two smallest runs; "same" when the
spread of the minima is within max(T, 3 × noise).

| Rows | Spread | Noise | Verdict |
|---|---:|---:|---|
| P-384 operations (7 secrets, 5 repeats, M3 Ultra) | 12–24 | 17–21 | same |
| Positive control: ECDSA verification over different digests (M1 Max) | 3,459 | 63 (limit 189) | differs |
<!-- /viz -->

**What counts cannot see.** A secret-dependent branch whose two sides run the same number of instructions, and anything
about addresses: two runs that touch different cache lines retire the same instructions. Counts catch a secret-dependent
loop or a path of different length; the review of 4.5 covers the rest.

### 4.5 Reviewing branches and table loads in the disassembly

**Branches.** Disassemble the function (`xcrun objdump -d --no-show-raw-insn --symbolize-operands`) and list every
conditional branch: `b.cond`, `cbz`, `cbnz`, `tbz`, `tbnz`. A backward branch is a loop's. Each forward branch must test
a public value, so trace it to its compare. Do the same for every copy of a function the compiler inlined, and repeat
after any change that inlines more into code that handles a secret.

**Loads.** A load whose address comes from data (`ldr x0, [x1, x2]`, with `x2` computed from the input) can leak through
the cache even though it retires the same instructions. Every such load must be indexed by something public: a loop
counter, a length, a public exponent's digit, or a constant table's position. BytesCrypto's symmetric ciphers, hashes,
MACs, key derivation, and curve code have no table load indexed by a secret.
<!-- src: CryptoComparison/RESULTS.md "2026-12-21: gates (G1, G2)", "Portable object, statically" (`--loads`, `--branches`) -->

**Loops that must stay the loops.** A third check holds the compiled hot loops to what they were designed to be. Each
rule names a function, instructions its loop must contain, and instructions or calls it must not: a script disassembles
the optimized build, finds the loops, and fails on any rule. A `nobranch` rule fails if a function has a conditional
branch of given kinds at all, which is how the tag comparison, the field's selections, and the range check of 4.2 are
held.

| Function | Must contain | Must not contain |
|---|---|---|
| `AES.counterModeBatches12`, `counterModeBatches` | `aese`, `aesmc` | `bl`, `blr` |
| `AESGCM.sealBatches`, `openBatches`, `absorbBatches` | `pmull`, `pmull2`, `eor3`, `zip1`, `zip2` (and `aese`, `aesmc` where it encrypts) | `bl`, `extr` |
| `ChaCha20.xor`, `seal`, `open` | `add`, `eor`, `usra` | `bl`, `blr` |
| `SHA1`, `SHA256`, `SHA512Core` `compressWithInstructions` | the hash's `sha*` instructions | `bl`, `blr` |
| `RSAModulus.multiply`, `square`, `reduce` | `umulh`, `adcs`, `cinc` | `bl`, `brk`, stack operands |
| `P256Field.inverted`, `P256Scalar.inverted` | `umulh`, `adcs` | `bl`, `mrs`, `msr` |
| `JacobianPoint.combSelect` | `cmeq.2d`, `and.16b`, `orr.16b` | `bl`, `blr` |
| `constantTimeEquals` | `eor.16b`, `orr.16b` | `bl`, `blr`, `cbnz`, `tbz`, `tbnz` |
| the curve, field, AEAD, hash, KDF, and RSA functions | | `_checkIndex`, `swift_allocObject`, `swift_once` |
| `Residue.init(canonicalWords:)` | | `b.lo`, `b.hs`, and the other ordered conditions |
<!-- src: Bytes/codegen-gates.tsv (the rows condensed) -->

None of these rules is a constant-time check by itself. Together with the counts of 4.4 they cover different failures: a
changed path length, a secret-dependent branch or load, and a loop that quietly stopped being the loop that was
measured.

### 4.6 Wiping secrets

Clearing a buffer that is about to be freed or leave scope is a dead store, and the optimizer may delete it. BytesCrypto
clears secrets in one place, `secureZero`, which calls `memset_s` (C11, K.3.7.4.1) on Darwin and `explicit_bzero` with
glibc. It is used for scrypt's scratch, `SecretBytes`' storage in its `deinit`, `withRawRepresentation`'s stack buffer,
HMAC's padded key and keyed states, PBKDF2's intermediate words, RFC 6979's K, V, and candidate T, the private-key
candidates of key generation, and the decoded DER of a PEM private key. Clearing HMAC's padded key costs about 60
instructions a MAC made: +4.8% on HMAC-SHA256 over 64-byte messages, +5.2% on HKDF (M1 Max), and we pay it.
<!-- src: Bytes/Sources/BytesCrypto/Secrets.swift (`secureZero`), call sites in KeyDerivation.swift, ECDSASigning.swift, ECKeys.swift, Scrypt.swift; Bytes/Benchmarks/RESULTS.md "2026-11-28, latest" ("HMAC clears its padded key"), M1 Max -->

Wiping one copy is only as good as the copies on the way: a key can survive in the file's bytes and in PEM's decoded DER
after `SecretBytes` takes its copy. BytesCrypto clears the DER it decodes from a PEM private key, and you should clear
your own buffers the same way (`secureZero(_:)` is public). A `String` cannot be cleared: a private key read as PEM text
leaves that text to the allocator, as the `SecretBytes` documentation says. Why `SecretBytes` is a class and not a
`~Copyable` value is [§2.10](#210-secrets).

### 4.7 What is variable time, deliberately

[CRYPTO-FOUNDATIONS §9.4](CRYPTO-FOUNDATIONS.md#94-what-is-deliberately-variable-time) lists the cases; here is why each
is safe as the code uses it.

**Verification.** ECDSA and RSA verification handle only public values: the key, the message, the signature. The
non-adjacent forms, the branching point formulas, the binary inversion of s (§3.10), and RSA's long division and public
exponent (§3.11) leak nothing an attacker does not already have. A comment at each site says the function is for public
values only.

**scrypt.** ROMix's second loop reads V[j] at an index computed from the data, which depends on the password: its memory
accesses are password-dependent by design, the price of being memory-hard
([§3.7](#37-scrypt-memory-and-a-chain-that-stays-scalar), [CRYPTO-FOUNDATIONS §5.6](CRYPTO-FOUNDATIONS.md#56-scrypt)).
Where an attacker can watch the cache of the machine deriving the key, a data-independent design is the answer: Argon2id
computes its first pass's first two slices with Argon2i's data-independent indexing ([RFC 9106
§3.4.1.3](https://www.rfc-editor.org/rfc/rfc9106#section-3.4.1.3)). BytesCrypto does not implement Argon2.

**Parsing.** Reading a private key checks its range with ordinary comparisons, and compares an embedded public key with
the derived one without masks. Both answer only whether the key is well formed. The key derivation itself, d·G, runs in
constant time under DIT.


## 5. Allocation-free, syscall-free, and typed errors

Every single-threaded operation BytesCrypto measures runs without a heap allocation and without a system call: a seal,
an open, a hash, a signature, a key derivation, a certificate parse. The one exception is PEM decoding (3 mallocs, for
the decoded DER array). The multi-core forms are the other exception: `DispatchQueue.concurrentPerform` allocates and
makes system calls, about 7 mallocs and 6 system calls a call. This section shows how that is checked (5.1), which
constructs produce the zeros (5.2), the traps that break them (5.3), and how errors travel without allocating (5.4). The
general techniques are in [OPTIMIZATION.md §6](OPTIMIZATION.md#6-allocation-free-code); what a gate measures is in
[FOUNDATIONS.md §5.3](FOUNDATIONS.md#53-allocation-gates).

### 5.1 The allocation gates

A **zero-malloc gate** is a package-benchmark threshold holding `"mallocCountTotal" : 0` for one benchmark:
`swift package benchmark thresholds check` fails (nonzero exit) if that benchmark's p90 malloc count rises above it, and
a plain benchmark run doesn't consult the thresholds. BytesCrypto has 26, each counting mallocs and system calls:

| Area | Operations gated |
|---|---|
| AEADs and AES | AES-128-GCM, AES-256-GCM, and ChaCha20-Poly1305 seal and open; AES-CTR; the CBC decryptor |
| Hashes and KDFs | HMAC and HKDF, SHA-224, MD5, BLAKE2s and BLAKE2sp, PBKDF2-SHA-1, scrypt with the caller's scratch |
| Curves and HPKE | ECDH P-256 and P-384, ECDSA signing and verification on both, HPKE seal and open |
| RSA | PKCS #1 v1.5 and PSS verification, public-key parsing |
| TLS and X.509 | TLS record sealing and opening, X.509 parsing and reading every field |
| Exceptions | PEM public-key parsing (3 mallocs, no system calls); the four-lane multi-core ciphers over 1 MB (held near 44 mallocs and 42 system calls for six calls) |

All but the two exceptions are zero. The public API is also measured from another package, as a client calls it,
including compression pipelines that end in TLS records.
<!-- src: Bytes/Thresholds/CryptoBenchmarks.Allocations:*.p90.json (26 files); BytesCompression/Thresholds (pipeline rows); Bytes/Benchmarks/RESULTS.md "2026-12-21: `CryptoBenchmarks`" -->

Our comparison package (§8) counts allocations and system calls for every implementation, in rows of their own, apart
from the timing rows. The split matters twice: package-benchmark's malloc interposer costs about 10% and shifts
instruction counts, so a row that counts mallocs can't also be timed; and `syscalls` is process-wide on Darwin, so
Dispatch's thread wake-ups would count against whatever row is running.
<!-- src: CryptoComparison/RESULTS.md "Method" -->

Allocations per operation on the M1 Max:

| Implementation | Mallocs and system calls |
|---|---|
| Bytes | none on every single-threaded row but PEM parsing (3) |
| CryptoKit | AEADs 26–32 a message; HPKE 151; PEM parsing 27 |
| swift-crypto | AEADs 4–9; HPKE 137–138 |
| BoringSSL | X.509 parse 178–236; RSA 5–27; HPKE 43–53 |
| Security | key generation 24,000–36,000 mallocs and 45 system calls |
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: the final run", the allocation paragraph, and its baselines (M1 Max) -->


### 5.2 Where the zeros come from

No single trick produces the zeros. Each operation's state has a fixed size known when the code is compiled, so it can
live on the stack or in the caller's memory, and the API is shaped so that the caller provides whatever has a size known
only at run time.

- **Results as `InlineArray` values.** A tag is `InlineArray<16, UInt8>` (`AESGCM.seal(_:nonce:authenticating:)`), a
  digest `InlineArray<32, UInt8>` (`SHA256.finalize()`, `SHA256.hash(_:)`), a public key's X9.63 form
  `InlineArray<65, UInt8>` (`P256.PublicKey.x963Bytes`). Returned values go in registers or the caller's stack frame.
- **State as stored values.** `HMAC` holds its keyed hash state by value (`HMAC.inner`), so a MAC per message is a copy
  of a struct. In the hardware build, `AESGCM` computes its hash key's powers once, in `init(key:)`, into `powers` and
  `powerSums`, two `InlineArray<9, SIMD2<UInt64>>` (H¹…H⁹ and each power's halves XORed for Karatsuba): 288 bytes inside
  the value. (A portable `AESGCM` holds only the cipher and H.)
- **Spans in, spans out.** Messages are `inout MutableRawSpan`, inputs `RawSpan`, outputs `inout MutableRawSpan`: the
  caller owns every buffer, and sealing and opening work in place.
- **Stack workspaces.** RSA's Montgomery arithmetic runs on pointers into one stack `InlineArray`
  (`RSAModulus.withWorkspace`), sized by the modulus' limb count, a generic value parameter (`RSAModulus<limbs>`).
- **Scratch from the caller.** scrypt's table, 16 MiB at N = 2¹⁴ and r = 8, comes from the caller:
  `Scrypt.scratchByteCount(cost:blockSize:parallelism:lanes:)` sizes it and
  `Scrypt.deriveKey(password:salt:cost:blockSize:parallelism:lanes:scratch:into:)` uses it.
- **Contexts as values, dispatch without existentials.** TLS and HPKE pick their cipher at run time through `KeyedAEAD`,
  an internal struct of two optionals (`AESGCM`, `ChaCha20Poly1305`) whose `mutating` methods are `@inline(__always)`:
  no protocol existential, no box, and the cipher reached in place instead of copied out of a record protection's
  storage.
- **Fixed-size forms beside the array forms.** `x963Bytes`, `compressedBytes`, `rawBytes`, and
  `withRawRepresentation(_:)` (which lends a private key's bytes from a stack buffer and clears it) each remove an array
  per call.
- **Multi-core results.** The lanes of §6 write their partial MACs into an `InlineArray<64, UInt64>` (GHASH: two words a
  lane) or `InlineArray<96, UInt64>` (Poly1305: three words a lane), sized for the 32-lane maximum.
<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift (`seal`, `powers`, `powerSums`), SHA.swift (`SHA256.finalize()`, `hash(_:)`), KeyDerivation.swift (`HMAC.inner`), RSA.swift (`RSAModulus<let limbs: Int>`, `withWorkspace`), Scrypt.swift (doc comment: "16 MiB for N = 2¹⁴, r = 8"), AEAD.swift (`struct KeyedAEAD`), NISTCurves.swift (`x963Bytes`, `compressedBytes`, `rawBytes`, `withRawRepresentation`), ParallelCiphers.swift (`laneHashes`, `laneMACs`); LESSONS.md "An enum over two ciphers costs nothing when its methods are `@inline(__always)`" -->

**The rule:** the span, `InlineArray`, and `…Bytes` forms don't allocate; the `[UInt8]` and `String` forms do. These are
the public members that return an array or a string, so each allocates once per call:

| Type | Allocating members |
|---|---|
| `P256`, `P384` keys and signatures | `x963Representation`, `compressedRepresentation`, `derRepresentation`, `rawRepresentation`, `pemRepresentation` |
| `RSA.PublicKey` | `modulusBytes`, `pkcs1DERRepresentation`, `derRepresentation`, `pemRepresentation` |
| `HMAC` | `finalize() -> [UInt8]` (`finalize(into:)` doesn't allocate) |
| `HPKE.Sender` | `seal(_:authenticating:) -> [UInt8]`; `encapsulatedKey`, a new array on every read (the fixed-size `encapsulatedKeyBytes` is `package`) |
| `HPKE.Recipient` | `open(_:authenticating:) -> [UInt8]` |
| PEM and X.509 | `X509Certificate.decodePEM(_:)` and `PEM.decodeAll(_:label:)` (`[[UInt8]]`), `PEM.decode(_:label:)`, `PEM.encode(_:label:)` (a `String`), `X509Name.commonName` (a `String`) |
| `Scrypt` | `deriveKey(password:salt:cost:blockSize:parallelism:lanes:into:)`, without caller scratch: one buffer, cleared before it is freed |
<!-- src: Bytes/Sources/BytesCrypto/NISTCurves.swift, RSA.swift (`modulusBytes` … `pemRepresentation`), KeyDerivation.swift (`HMAC.finalize() -> [UInt8]`), HPKE.swift (`encapsulatedKeyBytes` is `package let`, `encapsulatedKey` is `[UInt8](copying:)`, `seal(_:authenticating:) -> [UInt8]`, `open(_:authenticating:) -> [UInt8]`), DER.swift (`PEM.decodeAll`, `decode`, `encode`), X509Certificate.swift (`decodePEM`, `commonName: String?`), Scrypt.swift (the allocating `deriveKey`) -->

PEM parsing is the one measured Bytes row that allocates (3 mallocs, against CryptoKit's 27): its decoded DER is an
array.

### 5.3 The traps

Each of these breaks a zero, or adds a hidden runtime call or copy to a hot path. Each has a symptom you can measure and
a way to find it: count instructions per operation, count mallocs, and search the disassembly for calls (`bl`) to the
runtime.

| Trap | Symptom | Fix |
|---|---|---|
| A function past the inliner's budget keeps `InlineArray`'s index checks as calls, even for constant indices | P-256 ECDH runs 1.94 M instructions instead of 0.816 M, with 5,383 call sites of `InlineArray._checkIndex` in the ladder | point doubling and addition `@inline(never)`, each small enough to fold its own checks |
| An `InlineArray` passed through helpers is copied | bitsliced AES: 33 `memcpy` calls a batch, 22 ms a megabyte | the eight planes as a struct's eight stored properties: 4.3 ms |
| An `InlineArray` passed by value into a function | a `memcpy` of a 512-byte table at every step of an inversion, whose cost follows the stack's alignment: a mode of about 190 instructions in which a leak could hide | read the table through its `span` |
| An `InlineArray` stored in a value and indexed by a variable | the whole table copied to the stack around every access | constant indices, or one specialization per count |
| One generic parameter left unbound keeps everything below it unspecialized | a P-256 signature at 14.9 M instructions against 2.04 M | split the part generic in the hash (the nonce's HMAC) from the curve arithmetic, which is called where every type is known |
| State captured by nested functions lives in memory behind access checks | SHA-512 with 12 `swift_beginAccess` calls a block, 638 instructions a block against 519 | structs with `mutating` methods |
| `InlineArray.subscript(unchecked:)` and `.span` on a `borrowing` parameter copy the array first | RSA: 256–512 bytes copied per call | pointers into one stack workspace, each index's range stated at its `unsafe` |
| A lazily computed global is a `swift_once` check on every read | verification's generator table | literal tables, generated once and compiled in as static data |
| Strict memory safety on a class with pointer storage | the compiler flags `SecretBytes` ("has storage involving unsafe types") | `@safe` on the class; every read of the stored pointer, even its count, marked `unsafe` |
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 0", "phase 3, the curves", "phase 9", "2026-12-21: P-256 order and field products"; Bytes/Benchmarks/RESULTS.md "Crypto cleanup (2026-11-19)", "2026-11-28, latest"; Bytes/Benchmarks/RESULTS-rsa.md v4; LESSONS.md (the matching entries) -->

Two of these deserve a sentence more. The index-check trap can be set off by a change to access levels alone
(`internal` to `package`), which moves the inliner's decisions although no line of the ladder changes. The partial
specialization trap is invisible in the source: a signing function generic in its hash, called from another module with
the hash still generic, runs its whole body generic, curve arithmetic included, although the curve is concrete. Swift
does not specialize a function for some of its generic parameters and not others.
[§3.10](#310-ecdsa-verification-and-signing) has the signing side of that story;
[OPTIMIZATION.md §5](OPTIMIZATION.md#5-inlining-and-specialization) has the mechanism.

Two more hidden allocations to look for in new hot code: a `var` pointer assigned in branches and borrowed by a span is
heap-boxed, and nested functions that capture state are boxed. Both show up as calls to `swift_allocObject`.


### 5.4 Typed throws and the error model

Every throwing API names its error type, so a failure costs no allocation and the caller switches on cases.

- **`throws(BytesError)`** on the AEADs' `open`, on parsing (keys, signatures, DER, PEM, X.509), on RSA key
  construction, on `Scrypt`, and on `HPKE`.
- **`BytesError` on the TLS record stages.** `TLSRecordSealer` and `TLSRecordOpener` conform to Bytes' pipeline
  protocol, whose failure type is `BytesError`. The sealer throws `.invalidValue`. The opener throws `.mismatch` for a
  record that fails authentication, `.insufficientData` for a stream that ends inside a record, and `.invalidValue`
  otherwise. The TLS alert behind each is used within the package.

`BytesError` has nine cases. BytesCrypto throws five:

| Case | When |
|---|---|
| `.mismatch` | a tag didn't match (an AEAD's or HPKE's `open`, a TLS record); a DER element of an unexpected type |
| `.invalidValue` | a parameter out of range (scrypt's N, r, p), malformed DER or PEM, a tag that isn't 16 bytes, a message over the limit on `open`, more than 64 X.509 extensions |
| `.insufficientCapacity` | scrypt's scratch smaller than `scratchByteCount` says |
| `.insufficientData` | an element, key, or TLS record cut short; PEM text with no block; a sealed HPKE message shorter than its tag |
| `.trailingData` | bytes after a complete DER element where the format allows none |

The other cases (`.limitExceeded`, `.unsupported`, `.checksumMismatch`, `.misaligned`) never come from BytesCrypto.
<!-- src: Bytes/Sources/Bytes (`BytesError`); `grep -oh 'throw \.' Bytes/Sources/BytesCrypto`; TLSRecord.swift (`TLSAlert` is `package`) -->


**Why `do throws(E)`.** A plain `do { } catch` around a call that throws a typed error catches `any Error`, and
converting the error to an existential boxes it: a heap allocation on the failure path, and lost type information on
every path. `do throws(E)` keeps the clause typed ([FOUNDATIONS.md
§4.8](FOUNDATIONS.md#48-typed-throws-and-error-boxing), [OPTIMIZATION.md, technique
4](OPTIMIZATION.md#technique-4-typed-throws-without-boxing)). BytesCrypto uses the form where it translates errors: the
PEM decoder runs Bytes' Base64 decoder inside `do throws(LocatedBytesError)` and maps any failure to `.invalidValue`,
and the TLS sealer runs its loop inside `do throws(TLSAlert)`, stores the alert, and throws `.invalidValue`. You do the
same when you call it:

```swift
var span = message.mutableSpan
var bytes = MutableRawSpan(mutating: &span)
do throws(BytesError) {
    try aead.open(&bytes, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: tag.span.bytes)
    // `message` now holds the plaintext.
} catch .mismatch {
    // Forged or damaged: `message` holds the ciphertext it was given.
} catch {
    // `error` is a BytesError here: .invalidValue (a tag that isn't 16 bytes, a message over the limit).
}
```
<!-- src: Bytes/Sources/BytesCrypto/DER.swift (`decodeBase64`), TLSRecord.swift (`TLSRecordSealer.transform`); the snippet's shape type-checked in probes/co-d/typed-catch.swift with a stand-in for BytesError and the AEAD (`xcrun swiftc -typecheck`, Xcode 27.3, Swift 6.4.4) -->

**Programmer errors trap, data errors throw.** A wrong nonce or key size is a bug in the caller and stops the program
with a `precondition`; anything that arrives over the wire is data and throws. The AEADs draw the line this way:

| Condition | `seal` | `open` |
|---|---|---|
| key not 16, 24, or 32 bytes (`AES`, `AESGCM`), or not 32 (`ChaCha20Poly1305`) | precondition, in `init(key:)` | (same init) |
| nonce not 12 bytes | precondition | precondition |
| message over `maximumMessageByteCount` | precondition | throws `.invalidValue` |
| tag not 16 bytes | (seal makes it) | throws `.invalidValue` |
| tag doesn't match | | throws `.mismatch`, buffer restored |
<!-- src: Bytes/Sources/BytesCrypto/AES.swift (`init(key:)` precondition), AESGCM.swift (`seal` and `counterBlocks` preconditions, `open`'s guard and throws), ChaCha20Poly1305.swift (`init(key:)`, `seal`, `open`) -->

Errors never carry secrets: `BytesError` and `TLSAlert` are enums without payloads, so an error can be logged, compared,
and sent without leaking a byte of a key or a plaintext.

---

## 6. Multi-core: `ParallelCiphers`, TLS lanes, scrypt lanes

One M3 Ultra core seals TLS records at 6.4 GB/s with AES-128-GCM and 2.3 GB/s with ChaCha20-Poly1305. A long message can
go further on several cores, but an AEAD's tag covers the whole message, so the cores have to cooperate without a second
pass over the data. This section shows how BytesCrypto splits a message (6.1), how each lane finds its counter (6.2),
the algebra that joins the lanes' MACs (6.3, 6.4), how a failed open stays safe (6.5), the two other forms of
parallelism, TLS records and scrypt (6.6), and the measurements (6.7). The counter layouts are [CRYPTO-FOUNDATIONS
§3.4](CRYPTO-FOUNDATIONS.md#34-counter-mode-and-its-three-layouts); GHASH and Poly1305 are §4.2 and §4.5 of [From Bits
to Ciphertext §4](CRYPTO-FOUNDATIONS.md#4-authenticated-encryption-gcm-chacha20-poly1305).
<!-- src: OPTIMIZATION.md "TLS records sealed in parallel": Bytes/Benchmarks/RESULTS.md (M3 Ultra): 1-lane AES-128-GCM 6.4 GB/s and ChaCha20-Poly1305 2.3 GB/s sealing 4 MB records -->

### 6.1 Chunks, lanes, and the thresholds

A **lane** is one iteration of `DispatchQueue.concurrentPerform`, which Dispatch runs on its worker threads; a **chunk**
is the part of the message one lane handles. `parallelChunks(_:lanes:unit:minimum:)` decides both from lengths alone:

```swift
let lanes = min(max(lanes, 1), ParallelCiphers.maximumLanes, count / minimum)
guard lanes > 1 else { return (1, count) }
let share = (count &+ lanes &- 1) / lanes
let chunkSize = (share &+ unit &- 1) / unit &* unit
return ((count &+ chunkSize &- 1) / chunkSize, chunkSize)
```
<!-- src: Bytes/Sources/BytesCrypto/ParallelCiphers.swift, `parallelChunks(_:lanes:unit:minimum:)` (its body) -->

- **Lanes:** at most the caller's `lanes`, at most `ParallelCiphers.maximumLanes` (32), and at most one per
  `ParallelCiphers.minimumChunk` (64 KiB) of message. A message under two minimum chunks, 128 KiB, runs serially on
  the caller's thread. The 64 KiB threshold is an estimate (a few microseconds for a lane's wake-up and the combining),
  not a tuned value. The cost per call is larger than that: on the M1 Max, AES-128-CTR over 1 MB takes 61 µs on 8 lanes
  against 88 µs serially, where a linear split would take about 11 µs, so tens of microseconds a call don't scale.
- **Unit:** every chunk but the last is a whole number of the serial code's batches, so each lane runs the serial
  stitched loop from its first byte: **192 bytes** for AES-CTR (the twelve-block kernel), **128** for AES-GCM (the
  eight-block stitched loop), **512** for ChaCha20-Poly1305 (the eight-block loop, 64 bytes a block).
- **Default:** `ParallelCiphers.defaultLanes` is the performance cores (`sysctlbyname("hw.perflevel0.logicalcpu")`), or
  every online core where the system doesn't say.
- **Blocking:** the calls block their thread until every lane is done. From Swift concurrency that holds a
  cooperative-pool thread for the message's time, so call them from a dedicated thread, or offload them with
  BytesAsync's `offloaded(to:)` (BytesAsync is the Bytes library for async pipelines; [OPTIMIZATION.md, BytesAsync's
  offload](OPTIMIZATION.md#42-bytesasync-offloading-synchronous-work)).
<!-- src: Bytes/Sources/BytesCrypto/ParallelCiphers.swift: the header comment, `ParallelCiphers.maximumLanes` (32), `minimumChunk` (64 × 1024, and its doc comment), `defaultLanes`, the `unit:` arguments 192, 128, 512 in `AES.counterMode(_:counter:lanes:)`, `AESGCM.seal(…, lanes:)`, `ChaCha20Poly1305.seal(…, lanes:)`; `Tools/bench-table CryptoComparison --pivot Bytes --metric 'wall clock' cmp-final-optimized`, AES-128-CTR 1 MB: 88 µs serial, 61 µs on 8 lanes (88 / 8 = 11), M1 Max -->

The API is the serial API plus `lanes:` ([§2.11](#211-multi-core-entry-points)), and its result is byte for byte the
serial result:

```swift
let aead = AESGCM(key: key.span.bytes)
var span = message.mutableSpan
var bytes = MutableRawSpan(mutating: &span)
let tag = aead.seal(&bytes, nonce: nonce.span.bytes, authenticating: aad.span.bytes, lanes:
ParallelCiphers.defaultLanes)
```
<!-- src: Bytes/Tests/BytesCryptoTests/ParallelCiphersTests.swift, `aesGCM(lengths:lanes:)` (the same calls, there with `laneCount`) -->

```mermaid
flowchart TD
    M["message, count bytes"] --> S["parallelChunks: up to min(lanes, 32, count / 64 KiB) chunks"]
    S --> L1["lane 1: serial stitched code from the start"]
    S --> L2["lane 2: serial code, counter advanced"]
    S --> L3["lane c: serial code, counter advanced"]
    L1 --> G1["g1: chunk 1's MAC from zero"]
    L2 --> G2["g2: chunk 2's MAC from zero"]
    L3 --> G3["gc: chunk c's MAC from zero"]
    A["AAD absorbed first"] --> C["combine in order: y = y·H^L xor g, or h = h·r^L + g"]
    G1 --> C
    G2 --> C
    G3 --> C
    C --> T["lengths block, then the tag"]
```

### 6.2 Counter mode: advance by the chunk's start

Counter mode makes every block's keystream from its own counter value, so a lane needs only the counter at its
chunk's first block. Each lane copies the starting counter and calls `AES.Counter.advance(by:)` with its chunk's offset
in blocks (`offset >> 4`); `advance(by:)` adds in each layout's own way: the low 64 bits with a carry into the high
ones for WinZip's little-endian layout, the last four bytes wrapping for GCM's `bigEndian32` (GCM's inc32), the last
eight wrapping for CommonCrypto's `bigEndian64`. ChaCha20 needs no type for it: a lane's block counter is
`1 + offset >> 6`, block 0 having made the Poly1305 key.
<!-- src: Bytes/Sources/BytesCrypto/AES.swift, `AES.Counter.advance(by:)` (package; precondition "A counter advanced mid-block"); ParallelCiphers.swift, `AES.counterMode(_:counter:lanes:)`, `AESGCM.laneHashes`, `ChaCha20Poly1305.laneMACs` ("Block 0 made the Poly1305 key; the message starts at block 1") -->

The caller's counter must end where the serial form leaves it, so that a stream can continue in the next call. After
the lanes finish, `AES.counterMode(_:counter:lanes:)` advances the caller's counter past every whole block and, when
the message ends mid-block, encrypts the next counter block and keeps its unused bytes as pending keystream, as the
serial form does. A counter that already holds pending keystream from an earlier call starts the message mid-block;
that call runs serially rather than split. `ParallelCiphersTests.counterModeMatchesSerial` checks the counter left
behind by continuing each stream with a second, serial call, for every layout started just below its wrapping point.
<!-- src: Bytes/Sources/BytesCrypto/ParallelCiphers.swift, `AES.counterMode(_:counter:lanes:)` (`guard chunks > 1, counter.pendingCount == 0`; the advance and pending keystream after the lanes); Bytes/Tests/BytesCryptoTests/ParallelCiphersTests.swift, `counterMode(lengths:lanes:)` -->

### 6.3 Combining GHASH: y ← y·Hᴸ ⊕ g

GHASH over blocks X₁ … X_m with hash key H is a polynomial in H, and that is what makes it split
([From Bits to Ciphertext §4.1](CRYPTO-FOUNDATIONS.md#41-authenticating-with-a-polynomial-universal-hashing)):

```text
y₀ = 0,  yᵢ = (yᵢ₋₁ ⊕ Xᵢ)·H                     so   y_m = X₁·Hᵐ ⊕ X₂·Hᵐ⁻¹ ⊕ … ⊕
X_m·H

Cut after block k; chunk B, the blocks after the cut, has L = m − k blocks.
GHASH of chunk A from zero:  g_A = X₁·Hᵏ ⊕ … ⊕ X_k·H
GHASH of chunk B from zero:  g_B = X_(k+1)·Hᴸ ⊕ … ⊕ X_m·H

g_A·Hᴸ = X₁·Hᵏ⁺ᴸ ⊕ … ⊕ X_k·H¹⁺ᴸ = the first k terms of y_m
y_m    = g_A·Hᴸ ⊕ g_B
```

With more chunks the same step repeats in order: start from the GHASH of the associated data, then for each chunk y ←
y·Hᴸ ⊕ g, where L is that chunk's block count and g its GHASH from zero. No byte of the message is read twice. In the
code, each lane returns its chunk's g (`AESGCM.sealChunk`, `openChunk`), and `AESGCM.combine` folds them:

```swift
let full = Self.power(hashKey, chunkSize &>> 4)
var y = start
for chunk in 0..<chunks {
    let length = min(chunkSize, count &- chunk &* chunkSize)
    let factor = length == chunkSize ? full : Self.power(hashKey, (length &+ 15) &>> 4)
    let product = multiply(y, factor)
    y = FieldElement(low: product.low ^ hashes[2 &* chunk], high: product.high ^ hashes[2 &* chunk &+ 1])
}
```
<!-- src: Bytes/Sources/BytesCrypto/ParallelCiphers.swift, `AESGCM.combine(_:_:chunks:chunkSize:count:)` (its body), `sealChunk`, `openChunk`, `power(_:_:)` -->

- **Hᴸ by square-and-multiply** (`AESGCM.power`), branching on the bits of L. L is a chunk length, public like every
  length here, so branching on it leaks nothing. Every full chunk shares one power; only the last chunk computes its
  own.
- **The last chunk's L** counts its final partial block as a whole one, `(length + 15) >> 4`, because GHASH pads that
  block with zeros. Every other chunk is a multiple of 128 bytes.
- **The lengths block and J₀** come after the combination, as in one pass (`finishTag`).
- **GCM's limits are checked once**: the whole message's 2³⁶ − 32 bytes (`maximumMessageByteCount`); the lanes' counters
  wrap as the serial counter would, since `advance(by:)` implements inc32.

<!-- viz: co-parallel-combine -->
<!-- web -->The figure computes GHASH in GF(2¹²⁸) and Poly1305 mod 2¹³⁰ − 5 with live big-integer arithmetic. It animates the data
flow first: the message's blocks are cut into chunks (the first six are drawn),<!-- /web --><!-- book: The message's blocks are cut into chunks, --> each chunk goes to its own lane and is
hashed from zero into g, and the g values are folded in chunk order into the running value by powers of the key, giving
the one MAC a serial pass computes. Its two published checks, written out:

**GHASH, McGrew and Viega's test case 3** (H = `b83b533708bf535d0aa6e52980d53b78`; the four ciphertext blocks C₁…C₄ and
the lengths block `00000000000000000000000000000200`), cut into chunks of 2, 2, and 1 blocks:

| Chunk | Blocks | Factor | g (chunk's GHASH from zero) | y after the chunk |
|---|---|---|---|---|
| 1 | C₁, C₂ | H² | `b714c9048389afd9f9bc5c1d4378e052` | `b714c9048389afd9f9bc5c1d4378e052` |
| 2 | C₃, C₄ | H² | `473f990a409a55fe9d86b7c2c8489973` | `4796cf49464704b5dd91f159bb1b7f95` |
| 3 | lengths | H¹ | `a1631c83794209dd258cf5ce2d09b120` | `7f1b32b81b820d02614f8895ac1d4eac` |

The last y is the GHASH the specification prints, `7f1b32b81b820d02614f8895ac1d4eac`, and what one pass computes.
(The code applies the lengths block after combining; putting it in the last chunk is the same algebra.)

**Poly1305, RFC 8439 §2.5.2** (r = `806d5400e52447c036d555408bed685` clamped; "Cryptographic Forum Research Group" as
three blocks m₁, m₂, m₃, each with its 2^(8·length) bit), cut 2 + 1:

| Chunk | Blocks | Factor | g (from zero) | h after the chunk |
|---|---|---|---|---|
| 1 | m₁, m₂ | (none: the first chunk starts from 0) | `2d8adaf23b0337fa7cccfb4ea344b30de` | `2d8adaf23b0337fa7cccfb4ea344b30de` |
| 2 | m₃ | r¹ | `17dab8adcce0b919abba0cbfa53974938` | `28d31b7caff946c77c8844335369d03a7` |

h + s mod 2¹²⁸, as 16 little-endian bytes, is `a8061dc1305136c6c22b8baf0c0127a9`, the tag RFC 8439 prints. <!-- web -->The figure's
second tab shows the measured rows of §6.7 as bars, one lane against eight.<!-- /web -->
<!-- /viz -->
<!-- src: the values computed by probes/co-d/check-combine.mjs (node, BigInt), which also checks GHASH against node:crypto's AES-GCM tag (tag ⊕ E(K, J₀)) and Poly1305 against node's ChaCha20-Poly1305 tags; published values: McGrew and Viega, "The Galois/Counter Mode of Operation (GCM)" (2005 revision), Appendix B, test case 3 (GHASH 7f1b32b81b820d02614f8895ac1d4eac); RFC 8439 §2.5.2, https://www.rfc-editor.org/rfc/rfc8439#section-2.5.2 (clamped r 806d5400e52447c036d555408bed685, tag a8:06:1d:c1:30:51:36:c6:c2:2b:8b:af:0c:01:27:a9) -->

### 6.4 Combining Poly1305: h ← h·rᴸ + g mod 2¹³⁰ − 5

Poly1305's accumulator follows the same recurrence with integer arithmetic mod p = 2¹³⁰ − 5: h ← (h + mᵢ)·r. The
derivation of 6.3 carries over with ⊕ replaced by + mod p, so a chunk's accumulator from zero, g, joins as h ← h·rᴸ + g
(§4.5 of [From Bits to Ciphertext §4](CRYPTO-FOUNDATIONS.md#4-authenticated-encryption-gcm-chacha20-poly1305) builds the
field). One detail changes the arithmetic:

- **rᴸ isn't clamped.** The serial `Poly1305.absorb` multiplies by r in radix 2⁶⁴ and relies on the clamp: RFC 8439
  clears r's top four bits of every 32-bit word and the low two bits of its upper three words, so the products' sums
  stay small enough to fold with `s1 = r1 + r1 >> 2` ([§3.4](#34-poly1305-limbs-and-stitching-with-chacha20)). A power
  of r has no such shape. The combination therefore uses a general product, `Poly1305.multiply`: it takes three 64-bit
  words (each value below 2¹³²), splits each into **five 26-bit limbs** (poly1305-donna-32's product, every column sum
  below 2⁶¹), and returns three words **partially reduced, below 2¹³¹**. rᴸ comes from `Poly1305.power`,
  square-and-multiply on the public L.
- **Padding and lengths as in one pass.** The associated data is absorbed first with its padding (`mac.blocks(aad)`),
  the lanes MAC the ciphertext from zero (every chunk but the last a multiple of 512 bytes, so whole 16-byte blocks),
  the last chunk's partial block counts as one, and the lengths block follows the combination (`mac.lengths`).
<!-- src: Bytes/Sources/BytesCrypto/ParallelCiphers.swift, `Poly1305.combine`, `add`, `power`, `multiply` (doc comment: "five 26-bit limbs each (poly1305-donna-32's product), which, unlike absorb(_:_:)'s, needs no clamped factor. Every column sum stays below 2⁶¹"), and `ChaCha20Poly1305.seal(…, lanes:)`; RFC 8439 §2.5 (the clamp), https://www.rfc-editor.org/rfc/rfc8439#section-2.5 -->

A rare final carry in that general product is the kind of defect whole-message tests miss. Comparing messages sealed on
lanes with messages sealed serially needs operands near the limbs' extremes to reach the carry, and random messages
don't produce them. So the tests check the product directly, against schoolbook multiplication and repeated folding, on
inputs up to 2¹³²: 12 constructed values (limbs at their extremes) and 400 random ones, multiplied by the first 40 of
them. Test arithmetic directly, not only through the protocol built on it.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 8, multi-core" ("the whole-message tests missed a dropped carry that this caught"); LESSONS.md "Parallel MACs combine by powers"; Bytes/Tests/BytesCryptoTests/ParallelCiphersTests.swift, `poly1305ProductMatchesReference` (its value list and 400 random values) -->

### 6.5 Open on lanes: restore on a bad tag

`open(…, lanes:)` keeps the serial contract: when it throws `.mismatch`, the buffer holds the ciphertext it was called
with. Each lane hashes (or authenticates) its chunk and decrypts it in the same pass, reading each block before
overwriting it, so the lanes finish with the plaintext in place and the partial MACs in hand. The tag is computed from
the combination and compared with `constantTimeEquals`. On a mismatch the whole message is encrypted back with the same
keystream, on the lanes: AES-GCM calls `AES.counterMode(_:counter:lanes:)` from the first counter block,
ChaCha20-Poly1305 calls its `restore`, which XORs every chunk's keystream again. Nothing returns before the check.
<!-- src: Bytes/Sources/BytesCrypto/ParallelCiphers.swift, `AESGCM.open(…, lanes:)` ("The same keystream again: the ciphertext, as it was"), `ChaCha20Poly1305.open(…, lanes:)` and `restore(_:chunks:chunkSize:nonce:)` -->

During the call the buffer briefly holds a forged message's decryption, so no other thread may read it while `open`
runs; its documentation says so. The tests forge the tag of every parallel case (every key size, every length around the
split, every lane count) and require the buffer to come back byte for byte, then open the genuine tag. Data
Independent Timing, which is per thread, isn't set in the AEADs ([§4.3](#43-data-independent-timing)), so
the lanes inherit nothing to set.
<!-- src: Bytes/Sources/BytesCrypto/ParallelCiphers.swift (doc comments of the `open(…, lanes:)` forms); Bytes/Tests/BytesCryptoTests/ParallelCiphersTests.swift, `aesGCM(lengths:lanes:)` and `chaCha(lengths:lanes:)` (forged tag byte, `#expect(opened == serial, "…: restored")`); `rg withDataIndependentTiming Bytes/Sources/BytesCrypto` (ECDSASigning.swift and ECKeys.swift only) -->

### 6.6 TLS records and scrypt

**TLS records** need no MAC combination at all. A TLS 1.3 record's nonce is the IV XORed with its 64-bit sequence
number, and nothing else ties records together, so once each record's sequence number is fixed, records can be sealed in
any order. Full records (16 KB of content less padding) have a known size, so each one's place in the output is known
before any is sealed. With `TLSRecordSealer.sealingLanes` above 1, `transform` seals a batch of full records straight
into the output:

- the batch is as many full records as the input holds and the output has room for, never past the key's record limit
  (the sealer then sends a KeyUpdate in the serial path), and at least `minimumParallelRecords` (4) of them;
- `TLSRecordProtection.sealInParallel` gives lane ℓ the records ℓ, ℓ + lanes, ℓ + 2·lanes, …, each with
  `protection.sequence &+= UInt64(record)` on a copy of the protection, sealed from `input + record · content` into
  `output + record · size`;
- the stream is the same bytes as with one lane, in the same order.
<!-- src: Bytes/Sources/BytesCrypto/TLSRecord.swift: `TLSRecord.nonce` ("the IV XOR the 64-bit sequence number"), `TLSRecordSealer.sealingLanes` and `minimumParallelRecords` (4), `transform(_:into:flush:)` (the batch's `min` of input, output room, and the record limit), `TLSRecordProtection.sealInParallel(_:count:padding:lanes:into:)` -->

Opening in parallel is harder: a record's plaintext length, and so its place in the output, is known only after it is
decrypted, because the inner content type and the padding sit at its end.

Sealing 4 MB of records in memory (M3 Ultra, p50):

| Sealing 4 MB | 1 lane | 4 lanes | 8 lanes |
|---|---|---|---|
| AES-128-GCM | 6.4 GB/s | 20.8 GB/s (3.2×) | 35.9 GB/s (5.6×) |
| ChaCha20-Poly1305 | 2.3 GB/s | 7.8 GB/s (3.4×) | 14.6 GB/s (6.4×) |
<!-- src: OPTIMIZATION.md "TLS records sealed in parallel", table and its source comment: Bytes/Benchmarks/RESULTS.md "2026-11-20, M3 Ultra" (baseline m3-final), CompressionBenchmarks rows "TLS seal 4 MB AES-128-GCM (1 / 4 / 8 lanes): Bytes" 652,799 / 201,471 / 116,799 ns and "TLS seal 4 MB ChaCha20-Poly1305 (1 / 4 / 8 lanes): Bytes" 1,831,935 / 536,575 / 287,743 ns -->

Over a real connection the gain is smaller. SocketStream (our MQTT-over-sockets library) over loopback (one connection,
16 KB payloads, M3 Ultra): four sealing lanes took ChaCha20-Poly1305 from 1.35–1.54 to 1.77–1.87 GB/s (+25%) and
AES-128-GCM from 2.79–3.16 to 3.63–3.80 GB/s (+22%). Eight lanes added nothing for ChaCha20-Poly1305 (1.57–1.85 GB/s;
AES-128-GCM wasn't run on eight). The receiver opens records one after another, at about 2 GB/s for ChaCha20-Poly1305 on
one core, and once the sender is faster, the receiver is the limit. Parallelism helps only the stage that is the
bottleneck.
<!-- src: SocketStream/RESULTS.md "2026-11-18: TLS records sealed in parallel; AES-128-GCM records" (the file's machine: M3 Ultra, header line 3), loopback table and the paragraph after it -->

**scrypt** parallelizes by its own definition: p independent ROMix runs, each with its own table. With `lanes` above 1,
`Scrypt.deriveKey` runs them on `concurrentPerform` lanes, lane ℓ taking the blocks i ≡ ℓ (mod lanes) and its own table
region of (N + 2) · 128 · r bytes in the scratch memory. p = 4, N = 2¹⁴: 70 ms on one lane, 17 ms on four (4.1×), with
the same 775 M instructions (M3 Ultra). The per-lane tables are why `scratchByteCount` takes `lanes`.
[§3.7](#37-scrypt-memory-and-a-chain-that-stays-scalar) has the single-lane kernel.
<!-- src: Bytes/Sources/BytesCrypto/Scrypt.swift, `deriveKey(…scratch:into:)` (the lanes' comment and loop) and `scratchByteCount`; Bytes/Benchmarks/RESULTS-scrypt-x509.md "Against OpenSSL" ("p = 4, N = 2^14: 70 ms on one lane, 17 ms on four (4.1x; same 775 M instructions)", M3 Ultra) -->

### 6.7 Results (M1 Max, 8 performance-core lanes)

| Row | Serial | 8 lanes | Speed-up |
|---|---:|---:|---:|
| AES-128-GCM seal 1 MB / 16 MB | 177 µs / ~2,832 | 79 / 421 | 2.2 / 6.7 |
| AES-256-GCM seal 1 MB / 16 MB | 198 / ~3,168 | 81 / 595 | 2.4 / 5.3 |
| ChaCha20-Poly1305 seal 1 MB / 16 MB | 540 / ~8,640 | 159 / 1,208 | 3.4 / 7.2 |
| AES-128-CTR 1 MB / 16 MB | 88 / ~1,408 | 61 / 249 | 1.4 / 5.7 |
<!-- src: CryptoComparison baseline cmp-final-optimized (M1 Max): the serial 1 MB rows and the "… 8 lanes" rows; the 16 MB serial times are 16 × the 1 MB rows; speed-ups are arithmetic on those values -->

The 16 MB serial times are estimates, 16 times the 1 MB rows. The 16 MB 8-lane rows swing up to 2× between runs
(AES-128-GCM open of 16 MB has measured both 738 and 1,412 µs), from scheduling across cores and memory bandwidth, so
read their speed-ups as rough. No other library in the comparison has a multi-core form, and every competitor's serial 1
MB time is above Bytes' 8-lane time, by 1.3× (CommonCrypto's AES-128-CTR, 78 µs against 61) to about 10× (CryptoKit's
ChaCha20-Poly1305, 1,632 µs against 159). The figure in [6.3](#63-combining-ghash-y--yhᴸ--g) shows these rows as bars.
<!-- src: CryptoComparison/RESULTS.md "phase 8, multi-core" and the final run (M1 Max) -->


One megabyte gains only 1.4–3.4× on eight lanes, 16 MB about 5–7×. Each lane of a 1 MB message gets a 128 KB chunk, and
some cost per call doesn't scale: AES-128-CTR would take about 11 µs on eight lanes if it split linearly and takes 61,
so tens of microseconds a call go to waking the lanes, combining, and memory bandwidth (we have not measured how they
divide). A longer message spreads that cost further. The order of the gains follows the serial times: ChaCha20-Poly1305,
the slowest serially (540 µs a megabyte), gains the most, and AES-128-CTR, the fastest (88 µs), the least.

**When not to use the lanes:**

- **Under two chunks** (128 KiB): the call is serial anyway.
- **In async code without offloading:** the call holds a cooperative thread for its whole duration.
- **When the next stage is the bottleneck:** as with TLS over loopback, a faster sender waits for its receiver.
- **When DIT matters for the cipher:** the lanes don't set it (6.5).

**Not done:** hashing many messages at once (interleaving independent SHA chains on one core, or batches across cores),
and PBKDF2's output blocks in parallel, which would help only multi-block outputs such as WinZip AES-256's 66 bytes.
<!-- src: CryptoComparison/RESULTS.md "Left open after the 2026-11-28 and 2026-11-29 rounds" ("PBKDF2's output blocks in parallel: helps only multi-block outputs (WinZip AES-256's 66 bytes: 4 SHA-1 blocks") and "2026-11-28: phase 8, multi-core" ("Not done: batch hashing across messages and PBKDF2's blocks in parallel") -->

---

## 7. Testing

A cryptographic implementation can be wrong in ways that output never shows: a tag check that accepts a forgery, a
carry that is lost once in 2⁶⁴ inputs, a buffer that keeps a forged plaintext. BytesCrypto's tests attack each in a
different way: published vectors fix the definition (7.1), Project Wycheproof supplies the edge cases attackers use
(7.2), other implementations check every length and key (7.3), and constructed inputs reach the branches random ones
never do (7.4). The general method of measurement is in [FOUNDATIONS.md §5](FOUNDATIONS.md#5-measuring).

The tests run in two sets. `swift test` runs the fast set; `BULK_TESTS=1 swift test -c release` adds the bulk suites,
which hold the large inputs, every remaining vector, and the long sweeps.

### 7.1 Known-answer vectors

A **known-answer test** runs a primitive on a standard's published input and compares the output byte for byte:

| Standard | What is checked | Test |
|---|---|---|
| FIPS 197, Appendix C | AES-128, -192, -256 on one block: the hardware cipher, the arithmetic one (`encryptPortably`), and the bitsliced one with the block in each of its four positions | `AESTests.publishedVectors` |
| McGrew and Viega, the GCM specification | test cases 1 (empty), 2, 3, 4 (with AAD), and 16 (AES-256) | `AESGCMTests.specificationVectors`, `emptyPlaintextAndAAD` |
| FIPS 180's examples, and the common empty-string digests | SHA-1 of "abc", the empty string, and a million "a"s; SHA-256 of "abc" and a million "a"s; SHA-224 of those, the empty string, and the 448-bit message; SHA-384 and SHA-512 of the empty string, "abc", the 896-bit message, and a million "a"s (the empty-string digests are the commonly published values, not FIPS 180's) | `HashTests.publishedVectors`, `SHA512Tests.publishedVectors`, `SHA224Tests.publishedVectors` |
| RFC 4231 | HMAC-SHA-224, test cases 1 and 2 | `SHA224Tests.hmacVectors` |
| RFC 6070 | PBKDF2-HMAC-SHA1: 1 and 4,096 iterations, a 25-byte key | `KeyDerivationTests.pbkdf2` |
| RFC 5869 | HKDF test case 1: extract, expand, and the expander reused | `KeyDerivationTests.hkdf`, `HKDFExpanderTests.rfc5869` |
| RFC 7914 | scrypt's vectors; the N = 2²⁰ one (a 1 GiB table) in optimized builds only | `ScryptTests.rfc7914Vectors`, `rfc7914LargeVector` |
| RFC 6979, A.2.5 and A.2.6 | deterministic ECDSA on P-256 and P-384, every hash, both messages: nonce and signature | `ECDSASigningTests` |
| RFC 9180 | HPKE DHKEM(P-256, HKDF-SHA256) base mode with each AEAD: DeriveKeyPair, enc, the key schedule, every encryption, the exports | `HPKETests.rfc9180Vectors` |
| RFC 8448, §3 | the simple 1-RTT handshake trace: every secret of the key schedule, the traffic keys, every protected record sealed to its bytes and opened back | `TLSTests.rfc8448KeySchedule`, `rfc8448Records` |
<!-- src: Bytes/Tests/BytesCryptoTests: PrimitiveTests.swift ("FIPS 197, appendix C"; HashTests.publishedVectors; "RFC 6070's PBKDF2-HMAC-SHA1 vectors"; "RFC 5869's first test case"), AESGCMTests.swift ("The GCM specification's test cases 2, 3, 4, and 16"; "the specification's test case 1"), SHA512Tests.swift, SHA224Tests.swift ("FIPS 180-4's examples, RFC 4231's HMAC vectors"), HKDFExpanderTests.swift, ScryptTests.swift, ECDSASigningTests.swift header, HPKETests.swift header, TLSTests.swift header; Bytes/Benchmarks/RESULTS-ecc.md "Correctness" ("all 257 encryptions") -->

RFC 8439's own examples are not among the tests: ChaCha20-Poly1305 is pinned by Wycheproof's vectors (7.2) and by
CryptoKit at every length from 0 to 600 bytes (7.3). The vector files are downloaded at pinned versions rather than
checked in.

### 7.2 Project Wycheproof

[Project Wycheproof](https://github.com/C2SP/wycheproof) collects test vectors for known attacks and edge cases:
modified tags, counters at their wrapping points, DER that isn't strict, points not on the curve, signatures with r or s
out of range, RSA paddings with a byte moved. Each vector is "valid", "invalid", or "acceptable" (legal but weak or
unusual: the implementation decides, and the test states its policy).

| Sets | Vectors | How they're checked | Test |
|---|---|---|---|
| AES-GCM, ChaCha20-Poly1305 (96-bit nonces, 128-bit tags) | every vector of those groups | valid ones open to the message and seal to the same ciphertext and tag; invalid ones throw and leave the buffer as it was; every valid AES-GCM vector also opened with its tag's last bit flipped, which must restore the buffer, long ones through the stitched path | `WycheproofTests.aesGCM`, `chaCha20Poly1305`; `AESGCMOpenTests.wycheproofForgeriesRestoreTheBuffer` |
| HMAC-SHA-1, -224, -256; HKDF-SHA-256, -384 | every vector | tags (truncated to the group's size) and outputs; outputs longer than 255 digests are invalid and refused | `WycheproofTests`, `HKDFExpanderTests` |
| ECDSA P-256/SHA-256 | DER 484 (174 valid, 310 invalid), P1363 262 (173, 89) | valid verify, the rest don't; every BER form rejected | the ECC tests |
| ECDSA P-384/SHA-384 | DER 504 (194, 310), P1363 280 (193, 87) | the same | the ECC tests |
| ECDH P-256 | SubjectPublicKeyInfo 612 (330 valid, 52 invalid, 230 acceptable), X9.63 points 355 (330, 24, 1) | the right secret or a throw; of the acceptable ones, compressed points are accepted with the right secret, BER and explicit curve parameters rejected | the ECC tests |
| ECDH P-384 | SubjectPublicKeyInfo 1,047 (771, 46, 230) | the same | the ECC tests |
| RSA PKCS #1 v1.5: 9 verification sets (2048/3072/4096 × SHA-256/384/512) and 5 signature-generation sets (1024–4096 bits, several hashes; they add SHA-1, SHA-224, and e = 3) | 2,488: 148 valid, 2,253 invalid, 87 acceptable; none skipped | acceptable ones verify except DigestInfo without its NULL (the encoding is compared exactly); the digest and message forms agree on every vector; every key from DER, PKCS #1, and PEM, written back | `RSATests.wycheproofCounts`, `wycheproof` |
| RSA-PSS: 16 sets, the `misc`, `mgf1_0`, and `_params` sets included | valid and invalid only | keys with `id-RSASSA-PSS` parameters carry them, and refuse PKCS #1 v1.5 and any other parameters | the RSA-PSS tests |
<!-- src: Bytes/Tests/BytesCryptoTests/WycheproofTests.swift (header and `check`, `checkMAC`, `checkHKDF`), AESGCMOpenTests.swift (`wycheproofForgeriesRestoreTheBuffer`), RSATests.swift (`RSAFile`, `wycheproofCounts`: `["valid": 148, "invalid": 2253, "acceptable": 87]`, skipped 0; `check(_:)`'s acceptable policy), RSAPSSTests.swift (`PSSFile`, 16 cases); ECC counts from Bytes/Benchmarks/RESULTS-ecc.md "Correctness" (the counts are of the vector files, not of a machine) -->

<!-- src: Bytes/Tests/BytesCryptoTests/RSATests.swift (`wycheproofCounts`: 2,488 vectors, none skipped) -->

**Fast and bulk.** A debug-built P-384 scalar multiplication takes about 0.25 s, so running every curve vector in the
fast set would cost minutes of CPU. Wycheproof's flags name the edge case each vector tests, so the fast set takes one
vector of every class (a result and its sorted flags) and the bulk set takes the rest: every class of edge case runs in
the fast set, and the two together check every vector (`VectorSplit`).
<!-- src: Bytes/Tests/BytesCryptoTests/WycheproofTests.swift ("A file's vectors split between the fast run and the bulk run … Every class of edge case is in the fast run; together the two check every vector"); ECCTests.swift (`ECCWycheproofTests` doc comment: "about 0.25 s for a P-384 scalar multiplication: every vector is 7 minutes of CPU") -->

### 7.3 Differential tests

A **differential test** runs the same input through two implementations and compares the outputs. It needs no
published answer, so it reaches every length, key, and split point:

- **CryptoKit:** AES-GCM at every length up to a few blocks of eight, forged and truncated; ChaCha20-Poly1305 at every
  length from 0 to 600 bytes and at 1,023–1,025, 4,096, 65,537 bytes, and 1 MiB; SHA-1/256/384/512 at 14 lengths, each
  hashed in pieces split six ways; HMAC with keys around the block size; P-256 and P-384 keys, signatures, and shared
  secrets with fresh keys each round, keys through raw, X9.63, DER, and PEM; HPKE in both directions; the multi-core
  AES-GCM seal.
- **CommonCrypto:** SHA-224 at every length through two blocks and on a large message in pieces; PBKDF2 at WinZip's key
  sizes; AES-ECB of each counter block as the keystream reference for the counter layouts.
- **Security:** RSA signatures from `SecKeyCreateRandomKey` keys of 1,024 to 4,096 bits; the raw public operation
  against `rsaEncryptionRaw`; X.509 signatures verified with the parsed key.
- **OpenSSL:** RSA keys and signatures from `openssl genrsa` and `openssl dgst -sign` at sizes that aren't whole limbs;
  EC keys from `openssl ecparam`; every X.509 field against `openssl x509`'s output; scrypt against Python's
  `hashlib.scrypt` (OpenSSL's `EVP_PBE_scrypt`) on 40 random parameter sets.
- **BoringSSL**, in the comparison package of §8: every library on every primitive and size the benchmarks run. Each
  contest's output buffer is **poisoned** (filled with `0xA5`) before each implementation runs, so an implementation
  that writes nothing can't pass on the bytes the last one left.
- **The previous code, after a rewrite:** the bitsliced AES against the arithmetic one (150 random keys, 600 random
  blocks); the integer-product GHASH against the bit-serial product, random and every single-bit input; the hardware
  SHA block functions against the portable ones; the vector GHASH reduction against the scalar reference.
- **The multi-core forms against the serial ones:** lengths just over two minimum chunks with odd tails, lane counts
  that divide them unevenly (and 0, 33, 1000, which the API clamps), every counter layout from just below its wrap, and
  the counter state left behind; the bulk suite to 4 MiB and 32 lanes; AES-GCM against CryptoKit as well, so a defect
  the two Bytes forms share can't pass.
<!-- src: Bytes/Tests/BytesCryptoTests: AESGCMTests.swift header, ChaCha20Poly1305Tests.swift (`matchesCryptoKit`: `Array(0...600) + [1023, 1024, 1025, 4096, 65_537, 1 << 20]`), PrimitiveTests.swift (`HashTests.matchesCryptoKit` arguments and splits, `KeyDerivationTests`, `AESTests.referenceKeystream`, `bitslicedMatchesPortable`: 3 key sizes × 50 keys × 4 blocks, `portableBlockFunctionsMatch`), SHA224Tests.swift, ECCTests.swift (`ECCCryptoKitTests`, `ECCFormatTests`), HPKETests.swift, RSATests.swift (Security, OpenSSL, `publicOperationMatchesSecurity`), X509Tests.swift header, ScryptTests.swift (`matchesOpenSSL`, 40 cases), AESGCMTests.swift (`vectorReductionMatchesTheScalarOne`, `multiplicationMatchesTheBitSerialForm`), ParallelCiphersTests.swift (`lengths`, `laneCounts`, bulk `lengths` to 4 << 20 and `laneCounts` [4, 10, 32], the CryptoKit check); CryptoComparison/Tests/ContestantsTests (CipherTests, CurveTests, PublicKeyTests, HashTests: 12 `@Test` functions) and Sources/Contestants/Support.swift (`poison()`); CryptoComparison/RESULTS.md "2026-11-28: phase 9, the portable builds" (integer-product GHASH "random and every single-bit input") -->

### 7.4 What the tests were taught

Several defects can pass every test that exists when they are written. Each one teaches a kind of test:

| Defect or trap | Why the existing tests missed it | The test that catches it now |
|---|---|---|
| A dropped carry in `P256Field`'s arithmetic | random field elements almost never reach a carry chain's edge | `ECCFieldTests.p256FieldMatchesGeneric`: `P256Field` against the generic `Residue` at the carry chains' edges |
| A rare final carry in `Poly1305.multiply`, the lanes' combining product | whole-message differential tests don't produce operands at the limbs' extremes | `ParallelCiphersTests.poly1305ProductMatchesReference`: the product alone against schoolbook arithmetic |
| RSA's long division adds back once in about 2⁶⁴ steps for random inputs | random inputs never reach the add-back | `RSATests.publicOperationMatchesSecurity` includes Hacker's Delight's divmnu case, which reaches it every time: remove the add-back and the test fails |
| TLS's HkdfLabel built in 320 bytes while allowing 514: a 249-byte label with a 66-byte context trapped | ordinary labels are short | `TLSExpandLabelTests`: the longest label and context, for both hashes, against the label built by hand |
| A PSS restriction test ("salt + 1 must fail") passed because a longer salt also breaks decoding, while the rule it meant was wrong | it failed for a different reason than the one it named | a restriction is tested with a signature that is otherwise valid |
| AES-GCM's one-pass open must restore the buffer after a forgery | no test looked at the buffer after a failure | `AESGCMOpenTests.failedOpenRestoresTheBuffer`: forged tag, AAD, nonce, first byte, last byte, and a byte of the last stitched group, at 16 lengths and three key sizes |
| A partial block's padded load reading past the message, its extra bytes masked | the results were right, and a guard band of bytes in an array, compared after the call, doesn't see a read | `GuardPageTests`: seal and open in place flush against an inaccessible page on either side, messages of 0–300 bytes (AES-GCM, 128-, 192-, and 256-bit keys) and 0–600 bytes (ChaCha20-Poly1305) with fixed lists of AAD lengths, and counter mode in place and out of place |
<!-- src: Bytes/Tests/BytesCryptoTests/GuardPageTests.swift; CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves" ("it caught a dropped carry the random-element test passed"), "phase 4, RSA" ("values reaching the division's add-back (disabling it fails the test)"), "phase 8, multi-core"; LESSONS.md "Parallel MACs combine by powers", "Constructed inputs reach "rare" branches", "A test that fails for the wrong reason proves nothing"; Bytes/Benchmarks/RESULTS.md "Crypto cleanup (2026-11-19)" (`TLSSecret.expandLabel`, 320 against 514 bytes); Bytes/Tests/BytesCryptoTests/ECCTests.swift (`p256FieldMatchesGeneric`), RSATests.swift (`publicOperationMatchesSecurity` doc comment), HKDFExpanderTests.swift (`TLSExpandLabelTests`), AESGCMOpenTests.swift -->

Three habits follow from the table. **Break a fix once** and see its test fail before trusting the test, which is how
the RSA add-back test was checked. **Prove before claiming** a branch is reachable: the ladder's last-window doubling
case looks reachable at k = n − 2, but it needs m ≡ n (mod 32) for a digit of 1 to 16, which neither curve's order
allows, so no test can reach it. **Bind spans to arrays before `#expect`**: the macro can't take a `RawSpan` argument,
so the curve and RSA tests go through array-taking helpers.
<!-- src: AGENTS.md "Rules the lessons keep teaching" ("Break a fix once to see its test fail"); LESSONS.md "Constructed inputs reach "rare" branches" ("the ladder's last-window doubling case … impossible for both curves' orders") and "`#expect` can't take a `RawSpan` argument, and a `#require` on an optional parameter's value is a no-op"; ECCTests.swift ("`#expect` can't take spans as arguments of the call it checks: these take arrays") -->

**Every build, every configuration.** The default build tests the hardware paths, and compares the hardware and portable
block functions directly, so a portable build isn't the only check of the portable code. Both portable builds run the
whole suite too (`swift test --traits Portable` and `swift test --disable-default-traits`, each with its own
`--scratch-path`). Debug and release behave alike but cost differently: elliptic-curve arithmetic in a debug build is
several hundred times slower (Wycheproof's ECC files take 0.6 s in release and 260 s in debug on the M3 Ultra), which is
why the curve vectors are split between the fast and bulk sets.
<!-- src: Bytes/Tests/BytesCryptoTests/PrimitiveTests.swift header ("The hardware and portable block functions are also compared with each other directly, so a Portable build isn't the only check of the portable code"); CryptoComparison/RESULTS.md "2026-11-28: phase 9, the portable builds" ("both portable builds' full crypto suites (142)"); AGENTS.md "Tests" (the portable builds' commands); Bytes/Benchmarks/RESULTS-ecc.md "Lessons" ("Wycheproof's ECC files: 0.6 s against 260 s", the file's machine: M3 Ultra) -->

---

## 8. Measuring, and the results

"Faster than BoringSSL" means nothing without the harness behind it: which call was timed, with which key setup, on
which machine, against which build of the other library, and how large a difference counts. This section describes the
comparison (8.1), gives the results of the optimized build (8.2, 8.5, 8.6) and the portable builds (8.3), and states the
rules for reading them (8.4). The general method is [OPTIMIZATION.md §13](OPTIMIZATION.md#13-measuring-honestly) and
[FOUNDATIONS.md §5](FOUNDATIONS.md#5-measuring).

There are two sets of numbers. The **M3 Ultra** (8.6) covers P-256 and P-384, RSA, and AES-GCM records, on an idle
machine with the current arithmetic. The **M1 Max** (8.2, 8.3, 8.5) covers every primitive, with 8 performance cores,
macOS 27.2, Xcode 27.3, Swift 6.4.4, and an idle machine; where both measure a row, 8.6 is the one to trust. The two
machines never share a table.
<!-- src: CryptoComparison/RESULTS.md header and the 2026-12-21 sections -->

### 8.1 The harness

The comparison is a benchmark-only package, separate from the library, so no library package takes a third-party
dependency. It compares six implementations:

- **Bytes:** BytesCrypto in one of its three builds.
- **CryptoKit**, **Security**, **CommonCrypto:** Apple's, always with their own hardware code.
- **BoringSSL called directly:** the `CCryptoBoringSSL` module swift-crypto 5.2.0 ships, with its assembly, or built
  with `OPENSSL_NO_ASM` (**NoAsm**: BoringSSL's portable C).
- **swift-crypto on BoringSSL:** on Darwin, swift-crypto 5.x re-exports CryptoKit, with no switch. The comparison
  patches a copy so that its `canImport(CryptoKit)` and `canImport(CommonCrypto)` checks are forced off and BoringSSL is
  linked, and verifies that none of its 172 object files calls Apple's cryptography.
<!-- src: CryptoComparison/RESULTS.md "Method"; CryptoComparison/bench (`check-references`) -->

Each primitive has one method per implementation that does one operation, with inputs and keys set up beforehand. A
**core row** keeps keys outside the timed call, writes into the caller's buffer, and passes digests where the API
allows; an **API row** times the library's natural one-shot call, allocations included. Each row's operation runs once
before the timing, and a row that returns a verdict (an open, a verification, a parse) must succeed there, so no row
times a failure path. The AEAD open rows restore the ciphertext before every open, and every implementation pays that
copy.

Who competes where ("none" means no competitor):

| Primitive | Kind | CryptoKit | Security / CommonCrypto | BoringSSL | swift-crypto |
|---|---|:-:|:-:|:-:|:-:|
| SHA-1/256/384/512 and their HMACs (64 B, 1 MB) | API | ✓ | CommonCrypto | ✓ | ✓ |
| SHA-224 and its HMAC | API | none | CommonCrypto | ✓ | none |
| HKDF-SHA-256; PBKDF2 ×1000 | API | ✓; none | none; CommonCrypto | ✓ | ✓ |
| scrypt N = 2¹⁴, r = 8, p = 1 and 4 | core | none | none | ✓ | ✓ |
| AES-128/256-CTR (1 KB, 1 MB) | core / API | none | CommonCrypto | ✓ | ✓ |
| AES-GCM, ChaCha20-Poly1305 seal and open (0 B to 1 MB) | core / API | ✓ | none | ✓ | ✓ |
| The multi-core forms; scrypt on 4 lanes | core | none | none | none | none |
| P-256, P-384: key generation, ECDH, sign, verify | core / API | ✓ | Security | ✓ | ✓ |
| P-256, P-384: public key from private | API | ✓ | none | ✓ | ✓ |
| RSA-2048/3072/4096: key parse, verify PKCS #1 v1.5 and PSS, parse and verify | API | none | Security | ✓ | ✓ |
| HPKE P-256 / AES-256-GCM seal and open | API | ✓ | none | ✓ | ✓ |
| X.509 parse; parse and check the self-signature | API | none | Security; none | ✓ | none |
| P-256 public key DER; PEM | API | ✓ | none | ✓; none | ✓ |

TLS 1.3's key schedule and record protection have no competitor API and aren't compared. A row without a competitor
isn't counted as won.

**What a win is.** For a row with a competitor: Bytes' p50 wall time below every competitor's beyond the run's noise,
and no more mallocs or system calls than any of them. Within 5% is a **tie**, and a tie is not a win. Instructions are a
target only against Bytes' own earlier builds; across libraries with different strategies they are a diagnostic (SHA-224
runs fewer instructions than the others and is slower). Where a hardware unit bounds every implementation, as the AES
pipes bound AES-GCM, equal is the ceiling, shown with CPU Counters rather than assumed. The **ratio** in the tables
below is Bytes' time divided by the best other implementation's: below 1 is a win.
<!-- src: CryptoComparison/RESULTS.md "Method" -->

Two rules from building it. Remove the competitor's overhead too: allocations in the harness around BoringSSL's AES-CTR
and HPKE rows made BoringSSL look 2.7 times slower at 1 KB of AES-CTR than it is. And keep the old results: comparing
instruction counts with an earlier build finds a regression that today's numbers alone would blame on the competitor.

### 8.2 Results: the optimized build (M1 Max)

The rows that the M3 Ultra run doesn't cover, plus their context. Time per operation (p50), Bytes, then Bytes ÷ the best
other implementation. Rows marked † use slower P-256 or RSA arithmetic than the current code; no later matched run
includes them, so their current ratios have not been measured.

| Row | Bytes | Ratio |
|---|---:|---:|
| SHA-256 64 B / 1 MB | 54 ns / 476 µs | 0.90 / 1.13 |
| SHA-512 1 MB | 717 µs | 1.00 |
| HMAC-SHA-256 64 B | 148 ns | 0.71 |
| HKDF-SHA-256 32 B | 259 ns | 0.65 |
| PBKDF2-HMAC-SHA-1 ×1000, 20 B | 69 µs | 0.73 |
| scrypt N = 2¹⁴, r = 8, p = 1 | 24 ms | 0.77 |
| P-256 key generation † | 12 µs | 1.09 |
| P-256 verify digest † | 49 µs | 1.17 |
| P-384 ECDH / verify digest | 245 / 248 µs | 0.77 / 0.78 |
| RSA-2048 public key parse | 124 ns | 0.41 |
| X.509 parse G3 (P-384) / ACCVRAIZ1 (RSA-4096) | 502 / 703 ns | 0.25 / 0.12 |
| X.509 parse and check self-signature, ACCVRAIZ1 † | 58 µs | 0.89 |
| HPKE P-256 AES-256-GCM seal / open, 32 B † | 65 / 53 µs | 1.16 / 1.20 |
| AES-128-CTR 1 MB (CommonCrypto is best) | 88 µs | 1.13 |
| AES-256-CTR 1 MB | 129 µs | 1.21 |
| ChaCha20-Poly1305 seal 1 MB | 540 µs | 0.82 |
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: the final run (baseline cmp-final-optimized)" Behind and Ahead tables and its baseline (M1 Max); † rows predate the 2026-12-21 P-256 and RSA changes -->

PBKDF2 and MD5 have faster code than the table's run: the PBKDF2 loop works on the hash state as words, which on the M3
Ultra takes HMAC-SHA-256 from 767 to 188 instructions an iteration and HMAC-SHA-1 from 719 to 200, both 21% fewer
cycles. MD5 (kept for old formats) ties CryptoKit's at 1 MB.
<!-- src: CryptoComparison/RESULTS.md "2026-12-21: PBKDF2 word loop and MD5" (M3 Ultra) -->

Bytes is ahead on P-384, PBKDF2, scrypt, HKDF, HMAC at 64 B, SHA-1/224/256 at 64 B (0.90–0.98), X.509, and key parsing.
It is behind on SHA-1/224/256 at 1 MB and their HMACs (1.07–1.13), on AES-CTR at 1 MB against CommonCrypto, and on the
rows with P-256 in them. <!-- web -->The figure's text version holds the numbers of every chart.<!-- /web --><!-- book: The figure's tables hold the numbers. -->

<!-- viz: co-bench-bars -->
Time per operation in µs (p50), Bytes' time, then Bytes ÷ the best other implementation. The M3 Ultra rows are 8.6's;
the M1 Max rows are 8.2's and 8.5's.

**Curves**

| Row | M3 Ultra | M1 Max |
|---|---|---|
| P-256 ECDH | 32 (1.23) | |
| P-256 sign digest | 13 (1.18) | |
| P-384 sign digest | 135 (0.58) | |
| P-256 key generation † | | 12 (1.09) |
| P-256 verify digest † | | 49 (1.17) |
| P-384 ECDH | | 245 (0.77) |
| P-384 verify digest | | 248 (0.78) |

**RSA**

| Row | M3 Ultra | M1 Max |
|---|---|---|
| RSA-2048 verify PKCS #1 v1.5 | 8.89 (0.97) | |
| RSA-2048 verify PSS | 9.22 (0.97) | |
| RSA-4096 verify PKCS #1 v1.5 | 33 (0.97) | |
| RSA-4096 verify PSS | 35 (1.03) | |
| RSA-2048 public key parse | | 0.124 (0.41) |

**AES-GCM records** (M3 Ultra)

| Row | AES-128 | AES-256 |
|---|---|---|
| seal 16 KB | 1.84 (0.98) | 1.94 (0.95) |
| seal 1 MB | 111 (0.96) | 119 (0.93) |
| open 16 KB | 1.76 (0.82) | 2.08 (0.95) |
| open 1 MB | 112 (0.82) | 135 (0.94) |

**AEADs, short messages** (M1 Max)

| Row | Bytes |
|---|---|
| AES-128-GCM seal 0 B | 0.067 (1.46) |
| AES-128-GCM seal 64 B | 0.082 (1.32) |
| AES-128-GCM open 64 B | 0.071 (1.09) |
| AES-128-GCM seal 1,350 B | 0.354 (1.37) |
| ChaCha20-Poly1305 seal 0 B | 0.157 (0.75) |
| ChaCha20-Poly1305 seal 64 B | 0.305 (1.18) |
| ChaCha20-Poly1305 seal 1,350 B | 1.358 (1.31) |

**CTR and ChaCha20-Poly1305** (M1 Max)

| Row | Bytes |
|---|---|
| AES-128-CTR 1 KB | 0.099 (1.00) |
| AES-128-CTR 1 MB | 88 (1.13) |
| ChaCha20-Poly1305 seal 1 MB | 540 (0.82) |

**Hashes and key derivation** (M1 Max)

| Row | Bytes |
|---|---|
| SHA-256 64 B | 0.054 (0.90) |
| SHA-256 1 MB | 476 (1.13) |
| SHA-512 1 MB | 717 (1.00) |
| HMAC-SHA-256 64 B | 0.148 (0.71) |
| HKDF-SHA-256 32 B | 0.259 (0.65) |
| PBKDF2-HMAC-SHA-1 ×1000, 20 B | 69 (0.73) |
| scrypt N = 2¹⁴, r = 8, p = 1 | 24,000 (0.77) |

**Multi-core** (M1 Max, 1 MB; Bytes serial and on 8 lanes against the others' serial times)

| Row | Bytes, 8 lanes | Bytes, serial | BoringSSL | swift-crypto | CryptoKit | CommonCrypto |
|---|---:|---:|---:|---:|---:|---:|
| AES-128-GCM seal | 79 | 177 | 151 | 195 | 170 | none |
| AES-256-GCM seal | 81 | 198 | 180 | 223 | 200 | none |
| ChaCha20-Poly1305 seal | 159 | 540 | 656 | 676 | 1,632 | none |
| AES-128-CTR | 61 | 88 | 87 | 126 | none | 78 |

**HPKE and X.509** (M1 Max)

| Row | Bytes |
|---|---|
| HPKE P-256 AES-256-GCM seal 32 B † | 65 (1.16) |
| HPKE P-256 AES-256-GCM open 32 B † | 53 (1.20) |
| X.509 parse G3 (P-384) | 0.502 (0.25) |
| X.509 parse ACCVRAIZ1 (RSA-4096) | 0.703 (0.12) |
| X.509 parse and check ACCVRAIZ1 † | 58 (0.89) |

† Measured with slower P-256 or RSA arithmetic than the current code. The portable build's rows are the table in
[8.3](#83-results-the-portable-builds).
<!-- /viz -->
<!-- src: M3 Ultra: CryptoComparison/RESULTS.md "2026-12-21" tables (baseline quiet-1221); M1 Max: cmp-final-optimized, cmp-round2-optimized (AES short), cmp-round2-chacha (ChaCha short) -->

Where the ratios come from: the P-256 rows against BoringSSL's assembly are register allocation and scheduling rather
than extra work (ECDH runs 1.02 times BoringSSL's instructions on the M3 Ultra), and the hash rows are a register
assignment Swift can't express (9.1).

### 8.3 Results: the portable builds

The portable builds run no ARM crypto instruction: AES is bitsliced, GHASH multiplies with integer products, the SHA
rounds are Swift ([§3.12](#312-the-portable-builds-bitsliced-aes-ghash-by-integer-products-renamed-rounds)). For
BytesCrypto, the `Portable` build and the build without C compile the same Swift ([CO
§1.3](#13-three-builds-and-the-c-shim)). The competitor is BoringSSL's portable C (NoAsm), on the M1 Max:

| Row | Bytes | BoringSSL NoAsm | Ratio |
|---|---:|---:|---:|
| AES-128-CTR 1 MB | 4.3 ms | 5.7 ms | 0.76 |
| AES-128-GCM seal 1 MB | 5.7 ms | 7.9 ms | 0.73 |
| AES-128-GCM seal 64 B | 0.74 µs | 1.07 µs | 0.69 |
| AES-256-GCM seal 1 MB | 7.4 ms | 10 ms | 0.74 |
| ChaCha20-Poly1305 seal 1 MB | 555 µs | 3,099 µs | 0.18 |
| P-256 ECDH / sign / public key † | 55 / 27 / 14 µs | 75 / 65 / 33 µs | 0.73 / 0.42 / 0.42 |
| RSA-2048 verify † | 16 µs | 20 µs | 0.80 |
| SHA-1 1 MB ‡ | 1,858 µs | 1,542 µs | 1.20 |
| SHA-256 1 MB | 3,131 µs | 2,904 µs | 1.08 |
| SHA-512 1 MB | 1,890 µs | 1,795 µs | 1.05 |
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 9, the portable builds" (cmp-portable-noasm, -aes2, -sha; M1 Max) -->

† Measured with slower P-256 or RSA arithmetic than the current code. ‡ The current portable SHA-1 writes its rounds out
and runs 16.6 M instructions and 3.14 M cycles a megabyte on the M3 Ultra; there is no newer pair against BoringSSL.
<!-- src: CryptoComparison/RESULTS.md "2026-12-21: PBKDF2 word loop and MD5", the portable SHA-1 table -->

Everything but the hashes is ahead of BoringSSL's C. ChaCha20-Poly1305 and the curves are the same Swift in every build,
apart from the assembly-only paths. The hashes are the remaining gap: Swift's code for the unrolled rounds against
BoringSSL's C.

**What portability costs.** CryptoKit and CommonCrypto keep their assembly in every row, so the portable build's real
price is against the hardware build: AES-128-CTR over 1 MB takes 88 µs optimized and 4.3 ms portable (M1 Max), about
49×. The portable build is for platforms without ARM's crypto instructions, never for speed on Apple silicon.

### 8.4 Reading a result honestly

Four rules, each with an example from this module:

1. **Compare times only within one interleaved run.** Times drift 5–10% between runs, and parallel rows more: the 16 MB
   8-lane rows swing up to 2×.
2. **Instructions are not cycles.** SHA-256 over 1 MB runs 100 instructions a block against BoringSSL's 116 and takes
   92.8 cycles a block against the libraries' ~82–83 (M1 Max): the limit is `sha256h`'s latency and a register
   assignment, not instruction count. In the other direction, stitching Poly1305 into ChaCha20's loop barely changes the
   instructions for 1 MB (8.77 → 8.64 M) and cuts the time by 40% (M3 Ultra): counted alone, it would look like a
   failure.
3. **A microbenchmark of a part doesn't predict the whole.** Rows built from LLVM's wide integers cut a standalone P-384
   field multiply from 284 to 185 instructions and make the curve operations 10–16% slower once inlined (register
   pressure, M3 Ultra). Measure the operation the caller runs.
4. **Old results are controls.** A change to access levels once cost P-256 ECDH 2.4× in instructions, and only the
   history showed it: the new numbers alone looked like a gap to BoringSSL. Compare instruction counts with earlier
   builds after any sweeping change.
<!-- src: AGENTS.md "Benchmarks"; CryptoComparison/RESULTS.md "phase 5, the hashes" (M1 Max); Bytes/Benchmarks/RESULTS.md "ChaCha20-Poly1305, stitched" (M3 Ultra); Bytes/Benchmarks/RESULTS-ecc.md (M3 Ultra); LESSONS.md "Ask the old baselines first" -->

### 8.5 AEADs and CTR at short sizes (M1 Max)

Short messages are where fixed costs show, so they have their own table. Time per operation, Bytes against BoringSSL:

| Row | Bytes | BoringSSL | Bytes ÷ best other |
|---|---:|---:|---:|
| AES-128-CTR 1 KB | 99 ns | 99 ns | 1.00 |
| AES-256-CTR 1 KB | 139 ns | 135 ns | 1.03 |
| AES-128-GCM seal 0 / 16 / 64 B | 67 / 80 / 82 ns | 46 / 58 / 62 ns | 1.46 / 1.38 / 1.32 |
| AES-128-GCM open 0 / 16 / 64 B | 70 / 71 / 71 ns | 54 / 64 / 65 ns | 1.30 / 1.11 / 1.09 |
| AES-256-GCM seal 0 / 64 B | 65 / 86 ns | 45 / 67 ns | 1.44 / 1.28 |
| AES-256-GCM open 0 / 64 B | 67 / 72 ns | 54 / 67 ns | 1.24 / 1.07 |
| AES-128-GCM seal / open 1,350 B | 354 / 287 ns | 259 / 288 ns | 1.37 / 1.00 |
| AES-256-GCM seal / open 1,350 B | 381 / 322 ns | 300 / 313 ns | 1.27 / 1.03 |
<!-- src: CryptoComparison/RESULTS.md "2026-11-29: round 2", table (cmp-round2-optimized, M1 Max) -->

ChaCha20-Poly1305 (time per operation, Bytes ÷ BoringSSL):

| Size | Seal | Open |
|---|---:|---:|
| 0 B | 157 ns (0.75) | 136 ns (0.61) |
| 16 B | 278 ns (1.26) | 284 ns (1.20) |
| 64 B | 305 ns (1.18) | 311 ns (1.23) |
| 1,350 B | 1,358 ns (1.31) | 1,200 ns (1.01) |
| 1,373 B | 1,371 ns (1.32) | 1,214 ns (1.01) |
| 16 KB | 8.585 µs (0.86) | 8.585 µs (0.78) |
<!-- src: CryptoComparison/RESULTS.md round 2 and baseline cmp-round2-chacha (M1 Max) -->

The AES-GCM rows predate a shorter code path for a message's tail, which on the M3 Ultra takes a 1,350-byte record from
802 to 665 cycles to seal and from 806 to 682 to open (Bytes' own counts; BoringSSL wasn't run beside it). On these M1
numbers, AES-CTR at 1 KB is level with BoringSSL, short AES-GCM open is level or close (1.07–1.30 at 0–64 B), and seal
still trails (1.27–1.46×). ChaCha20-Poly1305 is ahead at 0 B and behind at 16–1,373 B except for open at 1,350 B.
<!-- src: Bytes/Benchmarks/RESULTS.md "AES-GCM's tail: nine steps written out, not a loop" (M3 Ultra, CryptoTiming) -->

### 8.6 Results on the M3 Ultra

The latest comparison, on an idle M3 Ultra (load under 3), macOS 27.3, Swift 6.4.4, BoringSSL with its assembly; p50
wall time per operation. It covers the curves, RSA, and AES-GCM records; the other primitives have only the M1 Max
numbers of 8.2 and 8.5.

| Row | Bytes | BoringSSL | CryptoKit | swift-crypto | Security | Bytes ÷ best other |
|---|---:|---:|---:|---:|---:|---:|
| P-256 ECDH | 32 µs | 26 µs | 81 µs | 27 µs | 83 µs | 1.23 |
| P-256 sign digest | 13 µs | 11 µs | 87 µs | 12 µs | 88 µs | 1.18 |
| P-384 sign digest | 135 µs | 267 µs | 232 µs | 266 µs | 234 µs | 0.58 |
| RSA-2048 verify PKCS #1 v1.5 | 8.89 µs | 9.17 µs | none | 9.47 µs | 131 µs | 0.97 |
| RSA-2048 verify PSS | 9.22 µs | 9.50 µs | none | 9.83 µs | 141 µs | 0.97 |
| RSA-4096 verify PKCS #1 v1.5 | 33 µs | 34 µs | none | 34 µs | 479 µs | 0.97 |
| RSA-4096 verify PSS | 35 µs | 34 µs | none | 35 µs | 499 µs | 1.03 |
| AES-128-GCM seal 16 KB | 1.84 µs | 1.87 µs | 3.36 µs | 2.96 µs | none | 0.98 |
| AES-128-GCM seal 1 MB | 111 µs | 119 µs | 116 µs | 146 µs | none | 0.96 |
| AES-128-GCM open 16 KB | 1.76 µs | 2.14 µs | 3.77 µs | 3.40 µs | none | 0.82 |
| AES-128-GCM open 1 MB | 111 µs | 137 µs | 143 µs | 181 µs | none | 0.82 |
| AES-256-GCM seal 16 KB | 1.94 µs | 2.04 µs | 3.66 µs | 3.09 µs | none | 0.95 |
| AES-256-GCM seal 1 MB | 119 µs | 128 µs | 134 µs | 155 µs | none | 0.93 |
| AES-256-GCM open 16 KB | 2.08 µs | 2.19 µs | 4.10 µs | 3.56 µs | none | 0.95 |
| AES-256-GCM open 1 MB | 135 µs | 143 µs | 156 µs | 180 µs | none | 0.94 |
<!-- src: CryptoComparison/RESULTS.md "2026-12-21", the "Against BoringSSL, quiet" tables of the P-256, RSA, and AES-GCM sections, and baseline quiet-1221 for the other implementations' p50 (M3 Ultra) -->

P-384 signing takes half of BoringSSL's time and 0.58 of CryptoKit's. RSA verification ties BoringSSL's assembly at both
key sizes (Security is 14–15 times slower). AES-GCM ties or wins at every record size and key length measured. P-256
stays 1.18–1.23 times BoringSSL's: at 1.02 times its ECDH instructions, the gap is register allocation and scheduling,
not extra work.

Where the M3 Ultra has no newer pair, an earlier loaded run (load 12–27, so the times are rough) found AES-GCM open from
64 B to 1,373 B level with BoringSSL (1.00–1.05), seal from 16 B to 1,373 B at 1.18–1.34, scrypt at 0.67–0.73, and X.509
G3 parse and check at 0.58.
<!-- src: CryptoComparison/RESULTS.md "2026-12-05: the M3 Ultra benchmark pass" (M3 Ultra, load 12–27) -->

---


## 9. What Swift cannot reach yet

BytesCrypto matches or beats every competitor on most rows and trails BoringSSL's hand-written assembly on a few. This
section lists where, says what the machine code shows is the cause, names the levers that exist but are not pulled, and
collects the experiments that lost, so that nobody has to repeat them. Swift's compilation pipeline is
[FOUNDATIONS.md §4](FOUNDATIONS.md#4-how-swift-becomes-machine-code); what the code needs from the language is
[OPTIMIZATION.md Part IV](OPTIMIZATION.md#part-iv-swift-features-for-performance-and-safety).

### 9.1 Where the gap is, and what it is

| Rows | Ratio | Machine | Cause |
|---|---:|---|---|
| SHA-1/224/256 at 1 MB, and their HMACs | 1.07–1.13 | M1 Max | the register assignment of the destructive `sha256h` (`sha1c` likewise): only inline assembly fixes it |
| P-256 ECDH and signing | 1.23, 1.18 | M3 Ultra | register allocation and scheduling in the point routines: ECDH runs 1.02 times BoringSSL's instructions |
| HPKE seal / open | 1.16 / 1.20 | M1 Max | P-256 |
| AES-GCM seal, 0–1,373 B | 1.27–1.46 | M1 Max | seal's own fixed cost, since open is level or near it at the same sizes; cause not found |
| ChaCha20-Poly1305 seal 16–1,373 B; open 16 and 64 B | 1.18–1.32; 1.20, 1.23 | M1 Max | the four-block vector pass's latency (open at 1,350–1,373 B is level, 1.01) |
| AES-CTR 1 MB | 1.13 / 1.21 | M1 Max | 4.4 cycles a block against CommonCrypto's 3.8; about 12.5–12.9 vector µops a block |
<!-- src: CryptoComparison/RESULTS.md final run, "2026-11-29: round 2" ("What's left"), "2026-12-21: P-256 order and field products" (quiet table) -->

RSA verification, AES-GCM's long records, and P-384 are not on the list: they tie or win (8.6).

Four causes account for the gaps, except seal's in short AES-GCM, whose cause isn't known.

**1. Register assignment of destructive instructions.** `sha256h` overwrites its first operand, so the hash state it
consumes must be copied first for `sha256h2`. LLVM ties `sha256h` to a fresh copy of the state on every quad of rounds,
so each quad starts on a just-copied register; BoringSSL copies the state for `sha256h2`'s source and runs both in
place. The listing of Bytes' loop shows the copies (`mov.16b`) before each pair:

```asm
; Bytes' SHA-256 loop (SHA256.compressWithInstructions): each quad (four rounds) starts with mov.16b copies
; of the state.
; Here v1 = ABCD and v0 = EFGH going in; the new halves come out in v8 (ABCD) and v26 (EFGH), then v9 and v26.
; v31 = a quad's schedule words plus round constants.
; sha256h overwrites its first operand, so the copy before it is on the dependency chain from one quad to the next.
mov.16b     v8, v1                  ; copy of ABCD, because sha256h will overwrite its destination
sha256h.4s  q8, q0, v31             ; four rounds: the new ABCD in v8 (EFGH = v0 is the second operand)
mov.16b     v26, v0                 ; copy of EFGH, because sha256h2 will overwrite its destination
sha256h2.4s q26, q1, v31            ; the same rounds' EFGH half, computed from the old ABCD in v1: new EFGH in v26
sha256su0.4s v30, v29               ; message schedule, first part, for later quads
sha256su1.4s v30, v28, v27          ; and the second part
add.4s      v31, v29, v3            ; the next quad's schedule words + round constants
mov.16b     v9, v8                  ; the copy of ABCD that LLVM puts on the chain: sha256h will write v9
sha256h.4s  q9, q26, v31            ; next quad: new ABCD in v9 (EFGH = v26 is the second operand)
sha256h2.4s q26, q8, v31            ; reads the old ABCD in v8; new EFGH in v26
```
<!-- src: `SHA256.compressWithInstructions`, the release object (Xcode 27.3, Swift 6.4.4): 100 instructions a block, 17 `mov.16b` -->

`sha256h` has 4 cycles of latency and issues every 2 cycles. Bytes' loop takes 92.8 cycles a block against the
libraries' ~82–83, with fewer instructions (100 against 116). A C test program that pins BoringSSL's assignment with
inline assembly runs at 85.1 cycles a block, against 93.4 for the same C without it. No source order changes LLVM's
choice: BoringSSL's instruction order exactly, or `sha256h2` first, gives the same code (M1 Max). The figure in
[§3.5](#35-sha-hardware-rounds-constants-and-the-register-assignment-limit) steps through both assignments.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 5, the hashes"; LESSONS.md "A destructive instruction run on a just-copied register costs latency" -->

**2. Carry chains.** Multi-limb arithmetic is chains of `adds` and `adcs` through the carry flag. Swift reaches them
through `UInt128`, `addingReportingOverflow`, and LLVM's overflow intrinsics in the `Builtin` module, and LLVM compiles
some forms badly. A borrow through `UInt128`'s bit 127 becomes five instructions a limb where one `sbcs` does, and two
interleaved carry chains make LLVM save and restore the flags (`mrs`/`msr NZCV`) between them. The P-256 field and
scalar products are Swift with `Builtin` carries and save no flags; so are RSA's Montgomery rows, which run at the
multipliers' bound of 5.3 instructions a product. P-384's six-limb square still saves the flags. In C, clang's
`__builtin_addcll` and `__builtin_subcll` compile well, but a plain C Montgomery loop is not automatically better: for
RSA, one ran at twice the cycles of the Swift it was compared with.
<!-- src: LESSONS.md "Borrows through UInt128's bit 127 compile badly", "Interleaved carry chains make LLVM save the flags", "Montgomery rows without saved flags"; CryptoComparison/RESULTS.md "2026-12-21: P-256 order and field products" and "RSA Montgomery products" -->

**3. Short-size latency.** Below about a kilobyte, what limits an operation is its longest dependency chain and its
branches, not its throughput. ChaCha20's key block runs faster as four scalar quarter rounds than as a vector pass for
an empty message, because 1-cycle scalar steps make a shorter chain than 2–3-cycle vector ones, and ChaCha20-Poly1305's
remaining gap is its four-block vector pass's latency.
<!-- src: LESSONS.md "At short sizes, the shortest chain wins, not the fewest instructions" -->

**4. Copies the source doesn't show.** An `InlineArray` stored in a value and indexed by a variable is copied to the
stack for the access, and instruction counts understate it: removing such copies cuts a 64-byte AES-GCM seal's
instructions by 38% and its cycles by 66%, because each copy's loads wait on its own stores. Read such tables at
constant indices (all the round keys into `let`s and a `switch` on the round count, or one specialization per count),
and look in the disassembly for `ldp`/`stp` pairs of q-registers around each round. A local copy of the array, or its
`span`, doesn't help. LLVM's unrolling is not a guarantee either: a tail loop of up to nine blocks that it stopped
unrolling at six started copying its tables once per block, and writing the nine steps out fixed it.
<!-- src: LESSONS.md "A stored `InlineArray` indexed by a variable is copied to the stack for the access"; CryptoComparison/RESULTS.md "Round 2 in detail"; Bytes/Benchmarks/RESULTS.md "AES-GCM's tail" -->

### 9.2 The levers that exist, and are not pulled

- **Inline assembly.** A three-instruction helper pinning SHA-256's register assignment would close the 1 MB hashing gap
  (85.1 against 93.4 cycles a block in a C test program). We write no assembly.
- **`Builtin` intrinsics for the rest of the C shim.** Swift's `Builtin` module reaches `aese`, `aesmc`, `sha256h`, and
  `pmull`, not overloaded intrinsics such as `tbl1`. The C wrappers are already `always_inline`, so moving to builtins
  would change which module holds them, not the machine code, and the `sha512h` and `eor3` builtins crash the compiler
  for iOS-family targets.
- **Multi-buffer PBKDF2 and wider interleaving.** Two independent SHA-256 streams in one loop already hash 1.5x the
  bytes a second of one, and HMAC offers the pair for two messages
  ([§3.5](#35-sha-hardware-rounds-constants-and-the-register-assignment-limit)). PBKDF2's output blocks, such as the 66
  bytes of WinZip AES-256, are not run that way, and neither helps a single message's row.
- **DIT for the symmetric ciphers.** Apple's `timingsafe` calls cost about 38 ns an enable and restore on the M1 Max:
  nothing on a signature, a third of a short AEAD message. The AEADs run without it.
<!-- src: CryptoComparison/RESULTS.md "phase 5", "Method", "phase 8", "Left open", "Round 2 in detail" step 4; LESSONS.md "Swift's `Builtin` reaches `aese`, `aesmc`, `sha256h`, and `pmull`" -->

### 9.3 The rejected and superseded experiments, in one table

Each was measured and lost, or was not pursued for a stated reason.

| Experiment | Measured effect | Machine |
|---|---|---|
| NEON Poly1305 | not pursued: it would compete with eight-block ChaCha20 for the vector pipes in the stitched loop | (not measured) |
| ChaCha20's rotate by 8 as `tbl` | double round 264 → 323 instructions: the table's register forced spills | M3 Ultra |
| SIMD4 Salsa20/8 | 3× slower: 49.2 against 16.5 ms for ROMix at N = 2¹⁴, r = 8 | M3 Ultra |
| GHASH's recurrence shortened (`y·H⁸` added last, the reduction kept in vector registers) | 6–8% fewer instructions, no change in time (1 MB seal 168–172 µs either way) | M1 Max |
| Karatsuba's middle term moved into vectors one block at a time, with `ext` | open 18% slower (158 → 188 µs for 64 opens of 16 KB); pairing two blocks with `zip1` and `zip2` is what works | M1 Max |
| Schoolbook's fourth `pmull` | lost the same way | M1 Max |
| GHASH blocks added in order 0…7 | sealing 697.6 K cycles a megabyte against 453.8 K: the running hash sat on the whole chain of sums | M3 Ultra |
| P-256 reduction: m·p₃ by a borrow chain with a rolling low half | ECDH 505.1 K → 510.0 K instructions, cycles unchanged | M3 Ultra |
| P-384's six-limb square with two-chain rows | ECDH +31% instructions, +15% cycles | M3 Ultra |
| P-256's special reduction inside the generic field | +5% instructions a verification, +7% an ECDH | M3 Ultra |
| Rows as LLVM wide integers (`Builtin.Int384`) | a standalone multiply 284 → 185 instructions, +10–16% once inlined | M3 Ultra |
| RSA: a two-row reduction window | 6.0 instructions a product against 5.3 with four rows | M3 Ultra |
| RSA: `InlineArray` subscripts in the product loops | two compares and a branch a product kept; limbs through pointers took 377 K → 315 K instructions a verification | M3 Ultra |
| RSA: checked `-` for the indices | 394 K instructions: the bounds checks stayed and overflow checks joined them | M3 Ultra |
| RSA: Karatsuba for squares | not tried (about 8% of a 2048-bit verification's products) | none |
| `InlineArray` planes (bitsliced AES) | 22 ms a megabyte (33 `memcpy` calls a batch), against 4.3 ms as struct fields | M1 Max |
| SHA-512's state in captured variables | 638 instructions a block against 519; 12 `swift_beginAccess` calls a block | M3 Ultra |
| SHA-256 rounds reordered in Swift | BoringSSL's order exactly, or `sha256h2` first: no change | M1 Max |
| Eight AES chains | twelve is better: AES-128-CTR 1 MB 85 → 70 µs, AES-256 120 → 90 µs (p25) | M1 Max |
| A local copy of the round keys, or reading them through the array's `span` | no help: LLVM merges the local copy back, and the `span` path copies the whole struct | M1 Max |
| `@inlinable` ChaCha20-Poly1305 entry points | about 10 instructions more a seal | M3 Ultra |
| R² mod n computed when an RSA key is parsed | parsing 71% cheaper than before but replaced by long division: key parsing 6.4–22 → 0.12–0.15 µs | M3 Ultra; M1 Max |
<!-- src: Bytes/Benchmarks/RESULTS.md (2026-11-17, -18, -19, -27), RESULTS-scrypt-x509.md, RESULTS-ecc.md, RESULTS-rsa.md; CryptoComparison/RESULTS.md (phases 3, 4, 5, 9, round 2, 2026-12-21); LESSONS.md "The compiler's scalarization can be the better code" -->

### 9.4 What would help, and where it is proposed

Two Swift proposals that [OPTIMIZATION.md §3.13](OPTIMIZATION.md#313-smaller-gaps) covers touch this module:

- **SE-0544**, mutation and consumption in a noncopyable type's `deinit`: accepted, not in Swift 6.4.4 ("'self' is
  immutable" in a `deinit`). It would let a `~Copyable` value wipe a secret in its `deinit` without a heap holder; today
  `SecretBytes` is a class for that reason.
- **SE-0543**, `InlineArray` `==` and `Hashable`: implemented for Swift 6.5, not 6.4.4. A tag comparison would still go
  through `constantTimeEquals`: `==` is free to stop at the first difference.
<!-- src: https://github.com/swiftlang/swift-evolution/blob/main/proposals/0544-mutate-or-consume-in-deinit.md, https://github.com/swiftlang/swift-evolution/blob/main/proposals/0543-inline-array-hashable.md -->

The other needs this module shows have no proposal that we know of:

- a way to pin the register assignment of a destructive instruction (9.1, cause 1);
- partial specialization of generic functions, so that a function generic in a hash type can still run specialized curve
  arithmetic (5.3);
- guaranteed unrolling of loops with constant trip counts ([§3.9](#39-p-384-in-swift) on P-384's written-out rows,
  9.1, cause 4);
- value barriers for constant-time code, so that masks stay masks whatever the optimizer learns.


## Glossary

Each term is bold where the text first defines it; this list collects them alphabetically. The cryptography's terms
(the primitives, the fields and curves, the instructions, constant time) are in
[CRYPTO-FOUNDATIONS.md's glossary](CRYPTO-FOUNDATIONS.md#glossary), the processor's and compiler's in
[FOUNDATIONS.md's glossary](FOUNDATIONS.md#glossary), and the Bytes toolkit's in
[OPTIMIZATION.md's glossary](OPTIMIZATION.md#glossary). Where an entry here names one of their terms (aggregated
GHASH, the comb, product scanning), it says what BytesCrypto does with it.

- **Add-back**: the rare step of `RSAModulus.toMontgomery`'s long division that adds n′ back when a quotient digit was
  one too big; it runs about once in 2⁶³ steps for random input (Knuth: of order 2/b), so the tests reach it with
  Hacker's Delight's divmnu case ([§3.11](#311-rsa-verification)).
- **Addition chain**: an inversion a^(m − 2) as a fixed sequence of squarings and products built from the bits of m − 2;
  P-256's field and scalar inversions use one, so the sequence depends only on the public modulus
  ([§3.8](#38-p-256-a-field-written-for-p-a-comb-masked-selection-signed-windows)).
- **`AES.Counter`, counter layouts**: the next counter block, its layout, and any pending keystream. The layouts are
  128-bit little-endian (WinZip AES), the last four bytes big-endian and wrapping (GCM's inc32), and the last eight
  big-endian, wrapping with no carry (CommonCrypto's CTR_BE) ([§2.2](#22-aes-and-counter-mode)).
- **Aggregated GHASH**: BytesCrypto's GHASH XORs eight blocks' unreduced products against H⁸ … H¹ and reduces once,
  with two more `pmull`s (`reduceInVectors`); a tail's blocks and the lengths block use Hᵏ … H¹ the same way
  ([§3.2.2](#322-ghash-by-pmull-three-products-eight-blocks-one-reduction)).
- **Allocation row**: the comparison's twin of each timing row, which counts only mallocs and system calls,
  single-threaded and apart from the timing; threaded rows have none ([§5.1](#51-the-allocation-gates)).
- **Allocation rule**: the span, `InlineArray`, and `…Bytes` forms don't allocate; the forms that return `[UInt8]`,
  `[[UInt8]]`, or `String` allocate once per call ([§2.12](#212-summary-table),
  [§5.2](#52-where-the-zeros-come-from)).
- **Bitsliced AES (`AESBitsliced`), plane**: the portable builds' cipher, a port of BearSSL's `aes_ct64`: four blocks
  transposed into eight 64-bit planes, plane i holding bit i of all 64 bytes, so SubBytes is Boyar and Peralta's
  circuit, 115 two-input gates as the code writes it, applied to whole planes; the planes are a struct's eight stored
  properties (`BitPlanes`), which keeps them in registers.
- **Blocks in flight**: independent blocks whose round chains the core overlaps. Counter mode keeps twelve: a unit that
  takes four operations a cycle at 3 cycles of latency needs about twelve, and twelve states still fit beside fifteen
  round keys in the 32 vector registers ([§3.1](#31-aes-counter-mode-twelve-chains-in-flight)).
- **BoringSSL, `NoAsm`**: BoringSSL called directly through the `CCryptoBoringSSL` module of swift-crypto 5.2.0, with
  its assembly or built with `OPENSSL_NO_ASM` (`NoAsm`): its portable C, the competitor the portable builds are judged
  against ([§8.1](#81-the-harness)).
- **Branch and load review**: listing every conditional branch and every data-indexed load of the compiled functions;
  each forward branch must test a public value, and each load's index must be public
  ([§4.5](#45-reviewing-branches-and-table-loads-in-the-disassembly)).
- **`Builtin` intrinsic**: an LLVM intrinsic reached through Swift's `Builtin` module (the `BuiltinModule` feature). It
  reaches the overflow intrinsics BytesCrypto's carry chains use and `aese`, `aesmc`, `sha256h`, and `pmull`, but not
  overloaded intrinsics, and `sha512h` and `eor3` crash the compiler for iOS-family targets, so the C shim stays
  ([§1.3](#13-three-builds-and-the-c-shim)).
- **Carry chain**: multi-limb addition or subtraction through the carry flag, `adds`, `adcs`, and `sbcs`; the P-256
  and RSA products write them with `Builtin`'s overflow intrinsics
  ([§9.1](#91-where-the-gap-is-and-what-it-is)).
- **`CBytesCrypto`, header-only C shim**: BytesCrypto's C module, one header of `static inline
  __attribute__((always_inline))` wrappers, one per cryptography instruction, plus DIT; Swift inlines each wrapper as
  the instruction itself ([§1.3](#13-three-builds-and-the-c-shim)).
- **Chain bound, throughput bound**: what limits a loop: its longest dependency chains, or the issue slots its µops
  need. Count every vector µop: at about 12.5 a block in all, twelve AES blocks need 37.5 issue cycles against 32 for
  their chains, so the slots bind ([§3.1](#31-aes-counter-mode-twelve-chains-in-flight)); CPU Counters tells which.
- **`_checkIndex` regression**: P-256's ECDH at 1.94 M instructions after an access-level change pushed the ladder past
  the inliner's budget, leaving `InlineArray._checkIndex` a call at 5,383 sites; point doubling and addition
  `@inline(never)` took it back to 0.816 M ([§3.8](#38-p-256-a-field-written-for-p-a-comb-masked-selection-signed-windows)).
- **Code gate**: a rule on the compiled code of a function: instructions its loop must contain, calls or instructions it
  must not, or no conditional branch of given kinds
  ([§4.5](#45-reviewing-branches-and-table-loads-in-the-disassembly)).
- **Comb (`multiplyGenerator`)**: P-256's k·G in 37 signed 7-bit windows, each adding an entry of its own literal table
  of 1·2⁷ⁱG … 64·2⁷ⁱG by one mixed addition; no doublings run between windows (one is computed and selected in the last,
  defensively). P-384 has none ([§3.8](#38-p-256-a-field-written-for-p-a-comb-masked-selection-signed-windows)).
- **Combination by powers**: joining the lanes' chunk MACs in order, each computed from zero: y ← y·Hᴸ ⊕ g for GHASH, h
  ← h·rᴸ + g mod 2¹³⁰ − 5 for Poly1305, L the chunk's block count, Hᴸ and rᴸ by square-and-multiply on the public L
  ([§6](#6-multi-core-parallelciphers-tls-lanes-scrypt-lanes)).
- **Comparison package**: the benchmark-only package that compares BytesCrypto with CryptoKit, Security, CommonCrypto,
  BoringSSL, and swift-crypto on BoringSSL, so no library package takes a third-party dependency
  ([§8.1](#81-the-harness)).
- **Constant-time count check**: one operation run with several secrets, each secret's minimum retired-instruction count
  compared; "same" when their spread is within noise, checked against a variable-time positive control
  ([§4.4](#44-constant-time-by-instruction-counts)).
- **`constantTimeEquals`**: the public comparison of two spans with no early exit (the OR of their bytes' XORs); the
  AEADs' `open` and the `lanes:` forms compare tags with it ([§4.1](#41-the-rules-in-the-sources)).
- **Core row, API row**: the comparison's two kinds of row. A core row keeps keys outside the timed call, writes into
  the caller's buffer, and passes digests where the API allows; an API row times the library's natural one-shot call,
  allocations included ([§8.1](#81-the-harness)).
- **CryptoKit, Security, CommonCrypto**: Apple's cryptography, compared as the system ships it, with its own hardware
  code in every row and every build ([§8.1](#81-the-harness)).
- **`CryptoTables`**: the program that generates the comb's and verification's tables, as
  literal data from the module's own arithmetic, so no use pays a `swift_once` check
  ([§1.1](#11-what-is-in-the-module)).
- **Destructive operand, register assignment**: `sha256h` overwrites its first operand while `sha256h2` needs the old
  value, so one copy a quad is unavoidable; the assignment decides whether it sits on the chain (a C test program: 93.4
  cycles a block as LLVM assigns, 85.1 as BoringSSL does) ([§9.1](#91-where-the-gap-is-and-what-it-is)).
- **Differential test**: the same input through two implementations, the outputs compared; it needs no published
  answer, so it reaches every length, key, and split point ([§7.3](#73-differential-tests)).
- **Eight-block ChaCha20**: `ChaCha20.xor` keeps one block per vector lane, word w of blocks 0 to 7 in one
  `SIMD8<UInt32>`, so each quarter-round step is one instruction for eight blocks; `xorTransposed` transposes the words
  back into blocks ([§3.3](#33-chacha20-eight-blocks-across-lanes-and-the-three-short-paths)).
- **Fast set, bulk set**: `swift test` runs the fast set; `BULK_TESTS=1 swift test -c release` adds the `.bulk` suites.
  Wycheproof's vectors split by class (a result and its sorted flags): one of each class in the fast set, the rest in
  the bulk set (`VectorSplit`) ([§7.2](#72-project-wycheproof)).
- **Four-limb window (`RSAModulus`)**: RSA's product in blocks of four limbs: each row adds four limbs times one, with
  its own carry limb, into a window held in registers, so a product costs 5.3 instructions
  ([§3.11](#311-rsa-verification)).
- **`HardwareCrypto`, `Portable`**: the package traits that choose the code. Every crypto path tests
  `#if HardwareCrypto && arch(arm64) && !Portable`; under `Portable` the shim declares nothing, and without the
  default traits it isn't linked ([§1.3](#13-three-builds-and-the-c-shim)).
- **`HashFunction`**: the protocol HMAC, PBKDF2, and HKDF are generic over: `blockByteCount`, `digestByteCount`,
  `init()`, `update(_:)`, `finalize(into:)` ([§2.3](#23-hashes-and-macs)).
- **In-place seal and open**: the AEADs encrypt or decrypt the caller's `MutableRawSpan` where it lies and return the
  tag as an `InlineArray<16, UInt8>`, with no copy and no allocation; a failed `open` throws `.mismatch` with the
  buffer holding the ciphertext it was given ([§2.1](#21-aeads-aesgcm-and-chacha20poly1305)).
- **`InlineArray` results**: tags, digests, and fixed-size key encodings returned as `InlineArray` values (a tag
  `InlineArray<16, UInt8>`, a SHA-256 digest `<32, UInt8>`, `x963Bytes` `<65, UInt8>`), in registers or the caller's
  frame ([§5.2](#52-where-the-zeros-come-from)).
- **Integer-product GHASH (`multiplyByIntegerProducts`)**: the portable builds' GHASH (BearSSL's `ghash_ctmul64`): each
  64 × 64 carry-less product from integer multiplies of operands masked to every fourth bit, so no carry reaches a
  counted bit ([§3.12](#312-the-portable-builds-bitsliced-aes-ghash-by-integer-products-renamed-rounds)).
- **Karatsuba middle term**: GHASH's third product, (x₀ ⊕ x₁)·(h₀ ⊕ h₁), corrected by the low and high products. The
  key's factor is precomputed (`powerSums`), and the batch loops pair two blocks with `zip1` and `zip2` so the block's
  factor stays in vector registers ([§3.2.1](#321-stitched-seal-and-open)).
- **Keyed state**: an HMAC's inner and outer hash states after the two pad blocks. `HMAC.init` computes them once and
  each message starts from a copy, so a PBKDF2 iteration is two compressions; `HKDF<H>.Expander` keys once for many
  outputs ([§3.6](#36-hmac-hkdf-pbkdf2-reuse-the-keyed-state)).
- **`KeyedAEAD`**: the internal struct of two optionals, `AESGCM` and `ChaCha20Poly1305`, its `mutating` methods
  `@inline(__always)`, through which TLS and HPKE choose a cipher at run time with no existential and no box
  ([§2.1](#21-aeads-aesgcm-and-chacha20poly1305)).
- **Known-answer test**: a primitive run on a standard's published input, its output compared byte for byte
  ([§7.1](#71-known-answer-vectors)).
- **Lane, chunk (`ParallelCiphers`)**: a lane is one iteration of `DispatchQueue.concurrentPerform`, which Dispatch
  runs on its own threads, and a chunk the part of the message it handles: at most 32 lanes and one per 64 KiB
  (`minimumChunk`), each chunk but the last whole serial batches. Not a vector lane
  ([§6.1](#61-chunks-lanes-and-the-thresholds)).
- **Long-division entry (`RSAModulus.toMontgomery`)**: entering Montgomery form as s·R mod n by long division, s·2⁶⁴ mod
  n once per limb, instead of a product with R² mod n; key parsing went from 6.4–22 µs to 0.12–0.15
  ([§3.11](#311-rsa-verification)).
- **Masked select, scan (`combSelect`)**: reading every table entry and keeping one with an all-ones-or-zero mask, so no
  address depends on a secret; the comb's scan is 14 NEON instructions an entry, all 64 entries every window
  ([§3.8](#38-p-256-a-field-written-for-p-a-comb-masked-selection-signed-windows)).
- **Multi-buffer hashing**: independent messages interleaved in one loop, so that one's `sha256h` issues while another's
  waits. BytesCrypto does this for two SHA-256 streams
  ([§3.5](#35-sha-hardware-rounds-constants-and-the-register-assignment-limit)).
- **`MutableRawSpan`**: a non-escapable view of memory someone else owns, which the callee may write but not keep
  ([§1.2](#12-design-rules-every-api-follows)).
- **Noise (in the count check)**: the largest gap between a secret's two smallest runs
  ([§4.4](#44-constant-time-by-instruction-counts)).
- **Optimized, portable, and portable-no-c builds**: Bytes' three builds: the default traits; `--traits Portable` (the
  C modules' portable fallbacks); `--disable-default-traits` (no C). Both portable builds compile the same Swift for
  BytesCrypto, so its matrix has two columns, hardware and Swift ([§1.3](#13-three-builds-and-the-c-shim)).
- **Overlapping loads (`loadPaddedWords`)**: 1 to 15 bytes read without reading past them: two overlapping 8-byte loads
  for 8 or more, two 4-byte loads for 4 to 7, bytes below that, each shifted into place; for GCM's and Poly1305's last
  partial block ([§3.2.4](#324-short-messages-and-tails)).
- **`P256Field`, `P256Scalar`**: P-256's arithmetic mod p and mod n, four limbs as properties, carries through
  `Builtin`. The prime's shape makes −p⁻¹ mod 2⁶⁴ equal to 1, so each field reduction round's multiplier is the low limb
  ([§3.8](#38-p-256-a-field-written-for-p-a-comb-masked-selection-signed-windows)).
- **Partial specialization**: specializing a function for some of its generic parameters only. Swift doesn't, so a
  signing entry generic in its hash ran the curve arithmetic unspecialized (14.9 M instructions against 2.04 M) until
  it was split ([§3.10](#310-ecdsa-verification-and-signing)).
- **Poisoned output**: The comparison fills each contest's output buffer with `0xA5` before each implementation runs,
  so one that writes nothing can't pass on the last one's bytes ([§7.3](#73-differential-tests)).
- **Powers table (`powers`, `powerSums`)**: H¹ … H⁹ and each one's halves XORed (the key's Karatsuba factor), computed
  once in `AESGCM.init` in the hardware build, 288 bytes inside the value; the loops use H⁸ … H¹, the short path H⁹
  ([§3.2.2](#322-ghash-by-pmull-three-products-eight-blocks-one-reduction)).
- **Radix-2⁶⁴ limbs (Poly1305)**: h in two 64-bit limbs and a few bits more, four wide and two narrow products a block
  against nine with 44-bit limbs; the clamp on r lets products past 2¹³⁰ fold as r1 + (r1 >> 2)
  ([§3.4](#34-poly1305-limbs-and-stitching-with-chacha20)).
- **Ratio**: Bytes' time divided by the best other implementation's; below 1 means Bytes is faster
  ([§8.1](#81-the-harness)).
- **Reciprocal (2-by-1 division)**: v = ⌊(2¹²⁸ − 1)/d⌋ − 2⁶⁴ for the normalized modulus' top limb d, computed once,
  which turns each quotient digit's 128-by-64 division into multiplies (arm64 has no such divide)
  ([§3.11](#311-rsa-verification)).
- **Reference table**: the table at the end of each subsection of §2 that names every public declaration of the
  primitive ([§2](#2-the-apis-one-primitive-at-a-time)).
- **Renamed rounds (`compressPortably`)**: the portable SHA rounds rename the working variables instead of shifting
  them, eight rounds (SHA-256) or five (SHA-1) written out at a time, the schedule in sixteen words at constant
  indices ([§3.5](#35-sha-hardware-rounds-constants-and-the-register-assignment-limit)).
- **`Residue`**: the generic Montgomery arithmetic over 4 or 6 limbs with CIOS rows; P-384's field and scalars
  ([§3.9](#39-p-384-in-swift)).
- **Restore**: on a tag mismatch, `open` encrypts what it already decrypted back with the same keystream, so the buffer
  holds the ciphertext it was given when it throws: the stitched part serially, the whole message on lanes
  ([§3.2.3](#323-open-in-one-pass-with-a-restore), [§6.5](#65-open-on-lanes-restore-on-a-bad-tag)).
- **Scalar key block (`ChaCha20.keyBlock`)**: ChaCha20's block 0, the Poly1305 key, computed in general registers:
  four independent quarter rounds of 1-cycle steps, a shorter chain than a vector pass's block; for empty messages and
  from 193 bytes ([§3.3](#33-chacha20-eight-blocks-across-lanes-and-the-three-short-paths)).
- **Scratch (scrypt's)**: the caller's memory for ROMix's tables, sized by `Scrypt.scratchByteCount(…, lanes:)` (one
  table region per lane); `deriveKey(…, scratch:into:)` then allocates nothing, and the caller clears it
  ([§3.7](#37-scrypt-memory-and-a-chain-that-stays-scalar)).
- **`SecretBytes`, `secureZero`**: a heap secret in an immutable `final class` whose last reference clears it before
  it is freed; and a clear the optimizer keeps (`memset_s`, or `explicit_bzero` with glibc), the module's one place
  that calls them ([§2.10](#210-secrets), [§4.6](#46-wiping-secrets)).
- **Short-message path, tail keystream**: AES-GCM below 128 bytes, and every message's last fewer-than-128 bytes: J₀
  from two loads, E(K, J₀) and the tail's counter blocks in one AES pass of 2, 4, 6, or 9 blocks (`tailKeystream`), and
  the tail's GHASH aggregated ([§3.2.4](#324-short-messages-and-tails)).
- **Signed windows (Booth recoding)**: the scalar's windows as digits from −2ʷ⁻¹ to 2ʷ⁻¹, so a table of 2ʷ⁻¹ multiples
  serves and the sign is a masked negation: 7-bit windows for the comb, 5-bit for the ladder (52 additions where
  unsigned 4-bit windows took 64) ([§3.8](#38-p-256-a-field-written-for-p-a-comb-masked-selection-signed-windows)).
- **SLP's trap**: LLVM's SLP vectorizer turning a scalar kernel's edges into vector code: scalar Salsa20/8's XOR and add
  moved every word between register files; loading 64-bit pairs keeps them scalar, and a code gate on the loop holds
  it ([§3.7](#37-scrypt-memory-and-a-chain-that-stays-scalar)).
- **Stitching**: two independent computations on different units in one loop body, close enough for the core's window
  to hold both: AES rounds with GHASH's `pmull` products, ChaCha20's vector rounds with Poly1305's multiplies
  ([§3.2.1](#321-stitched-seal-and-open), [§3.4](#34-poly1305-limbs-and-stitching-with-chacha20)).
- **swift-crypto on BoringSSL**: swift-crypto 5.x re-exports CryptoKit on Darwin, so the comparison builds a patched
  copy with its `canImport(CryptoKit)` and `canImport(CommonCrypto)` checks forced off, and confirms that none of its
  objects calls Apple's cryptography ([§8.1](#81-the-harness)).
- **Timing harness**: a program that runs one operation many times with a chosen secret and reports the instructions and
  cycles of the measured loop (from `proc_pid_rusage`, after a warm-up pass)
  ([§4.4](#44-constant-time-by-instruction-counts)).
- **TLS record layer**: `TLSRecordProtection` seals and opens one record; `TLSRecordSealer` and `TLSRecordOpener` are
  `~Copyable` `ResettableByteTransform`s (so `ByteTransform`s) that frame a stream into records. With `sealingLanes`
  above 1 the sealer seals full records in parallel, the stream unchanged ([§6.6](#66-tls-records-and-scrypt)).
- **Twelve-block kernel (`AES.counterModeBatches12`, `batches12`, `round12`)**: counter mode on 192 bytes at a time: an
  `@inline(never)` switch over the nine pairs of key size and counter layout, each case one straight-line loop of the
  `@inline(__always)` body `batches12` ([§3.1](#31-aes-counter-mode-twelve-chains-in-flight)).
- **Typed errors (`BytesError`)**: every throwing API names its error. BytesCrypto throws five of `BytesError`'s cases
  (`.mismatch`, `.invalidValue`, `.insufficientCapacity`, `.insufficientData`, `.trailingData`)
  ([§5.4](#54-typed-throws-and-the-error-model)).
- **Variable-base ladder (`JacobianPoint.multiply`)**: k·P for a point known only at run time: 1P … 16P built per call,
  then 52 signed 5-bit windows (77 for P-384): 255 doublings and 52 additions whatever the digits, each entry read under
  masks ([§3.8](#38-p-256-a-field-written-for-p-a-comb-masked-selection-signed-windows)).
- **Win, tie, ceiling**: a win is a p50 below every competitor's beyond the run's noise, with no more mallocs or system
  calls than any; within 5% is a tie, not a win; where a hardware unit bounds everyone, equal is the ceiling, shown with
  CPU Counters. A row without a competitor is not won ([§8.1](#81-the-harness)).
- **`withDataIndependentTiming`**: the internal wrapper that sets PSTATE.DIT through Apple's
  `timingsafe_enable_if_supported()` (which checks the CPU and issues the speculation barrier) and restores it with
  `timingsafe_restore_if_supported(_:)`, around private-key derivation, ECDH, and ECDSA signing; nothing around the
  symmetric ciphers ([§4.3](#43-data-independent-timing)).
- **Workspace (`RSAModulus.withWorkspace`)**: one stack `InlineArray` of limbs, sized by the modulus' limb count, that
  RSA's arithmetic reads through pointers, each index's range stated at its `unsafe`; `InlineArray` subscripts had kept
  two compares and a branch a product ([§3.11](#311-rsa-verification)).
- **Written-out rows**: a fixed-count loop of multi-limb rows replaced by explicit calls of an `@inline(__always)` row,
  so the accumulator stays in registers: P-384's six rows, −13 to −15% time; nothing at four limbs
  ([§3.9](#39-p-384-in-swift)).
- **Wycheproof**: Project Wycheproof's vectors for known attacks and edge cases, each valid, invalid, or acceptable (the
  implementation states its policy); BytesCrypto runs every vector of its AEAD, MAC, HKDF, ECDSA, ECDH, and RSA sets
  ([§7.2](#72-project-wycheproof)).
- **Zero-malloc gate**: a package-benchmark threshold holding `"mallocCountTotal" : 0` for one benchmark; `swift package
  benchmark thresholds check` fails if its p90 malloc count rises above it. BytesCrypto has 26, all zero but PEM parsing
  and the multi-core ciphers ([§5.1](#51-the-allocation-gates)).
