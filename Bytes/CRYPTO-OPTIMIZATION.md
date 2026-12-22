# Fast, safe cryptography in Swift: BytesCrypto and the techniques behind it

BytesCrypto is a cryptography module written for spans. Every operation reads and writes memory the caller owns, none
of the measured operations allocates, secrets are handled in constant time and wiped when done, and on Apple silicon
the hot loops run on the CPU's AES, carry-less multiply, and SHA instructions through a small header-only C shim. The
same algorithms exist in portable Swift for every other machine. This document shows each API next to the code it
replaces, then the techniques that make each primitive fast: what the CPU or the compiler did, what changed, what it
measured, and when the technique stops paying.

**Who it is for.** You have read [CRYPTO-FOUNDATIONS.md](CRYPTO-FOUNDATIONS.md), or you follow its links: you know what
an AEAD, a hash, a key derivation, and a signature are for, and you can look up GHASH or Montgomery form when a section
uses them. The CPU background is [FOUNDATIONS.md](FOUNDATIONS.md); the general Swift techniques (state in registers,
inlining, allocation-free code) are [OPTIMIZATION.md](OPTIMIZATION.md)'s, and this document links to them instead of
repeating them.

**What it covers.** The module's layout, its builds, and its design rules (§1); every public API against the code it
replaces (§2); the techniques, primitive by primitive (§3); constant time in practice (§4); allocation-free code and
typed errors (§5); the multi-core forms (§6); testing (§7); measuring, and the results against CryptoKit, Security,
CommonCrypto, BoringSSL, and swift-crypto (§8); and what Swift can't reach yet (§9).

**Honesty rules.** Every number names its source, machine, and baseline in an HTML comment (invisible in rendered
Markdown; the online page shows them on request). "Faster" always means measured against a named implementation, on
the same machine, in the same run. Where BoringSSL's assembly wins, the document says so and shows why. Claims about
machine code go no further than the listings show. BytesCrypto makes no audit claim: it says of itself that it is not
independently audited.
<!-- src: Bytes/Sources/BytesCrypto/ChaCha20Poly1305.swift, the type's documentation ("not independently audited") -->

**The machines.** CryptoComparison's numbers through 2026-11-29, and the records of 2026-11-27 and 2026-11-28, are from
an Apple M1 Max (8 performance and 2 efficiency cores, about 3.2 GHz; 3.21 GHz measured under the AES loops);
CryptoComparison's 2026-12-05 pass is from an Apple M3 Ultra. The older baselines of `Bytes/Benchmarks/RESULTS.md`
(`m3-final`, `d2-*`, `trk-*`, `p2crypto-*`) and its `RESULTS-ecc.md`, `RESULTS-rsa.md`, and `RESULTS-scrypt-x509.md` are
from an Apple M3 Ultra (24 performance and 8 efficiency cores, about 4.05 GHz). The two never share a table or a figure:
a ratio across machines with different clocks and cores means nothing. Software: macOS 27.2 and release builds;
CryptoComparison and the listings use Xcode 27.3 with Swift 6.4.4, and the older M3 Ultra log names its own compiler
(Swift 6.4.2).
The M3 Ultra's instruction timings quoted below are its hardware probes of 2026-11-29 (macOS 27.2.1, Xcode 27.3,
Swift 6.4.4; 4.05 GHz).
<!-- src: Tools/probes/results/M3-Ultra-2026-11-29/machine.tsv (macos 27.2.1 (26B131), xcode 27.3, swift 6.4.4) and insn-clock.tsv (median 4.050 GHz); Bytes/Benchmarks/RESULTS.md lines 10–11 (M3 Ultra except the sections marked M1 Max); CryptoComparison/RESULTS.md header and "Method" (idle M1 Max) -->

**How to read it.** Each technique has the same shape: the problem; why the CPU or the compiler behaves that way; the
technique; a real example from the sources; the measured effect; and when not to use it. Two sections of §3 are
labeled results rather than techniques: §3.9 (P-384, which needed nothing new) and §3.13 (parsing). Terms are **bold**
where they're defined, and the [Glossary](#glossary) collects the new ones; CRYPTO-FOUNDATIONS.md's terms are linked
there. The online page draws the marked figures interactively: twelve AES blocks moving through the pipelines, a GHASH
reduction you can type into, the comb's masked scan, the multi-core combination of MACs. In the Markdown each has a text
version in its place.

**A note on the listings.** Assembly comes from the release object of BytesCrypto (Xcode 27.3, Swift 6.4.4, the
default build), disassembled with `xcrun objdump -d --no-show-raw-insn --symbolize-operands` or summarized with
`Tools/loops` and `Tools/calls`, or from small probes compiled for this document; each listing says which. Files named
`listings/…` and `probes/…` are the documents' working set, kept outside the repository
(`~/Scratch/crypto-docs.noindex/` on the machine that made them). Each is reproducible: a listing by running the
command it names on BytesCrypto's release object (`swift build -c release --target BytesCrypto` in `Bytes`), a probe
by compiling or running its source as the text says.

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
  - [3.8 P-256: a field in C, a comb, masked selection, signed windows](#38-p-256-a-field-in-c-a-comb-masked-selection-signed-windows)
  - [3.9 P-384 in Swift](#39-p-384-in-swift)
  - [3.10 ECDSA verification and signing](#310-ecdsa-verification-and-signing)
  - [3.11 RSA verification](#311-rsa-verification)
  - [3.12 The portable builds: bitsliced AES, GHASH by integer products, renamed rounds](#312-the-portable-builds-bitsliced-aes-ghash-by-integer-products-renamed-rounds)
  - [3.13 Parsing without allocating: ASN.1, DER, PEM, X.509](#313-parsing-without-allocating-asn1-der-pem-x509)
- [4. Constant time in practice](#4-constant-time-in-practice)
  - [4.1 The rules in the sources](#41-the-rules-in-the-sources)
  - [4.2 Masks over branches, in the instruction stream](#42-masks-over-branches-in-the-instruction-stream)
  - [4.3 Data Independent Timing](#43-data-independent-timing)
  - [4.4 `Tools/ct-check`: constant time by counts](#44-toolsct-check-constant-time-by-counts)
  - [4.5 `calls --branches`, `loops --require/--forbid`, and the codegen list](#45-calls---branches-loops---require--forbid-and-the-codegen-list)
  - [4.6 Wiping secrets](#46-wiping-secrets)
  - [4.7 What is variable time, deliberately](#47-what-is-variable-time-deliberately)
- [5. Allocation-free, syscall-free, and typed errors](#5-allocation-free-syscall-free-and-typed-errors)
  - [5.1 The gates, and the two baselines](#51-the-gates-and-the-two-baselines)
  - [5.2 Where the zeros come from](#52-where-the-zeros-come-from)
  - [5.3 The traps met](#53-the-traps-met)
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
  - [8.5 Round 2 (2026-11-29)](#85-round-2-2026-11-29)
  - [8.6 Results on the M3 Ultra](#86-results-on-the-m3-ultra)
- [9. What Swift cannot reach yet](#9-what-swift-cannot-reach-yet)
  - [9.1 Where the gap is, and what it is](#91-where-the-gap-is-and-what-it-is)
  - [9.2 The levers that exist, and are not pulled](#92-the-levers-that-exist-and-are-not-pulled)
  - [9.3 The rejected and superseded experiments, in one table](#93-the-rejected-and-superseded-experiments-in-one-table)
  - [9.4 What would help, and where it is proposed](#94-what-would-help-and-where-it-is-proposed)
- [Glossary](#glossary)

## 1. BytesCrypto at a glance: layout, builds, and design rules

BytesCrypto is one Swift module of the Bytes package, with a header-only C module, `CBytesCrypto`, for the CPU's
cryptography instructions. This section says what the module holds, how its three builds choose their code, and the rules
every API follows. The general mechanism of package traits and builds is
[OPTIMIZATION.md §15](OPTIMIZATION.md#15-builds-and-traits-optimized-portable-and-no-c); what each primitive promises is
[CRYPTO-FOUNDATIONS.md §1](CRYPTO-FOUNDATIONS.md#1-what-each-primitive-is-for).

### 1.1 What is in the module

The module is 30 Swift files in `Bytes/Sources/BytesCrypto` and one C header in `Bytes/Sources/CBytesCrypto/include`:

| File | Lines | What it holds | Public types and functions |
|---|---:|---|---|
| `AES.swift` | 824 | The key schedule, one-block encryption, counter mode in three counter layouts, the twelve-block kernels, the one-pass tail | `AES`, `AES.Counter` |
| `AESDecryption.swift` | 334 | The inverse cipher on `aesd`/`aesimc` (bitsliced in the portable builds) and CBC decryption, eight blocks in flight | `AES.decrypt(_:)`, `AES.CBCDecryptor` |
| `AESBitsliced.swift` | 336 | The portable builds' cipher: four blocks in eight 64-bit planes (BearSSL's `aes_ct64`) | none (`package`) |
| `AESGCM.swift` | 900 | GHASH (`pmull`, or integer products), the stitched seal and open loops, the short-message path | `AESGCM` |
| `AEAD.swift` | 80 | `package protocol AEAD`, the internal `KeyedAEAD` (two optionals) and `perMessageNonce` | none |
| `ChaCha20Poly1305.swift` | 664 | ChaCha20 across vector lanes, Poly1305 on 64-bit limbs, the stitched loop | `ChaCha20Poly1305` |
| `ParallelCiphers.swift` | 409 | Multi-core counter mode and AEADs, GHASH and Poly1305 combination | `ParallelCiphers`, the `lanes:` forms |
| `SHA.swift` | 1,128 | SHA-1, SHA-224, SHA-256, SHA-384, SHA-512, each on the SHA instructions or in Swift; `constantTimeEquals` | `HashFunction`, `SHA1`, `SHA224`, `SHA256`, `SHA384`, `SHA512`, `constantTimeEquals(_:_:)` |
| `MD5.swift` | 109 | MD5 (RFC 1321), for formats that use it (StuffIt 5's password check) | `MD5` |
| `BLAKE2.swift` | 597 | BLAKE2s and BLAKE2sp (RAR5's file hash: eight leaves, four per vector pass), optionally keyed, salted, personalized | `BLAKE2s`, `BLAKE2sp` |
| `KeyDerivation.swift` | 397 | HMAC, PBKDF2 (and `PBKDF2.Chain`, one block advanced in steps), HKDF over any `HashFunction` | `HMAC`, `PBKDF2`, `PBKDF2.Chain`, `HKDF` |
| `KeyDerivationCache.swift` | 134 | Derived keys kept by ID, each derived once while other callers wait, wiped in place | `KeyDerivationCache` |
| `Scrypt.swift` | 271 | scrypt: ROMix, BlockMix, Salsa20/8, lanes for p | `Scrypt` |
| `ECField.swift` | 579 | Montgomery arithmetic mod the curves' primes and orders, generic over 4 or 6 limbs | none (`package`) |
| `P256Field.swift` | 292 | P-256's field with its special reduction, in C or Swift | none (`package`) |
| `ECCurve.swift` | 741 | The curves, Jacobian points, signed windows, the comb, verification's NAF | none |
| `ECKeys.swift` | 520 | Key and signature parsing, ECDSA verification, ECDH, generic over the curve | none |
| `ECDSASigning.swift` | 233 | ECDSA signing with RFC 6979's nonces, hedged or deterministic | none |
| `NISTCurves.swift` | 571 | The concrete `P256` and `P384` types over the generic cores | `P256`, `P384` |
| `ECGeneratorTables.swift` | 4,053 | Literal tables for the generator (P-256's comb, verification's multiples), written by `CryptoTables` | none |
| `RSA.swift` | 867 | RSA public keys and PKCS #1 v1.5 verification on 16 to 64 limbs | `RSA` |
| `RSAPSS.swift` | 182 | RSASSA-PSS parameters and verification | `RSA.PSSParameters`, `isValidPSSSignature` |
| `HPKE.swift` | 396 | HPKE base mode with DHKEM(P-256, HKDF-SHA256) | `HPKE` |
| `TLS.swift` | 410 | TLS 1.3's suites, alerts, key schedule, traffic keys, transcript | `TLSCipherSuite`, `TLSContentType`, `TLSAlert`, `TLSSecret`, `TLSTrafficKeys`, `TLSKeySchedule`, `TLSTranscript` |
| `TLSRecord.swift` | 676 | The record layer, as one record at a time and as pipeline stages | `TLSRecordProtection`, `TLSRecordSealer`, `TLSRecordOpener` |
| `ASN1DER.swift` | 645 | DER tags, elements, object identifiers, times | `ASN1Tag`, `ASN1Element`, `ASN1ObjectIdentifier`, `X509Time`, reader methods |
| `DER.swift` | 281 | DER for keys and signatures, and PEM | `PEM`, `readASN1Contents(_:)` |
| `X509Certificate.swift` | 954 | Certificates parsed in place, their names and extensions, signature checks | `X509Certificate`, `X509Name` and seven more |
| `Secrets.swift` | 159 | A heap secret cleared when freed; a clear the optimizer keeps; passwords as UTF-16 units | `SecretBytes`, `secureZero(_:)`, `PasswordEncoding` |
| `DataIndependentTiming.swift` | 69 | PSTATE.DIT around private-key and nonce operations, through Apple's `timingsafe` API | none |
| `CBytesCrypto.h` | 282 | One `static inline` wrapper per instruction, the `timingsafe` and DIT wrappers (and, on that date, P-256's field product in C, moved to Swift on 2026-12-12) | (C) |

<!-- src: `wc -l Bytes/Sources/BytesCrypto/*.swift Bytes/Sources/CBytesCrypto/include/CBytesCrypto.h` on the working tree of 2026-12-20; public types from `rg 'public ' Bytes/Sources/BytesCrypto` -->

That is 17,811 lines of Swift, 4,053 of them generated tables, and 18,093 with the header (the C target's
`CBytesCrypto.c` is three lines: everything is in the header).
<!-- src: arithmetic on the line counts above -->

BytesCrypto is the package's library product for cryptography, documented by the `BytesCrypto.docc` catalog. Two executable
targets beside it are the repository's own tools: `CryptoTiming` runs one secret-handling operation many times with a chosen
secret, for `Tools/ct-check` ([§4.4](#44-toolsct-check-constant-time-by-counts)), and `CryptoTables` writes
`ECGeneratorTables.swift` from the module's own arithmetic.
<!-- src: Bytes/Package.swift products and the CryptoTiming and CryptoTables targets; ECGeneratorTables.swift first line -->

Inside the module, the parts build on each other like this (one arrow for each use; the multi-core forms in
`ParallelCiphers.swift` use the two AEADs and AES):

```mermaid
flowchart TD
    C["CBytesCrypto (C header)"] --> AES["AES, AESBitsliced"]
    C --> SHA["SHA1 … SHA512"]
    C --> EC["ECField, P256Field, ECCurve, ECKeys, ECDSASigning"]
    AES --> GCM["AESGCM"]
    C --> GCM
    CHACHA["ChaCha20Poly1305"] --> AEAD["AEAD, KeyedAEAD"]
    GCM --> AEAD
    SHA --> KDF["HMAC, HKDF, PBKDF2"]
    KDF --> SCRYPT["Scrypt"]
    KDF --> EC
    EC --> CURVES["P256, P384"]
    DER["ASN1DER, DER, PEM"] --> CURVES
    DER --> RSA["RSA, RSA-PSS"]
    DER --> X509["X509Certificate"]
    CURVES --> X509
    RSA --> X509
    AEAD --> TLS["TLS, TLSRecord"]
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

**Nothing allocates on a measured single-threaded operation.** In the comparison's final run, no measured Bytes row
allocates except PEM parsing (3 mallocs a key), and no Bytes row makes a system call; every other library allocates on
some row where Bytes doesn't (Security's key generation also makes 45 system calls). The threaded rows (the `lanes:`
forms, scrypt on 4 lanes) have no allocation rows in that run: they are unmeasured, not zero, and at the starting point
scrypt on 4 lanes made 7 mallocs and 6 system calls, Dispatch's threads among them. [§5](#5-allocation-free-syscall-free-and-typed-errors) shows where the zeros come from; the rule for
callers is in [§2.12](#212-summary-table): the span, `InlineArray`, and `…Bytes` forms don't allocate, the `[UInt8]` and
`String` forms do.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: the final run" (M1 Max), "Allocations and system calls"; "the starting point" (scrypt on 4 lanes: 7 mallocs, 6 system calls; Security's key generation 45 system calls) -->

**Typed throws.** Everything that can fail throws `BytesError` (`throws(BytesError)`): `.mismatch` for a tag that
doesn't match or a DER element with an unexpected tag, `.invalidValue` for a malformed input, `.insufficientData` for one
cut short, `.trailingData` for bytes after a DER element, `.insufficientCapacity` for a scrypt scratch buffer too small.
TLS record protection
throws `TLSAlert`, the alert a peer should get. A typed error is returned as its own type, with no `any Error` box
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

**Access follows use.** What another package or the app uses is `public`, including ECDSA signing (`signature(for:)` and
its two siblings), RSA-PSS verification, and `SHA224`. What only the package's own targets use (tests, `CryptoTiming`,
benchmarks) is `package`: the `AEAD` protocol, GCM's `FieldElement`, `Poly1305`, the Montgomery `Residue` and
`P256Field`, the moduli and `P256Curve`/`P384Curve`, `SHA512Core`, `AESBitsliced`, `TLSRecord`, the `DataIndependentTiming`
enum, and the two signing hooks that would give a key away: signing with a chosen nonce
(`signature(digest:nonce:)`) and RFC 6979's nonces themselves (`deterministicNonces`). The rest is internal:
`JacobianPoint`, `KeyedAEAD`, `perMessageNonce`, `withDataIndependentTiming`.
<!-- src: the declarations in AEAD.swift, AESGCM.swift (FieldElement), ChaCha20Poly1305.swift (Poly1305), ECField.swift (Residue), P256Field.swift, ECCurve.swift (moduli, curves, JacobianPoint), SHA.swift (SHA512Core), AESBitsliced.swift, TLSRecord.swift (TLSRecord), DataIndependentTiming.swift, NISTCurves.swift (signature(digest:nonce:), deterministicNonces) -->

**What is not here**, so you don't look for it: AES decryption for the AEADs (counter mode and GCM never run the inverse
cipher; the inverse cipher and CBC decryption exist for archives, `AESDecryption.swift`), RSA signing and RSA encryption, SHA-3, X25519, Ed25519 (planned, with SHA-3 and X25519, in phase 4 of
`Writeups/Codecs-Crypto-Plan-2026-11-28.md`; the sources hold only the `ed25519` object identifier), X.509 path
validation (an `X509Validator` is phase 5 and decision 9 of the same plan; `isSigned(by:)` checks one signature),
TLS handshake messages (the key schedule takes the handshake's secrets and hashes from the application), AES-CBC
encryption (only decryption, for 7z's and RAR's archives), and Argon2.
<!-- src: AES.swift header; RSA.swift doc comment ("signing and encryption aren't implemented"); TLS.swift header; ASN1DER.swift `ed25519`; Writeups/Codecs-Crypto-Plan-2026-11-28.md "Order" items 4–5 and decision 9 -->

### 1.3 Three builds, and the C shim

Bytes builds three ways: **optimized** (the default traits), **portable** (`--traits Portable`: the C modules' portable
fallbacks, compiled on Apple silicon so they can be measured), and **portable-no-c** (`--disable-default-traits`: no C
modules at all). Every crypto path chooses its code with one condition:

```swift
#if HardwareCrypto && arch(arm64) && !Portable
```
<!-- src: AES.swift, AESGCM.swift, SHA.swift, P256Field.swift (the `#if` lines); DataIndependentTiming.swift adds `&& canImport(Darwin)` -->

Under `Portable`, `BYTES_PORTABLE` is defined and `CBytesCrypto.h` declares nothing (its body is inside
`#if … && !defined(BYTES_PORTABLE)`); with the default traits off, the C target isn't linked at all (the dependency is
`.when(traits: ["HardwareCrypto"])`). Either way the condition is false, so **both portable builds compile the same
Swift for BytesCrypto**. Any difference between their times comes from the Bytes modules beneath it, such as the Base64
decoder PEM uses. For cryptography the build matrix therefore has two columns, hardware and Swift. No portable-no-c
crypto times are recorded.

On Linux the library builds in the same two ways. Arm64 Linux's baseline target (armv8-a) lacks the AES, CRC, and
DotProd instructions that arm64 macOS's `apple-m1` has, so the hardware build there needs `-Xswiftc -target-cpu -Xswiftc
apple-m1 -Xcc -mcpu=apple-m1`; the benchmarks that compare with CryptoKit, Security, and CommonCrypto are compiled only
where those exist.
<!-- src: Bytes/Package.swift (portableCSettings, portableSwiftSettings, BytesCrypto's dependencies); CBytesCrypto.h line 18; CryptoComparison/RESULTS.md phase 9 (portable only); LESSONS.md "Swift on Linux in Apple's `container` (2026-12-13)" (the armv8-a baseline); Bytes/Benchmarks/BytesBenchmarks/Crypto.swift (`#if canImport(CommonCrypto) && canImport(CryptoKit) && canImport(Security)`) -->

<!-- viz: co-builds -->
| Primitive | Hardware build (`HardwareCrypto`, arm64, not `Portable`) | Swift builds (portable, portable-no-c) | M1 Max, p50: optimized → portable |
|---|---|---|---|
| AES (counter mode, GCM's cipher) | `aese` + `aesmc` per round through `aesRound` (`bytes_aesmc(bytes_aese(…))`); twelve blocks in flight (`AES.counterModeBatches12`); `eor3` for the final XOR | Bitsliced: four blocks in eight 64-bit planes, the S-box as a Boolean circuit of 115 two-input gates as written (32 AND, 79 XOR, 4 XNOR: `AESBitsliced.substitute`; BearSSL's `aes_ct64`) | AES-128-CTR 1 MB: 88 µs → 4,334 µs |
| GHASH (AES-GCM's MAC) | `pmull`, three products a block (Karatsuba), eight blocks against H⁸…H¹, reduced by two more `pmull`s (`reduceInVectors`) | Carry-less products from integer multiplies (`FieldElement.multiplyByIntegerProducts`, BearSSL's `ghash_ctmul64`) | AES-128-GCM seal 1 MB: 177 µs → 5,710 µs |
| SHA-1, SHA-224, SHA-256 | `sha1c`/`p`/`m`/`h`/`su0`/`su1`, `sha256h`/`h2`/`su0`/`su1`: four rounds an instruction | Swift rounds on a sixteen-word circular schedule, five (SHA-1) or eight (SHA-256) written out at a time with the variables renamed (`compressPortably`) | SHA-256 1 MB: 476 µs → 3,131 µs |
| SHA-384, SHA-512 | `sha512h`/`h2`/`su0`/`su1`: two rounds an instruction, where `BYTES_HAS_SHA512_INSTRUCTIONS` is 1 (every Apple silicon Mac; iOS-family builds target `apple-a12` and take the Swift path) | Sixteen rounds at a time, written out (`SHA512Core.compressPortably`) | SHA-512 1 MB: 717 µs → 1,890 µs |
| ChaCha20, Poly1305 | Swift: `SIMD8<UInt32>` lanes, 64-bit limbs | the same Swift | seal 1 MB: 540 µs → 555 µs |
| P-256 field product | Swift, carries as LLVM's overflow intrinsics through `Builtin` (`P256Field.*`; C with clang's carry builtins until 2026-12-12) | the same Swift | none (until 2026-12-12, P-256 ECDH 49 µs → 55 µs against the C) |
| P-384, scalars mod n | Swift (`Residue`; P-256's order `P256Scalar` since 2026-12-21) | the same Swift | P-384 ECDH: 245 µs → 247 µs |
| RSA verification | Swift (`RSAModulus`) | the same Swift | RSA-2048 verify: 16 µs → 16 µs |
| Data Independent Timing | PSTATE.DIT set around private-key and nonce operations through Apple's `timingsafe_enable_if_supported()` and `timingsafe_restore_if_supported(_:)` (`bytes_timingsafe_enable`/`restore`, Darwin only) | a plain call | none |
<!-- /viz -->
<!-- src: code column: the `#if` branches of AES.encrypt and counterMode, AESGCM.seal/open, SHA1/SHA256/SHA512Core.compress, P256Field.*, withDataIndependentTiming. Times: CryptoComparison baselines `cmp-final-optimized` (optimized) and `cmp-portable-noasm`, `cmp-portable-noasm-aes2` (AES rows), `cmp-portable-noasm-sha` (SHA-256), M1 Max, p50, read with `Tools/bench-table CryptoComparison`; the portable rows are CryptoComparison/RESULTS.md "phase 9" -->

The rows where both builds run the same Swift (ChaCha20-Poly1305, P-384, RSA) agree within the drift between two runs;
the rows with instructions in one build and Swift in the other differ by 2.6× (SHA-512) to 49× (AES counter mode). The
portable builds' own techniques, and how they beat BoringSSL's portable C, are [§3.12](#312-the-portable-builds-bitsliced-aes-ghash-by-integer-products-renamed-rounds).
<!-- src: arithmetic on the table's rows: 1,890 ÷ 717 = 2.6, 4,334 ÷ 88 = 49 -->

**What the C shim holds, and why.** Swift has no public intrinsics for ARM's cryptography instructions, so
`CBytesCrypto.h` wraps each in a `static inline __attribute__((always_inline))` function, and Swift inlines the wrapper
as the instruction itself: `bytes_aese`, `bytes_aesmc` (the encryption pair), `bytes_aesd`, `bytes_aesimc` (the
decryption pair); `bytes_sha1c`, `bytes_sha1p`,
`bytes_sha1m`, `bytes_sha1h`, `bytes_sha1su0`, `bytes_sha1su1`; `bytes_sha256h`, `bytes_sha256h2`, `bytes_sha256su0`,
`bytes_sha256su1`; `bytes_sha512h`, `bytes_sha512h2`, `bytes_sha512su0`, `bytes_sha512su1`; `bytes_pmull_low`,
`bytes_pmull_high`; the byte reversals `bytes_rev32`, `bytes_rev32_words`, `bytes_rev64`, `bytes_rev64_words`, and
`bytes_ext8` (`ext` by eight bytes); `bytes_timingsafe_enable` and `bytes_timingsafe_restore`
(Apple's `timingsafe` calls, which Swift's `Darwin` module doesn't export); `bytes_dit_read` (`mrs`) and
`bytes_dit_write` (`msr`), the bare register, kept for reading the state in tests and `CryptoTiming`
(`DataIndependentTiming` composes them). Vector arguments are clang `ext_vector_type`s, which Swift imports as
`SIMD16<UInt8>`, `SIMD4<UInt32>`, and `SIMD2<UInt64>`, so no conversion sits between Swift's values and the
instruction. Everything else (key schedules, rounds, modes, padding) is Swift, and so are the compositions of the
wrappers: `aesRound` is `bytes_aesmc(bytes_aese(…))`, and GHASH's whole-block reversal `reverse16` (and its inverse
`unreverse16`) is `bytes_rev64` then `bytes_ext8`. Nothing wraps `eor3` here: LLVM selects it for a three-way `^` of
vectors where the target has the SHA-3 extension (`AES.finish`, `reduceInVectors`). The pattern, and the
`-Xcc -DBYTES_PORTABLE` flag a client building a portable Bytes needs, are
[OPTIMIZATION.md Part II §4](OPTIMIZATION.md#4-write-simd-by-hand-and-reach-instructions-swift-cannot-name) and
[§15](OPTIMIZATION.md#15-builds-and-traits-optimized-portable-and-no-c); the instructions themselves are
[CRYPTO-FOUNDATIONS.md §8](CRYPTO-FOUNDATIONS.md#8-the-hardware-armv8s-cryptography-instructions).
<!-- src: CBytesCrypto.h (every BYTES_CRYPTO_INLINE function; the typedefs bytes_crypto_u8x16, u32x4, u64x2); AES.swift `aesRound`, AESGCM.swift `reverse16`/`unreverse16`, AES.swift `AES.finish` and AESGCM.swift `reduceInVectors` (three-way `^`), DataIndependentTiming.swift (`bytes_dit_read`, `bytes_dit_write`) -->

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
<!-- src: Bytes/Sources/BytesCrypto/AES.swift, AES.encrypt, AES.encryptBlocks, AES.round, AES.lastRound (2026-11-29), abridged where marked -->

Reading the keys at constant indices is a round-2 change: indexing the stored `InlineArray` with a loop variable had
copied the whole key schedule to the stack around every round ([§3.2](#32-aes-gcm-stitching-aggregated-ghash-and-the-short-path)).
<!-- src: AES.encryptBlocks doc comment ("7 `ldp` and 7 `stp` a round, in the release object of 2026-11-28"); CryptoComparison/RESULTS.md "Round 2 in detail", step 1 -->


The assembly listings in this document are ARM64, in Apple's disassembly syntax: the destination register comes first,
then the sources, and a suffix on the mnemonic such as `.16b` or `.4s` says how a 128-bit vector register is divided
into lanes (sixteen bytes, four 32-bit words). Each line carries a comment saying what it does in that code, and the
first line of a listing says which function it is from and what its important registers hold. For a primer on reading
the syntax, see [FOUNDATIONS §3, "Reading ARM64 assembly"](FOUNDATIONS.md#3-reading-arm64-assembly). On the web version,
hovering over or tapping an instruction explains it.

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
<!-- src: listings/aes-ctr-batches12.txt, loop 1 at 0x1110–0x111c: the release object of BytesCrypto (Xcode 27.3, Swift 6.4.4), `Tools/loops BytesCrypto.o 'AES\.counterModeBatches12' --body` -->

The SHA-512 wrappers are declared even where the CPU lacks the instructions: the header defines
`BYTES_HAS_SHA512_INSTRUCTIONS` from `__ARM_FEATURE_SHA512` (which Swift's importer defines for arm64 macOS), and
without the feature it compiles the wrappers with a `target("sha3")` attribute so Swift can type-check them, then takes
its portable path because the constant folds to 0. Builds for iOS, tvOS, watchOS, and visionOS target a default CPU
without the feature (`apple-a12`), so SHA-512 runs in Swift there, though A13 and later devices have the instructions.
<!-- src: CBytesCrypto.h SHA-512 section; Writeups/Codecs-Crypto-Plan-2026-11-28.md review finding 1 (default CPU `apple-a12` lacks sha3/sha512) -->
No wrapper holds an algorithm. The last one that did, `bytes_p256_multiply` (P-256's Montgomery product with clang's
`__builtin_addcll`, which compiled to shorter carry chains than Swift's `UInt128` carries), became Swift on 2026-12-12:
the same carries written as LLVM's overflow intrinsics through `Builtin`
([§3.8](#38-p-256-a-field-in-c-a-comb-masked-selection-signed-windows)).
DIT goes through Apple's `timingsafe_enable_if_supported()` and `timingsafe_restore_if_supported(_:)`, as Apple's
"Writing ARM64 code for Apple platforms" recommends: the API checks the CPU, follows the write with a speculation
barrier, and nests per thread. It is set around private-key and nonce operations only; an enable and restore cost about
38 ns on the M1 Max (20 for the bare `msr` pair they replaced), and the symmetric ciphers run without it
([§4.3](#43-data-independent-timing)).
<!-- src: CBytesCrypto.h SHA-512 section and DIT section comment (the P-256 section it also had was removed 2026-12-12); P256Field.swift header comment; DataIndependentTiming.swift withDataIndependentTiming; CryptoComparison/RESULTS.md "Round 2 in detail", step 4 ("An enable/restore pair costs 37.7 ns, against 20.2 ns", M1 Max) -->

**Swift's `Builtin` module is not a replacement yet.** A module built with the `BuiltinModule` feature can reach
`aese`, `aesmc`, `sha256h`, and `pmull` (`pmull64` is one `pmull.1q`), but not overloaded intrinsics such as `tbl1`.
Because the shims are already `always_inline`, moving the four that work would change which module holds them and leave
the machine code as it is. And `sha512h` and `eor3` as builtins crash `swift-frontend` ("Cannot select") when Bytes builds for iOS,
tvOS, watchOS, or visionOS, whose default CPU (`apple-a12`) lacks the SHA-3 and SHA-512 extensions, even behind a
constant-false guard. The plan keeps the C for those and converts the rest last, if at all.
<!-- src: LESSONS.md "Swift's `Builtin` reaches `aese`, `aesmc`, `sha256h`, and `pmull`"; Writeups/Codecs-Crypto-Plan-2026-11-28.md review finding 1 and decision 12; CryptoComparison/RESULTS.md "Method" ("The C shims stay") -->

### 1.4 How to run each build

From `Bytes/`:

```sh
swift test                                                        # optimized
swift test --traits Portable --scratch-path .build-portable       # the C modules' portable fallbacks
swift test --disable-default-traits --scratch-path .build-portable-no-c   # no C at all
./bench optimized|portable|portable-no-c [benchmark arguments…]  # each build in its own build directory
```

The comparison with other libraries has its own driver, `CryptoComparison/bench`, which takes the same build names and
a reference: `--reference asm` (BoringSSL with its assembly, the default) or `--reference noasm` (BoringSSL's portable C,
the fair competitor for a portable build). CryptoKit, Security, and CommonCrypto always run as the system ships them.
A client package that builds a portable Bytes passes `-Xcc -DBYTES_PORTABLE` to its own Swift targets too
([OPTIMIZATION.md §15](OPTIMIZATION.md#15-builds-and-traits-optimized-portable-and-no-c)).
<!-- src: AGENTS.md Tests ("BytesCrypto changes run the portable builds' suites too"); Bytes/bench usage; CryptoComparison/bench usage; CryptoComparison/MATRIX.md last paragraph -->

## 2. The APIs, one primitive at a time

This section shows every public API: what it is, a real use, the code it replaces, and why the Bytes form is faster or
safer, with the measured number. Each subsection ends with a **reference table** naming every public declaration, so
nothing public is missing; the prose stays on the calls that matter. The techniques behind the numbers are
[§3](#3-techniques-primitive-by-primitive); what each primitive promises is
[CRYPTO-FOUNDATIONS.md](CRYPTO-FOUNDATIONS.md#1-what-each-primitive-is-for).

Two machines appear, never in one table: the **M1 Max** runs of `CryptoComparison` through 2026-11-29 (BytesCrypto
against CryptoKit, Security, CommonCrypto, BoringSSL with its assembly, and swift-crypto 5.2.0 on BoringSSL; its 2026-12-05
pass is **M3 Ultra**), and the **M3 Ultra** baseline
`m3-final` of BytesCompression's `CompressionBenchmarks`. A comparison row is **core** when keys are made outside the
timed call and the caller's buffers are used (Bytes and BoringSSL, where its API allows), and **API** when a library is
called through its natural one-shot form, allocating results where it allocates (CryptoKit, swift-crypto, Security).
The **ratio** is Bytes' time divided by the best other library's: below 1 is a win.
<!-- src: CryptoComparison/RESULTS.md header (M1 Max, macOS 27.2, Xcode 27.3); CryptoComparison/MATRIX.md ("core", "API"); Bytes/Benchmarks/RESULTS.md "2026-11-20, after the day's changes (baseline `m3-final`)" (M3 Ultra) -->

The examples below were compiled with Swift 6.4.4 and run against the replacement code on the same inputs: the
ciphertexts, tags, digests, keys, shared secrets, and the TLS record match byte for byte; signatures and HPKE messages
made by one side verify or open on the other.
<!-- src: co-a's probe, ~/Scratch/crypto-docs.noindex/probes/co-a/ (examples.swift, apple.swift, main.swift, run by check.sh --run; Apple Swift 6.4.4, swiftlang-6.4.4.3.6, against the package's already-built Debug products, no package build): every check printed "ok" -->

### 2.1 AEADs: `AESGCM` and `ChaCha20Poly1305`

**What it is.** An AEAD encrypts a message and returns a tag over the ciphertext and some associated data; opening
checks the tag and decrypts ([CRYPTO-FOUNDATIONS.md §4.7](CRYPTO-FOUNDATIONS.md#47-the-aead-interface-as-a-contract)).
`AESGCM` takes a 16-, 24-, or 32-byte key; `ChaCha20Poly1305` a 32-byte key. Both take a 12-byte nonce, return a
16-byte tag, and work in place. A message is at most `maximumMessageByteCount` bytes: 2³⁶ − 32 for AES-GCM (SP 800-38D's
limit), (2³² − 1) × 64 for ChaCha20-Poly1305 (RFC 8439's 32-bit block counter).
<!-- src: AESGCM.swift (AESGCM doc comment, maximumMessageByteCount, init(key:)); ChaCha20Poly1305.swift (doc comment, maximumMessageByteCount, init(key:)) -->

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

`ChaCha20Poly1305` has the same three calls. Code that chooses a cipher at run time (a TLS suite, an HPKE context) goes
through the internal `KeyedAEAD`, a struct of two optionals (exactly one set, one per cipher) whose `mutating` methods are
`@inline(__always)`, so the choice is a branch where a protocol existential would dispatch per call. The two optionals and `mutating` are for where the cipher
lives. A record protection holds its cipher in mutable storage, and a non-mutating call on an enum's payload there copied
the whole 560-byte enum out of the storage, then the payload into another copy, and the call took a third: three `memcpy`s
of 560 bytes a record. Optional chaining from `inout self` reaches the payload in place; one copy is left, the one any
large value takes from mutable memory into a non-mutating call (`AESGCM.seal`'s own). The `AEAD` protocol itself is
`package`, for the tests and the record layer.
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

On the M1 Max, against every library, one message at a time (the round-2 run, after the short paths' changes):

| AES-128-GCM seal (M1 Max, round 2, p50) | Bytes | BoringSSL | swift-crypto | CryptoKit | Ratio |
|---|---:|---:|---:|---:|---:|
| 64 B | 82 ns | 62 ns | 1.13 µs | 2.20 µs | 1.32 |
| 1,350 B | 354 ns | 259 ns | 1.36 µs | 2.42 µs | 1.37 |
| 16 KB | 2.77 µs | 2.38 µs | 3.91 µs | 4.62 µs | 1.16 |
| 1 MB | 176 µs | 150 µs | 189 µs | 169 µs | 1.17 |
| mallocs a message | 0 | 0 | 7–8 | 26–27 | |

<!-- src: CryptoComparison baseline `cmp-round2-optimized` (M1 Max, p50), `Tools/bench-table CryptoComparison --pivot Bytes --metric 'Time \(wall clock\)'`: rows "AES-128-GCM seal 64 B / 1,350 B / 16 KB / 1 MB"; mallocs: the same baseline's "Allocations: AES-128-GCM seal …" rows (swift-crypto 7 at 0 B, 8 otherwise; CryptoKit 26 at 0 B, 27 otherwise); bench-table prints 3–4 significant digits, rounded here to three -->

| ChaCha20-Poly1305 seal (M1 Max, `cmp-round2-chacha`, p50) | Bytes | BoringSSL | swift-crypto | CryptoKit | Ratio |
|---|---:|---:|---:|---:|---:|
| 0 B | 157 ns | 209 ns | 1.44 µs | 2.13 µs | 0.75 |
| 64 B | 305 ns | 258 ns | 1.57 µs | 2.47 µs | 1.18 |
| 1,350 B | 1.36 µs | 1.03 µs | 2.41 µs | 4.50 µs | 1.31 |
| 16 KB | 8.59 µs | 10 µs | 12 µs | 28 µs | 0.86 |
<!-- src: CryptoComparison baseline `cmp-round2-chacha` (M1 Max, p50, after Poly1305's carry change), `Tools/bench-table CryptoComparison --pivot Bytes --metric 'Time \(wall clock\)'`: rows "ChaCha20-Poly1305 seal 0 B / 64 B / 1,350 B / 16 KB"; that run has no 1 MB or allocation rows -->

That ChaCha20-Poly1305 run has no 1 MB row; in the final run Bytes sealed 1 MB in 540 µs against BoringSSL's 656
(0.82), and every ChaCha20-Poly1305 seal made the same allocations as AES-GCM's (Bytes and BoringSSL 0, swift-crypto
7–8, CryptoKit 26–27).
<!-- src: CryptoComparison baseline `cmp-final-optimized` (M1 Max, p50): rows "ChaCha20-Poly1305 seal 1 MB" and "Allocations: ChaCha20-Poly1305 seal …" -->

CryptoKit and swift-crypto pay 1–2 µs and 7 to 27 allocations a message; BoringSSL, called in place like Bytes, pays
neither, and is still ahead of Bytes on AES-GCM seal at every size (1.16–1.46, `cmp-round2-optimized`). Opening AES-GCM
is level or close: 64 bytes in 71 ns against 65 (1.09), 1,350 bytes in 287 ns against 288 (1.00), and 1 MB in 158 µs
against 173 (0.91). Round 2 roughly halved the short AES-GCM rows (64-byte seal 154 → 82 ns, from 2.48 to 1.32 times
BoringSSL's time) by reading the round keys and GHASH powers at constant indices
([§3.2](#32-aes-gcm-stitching-aggregated-ghash-and-the-short-path)). What is left of seal's short-message gap has no
cause found yet ([§8](#8-measuring-and-the-results)); on the M3 Ultra, after the tail's stores and counters changed, open
is level with BoringSSL from 64 B to 1,373 B (1.00–1.05) and seal is 1.18–1.34 ([§8.6](#86-results-on-the-m3-ultra)).
<!-- src: `cmp-round2-optimized` (M1 Max, p50): rows "AES-128-GCM seal 0 B … 1,373 B" (ratios 1.32–1.46; 16 KB 1.16), "AES-128-GCM open 64 B" (71, 65), "AES-128-GCM open 1 MB" (158, 173); CryptoComparison/RESULTS.md "2026-11-29: round 2" (open 1,350 B 287 against 288; the final run's 154 ns; "What's left": seal's fixed cost "not yet found") -->

ChaCha20-Poly1305 changed twice in round 2. Inlining Poly1305's calls took about 7% off the 64-byte seal
([§3.4](#34-poly1305-limbs-and-stitching-with-chacha20)). Then the round's code review found a constant-time defect: the
release object branched on carries of the Poly1305 accumulator (`adds` then `b.lo`), which depends on the secret key r,
in the whole-block loop since before the round and in three more places the inlining had added. Every carry is now the
top word of a 128-bit sum, and `Tools/calls --branches` on `seal` and `open` shows each remaining conditional branch
testing a length or an offset. The fix cost the empty seal 20 ns (378 → 448 cycles in CryptoTiming: the carry chains run
serially where the core had predicted the branches), and it is still ahead of BoringSSL; the 64- and 1,350-byte rows got
faster. After it, BoringSSL is ahead on seal from 16 B to 1,373 B (1.18–1.32) and on open at 16 and 64 B (1.20 and 1.23);
open at 1,350 B is level (1.01).
<!-- src: CryptoComparison/RESULTS.md "2026-11-29: round 2", paragraph "Poly1305's carries without branches" and "What's left"; baseline `cmp-round2-chacha` (M1 Max, p50): rows "ChaCha20-Poly1305 seal 16 B … 1,373 B" (1.26, 1.18, 1.31, 1.32), "open 16 B / 64 B / 1,350 B" (1.20, 1.23, 1.01); CryptoComparison/RESULTS.md "Round 2 in detail" (chacha-seal-64 980 → 912 cycles; step 3, −7%) -->

<!-- viz: co-seal-compare -->
**Panel A, M3 Ultra (`m3-final`, p50): 1 MB sealed as messages of one size, µs.**

| Messages | Bytes | CryptoKit |
|---|---:|---:|
| AES-128-GCM, 1 MB × 1 | 116 | 109 |
| AES-128-GCM, 16 KB × 64 | 126 | 151 |
| AES-128-GCM, 1 KB × 1,024 | 237 | 956 |
| AES-128-GCM, 64 B × 16,384 | 3,838 | 12,517 |
| ChaCha20-Poly1305, 1 MB × 1 | 443 | 1,241 |

**Panel B, M1 Max, p50: one message, the two tables above (AES-128-GCM from `cmp-round2-optimized`, ChaCha20-Poly1305
from `cmp-round2-chacha`), and AES-GCM's mallocs a message: Bytes 0, BoringSSL 0, swift-crypto 7–8, CryptoKit 26–27.** The figure adds the code each side writes, with the lines that
allocate or copy marked.
<!-- /viz -->

**Reference**

| Declaration | Kind | What it is |
|---|---|---|
| `AESGCM` | struct, `Sendable` | AES-GCM with 128-, 192-, or 256-bit keys, 12-byte nonces, 16-byte tags |
| `AESGCM.maximumMessageByteCount` | static var | 2³⁶ − 32 bytes (`Int.max` on 32-bit platforms) |
| `AESGCM.init(key:)` | initializer | the key schedule, H, and (hardware build) its powers; precondition: 16, 24, or 32 bytes |
| `AESGCM.seal(_:nonce:authenticating:)` | method | encrypts in place, returns `InlineArray<16, UInt8>`; precondition: a 12-byte nonce |
| `AESGCM.open(_:nonce:authenticating:tag:)` | method, `throws(BytesError)` | checks and decrypts in place; `.mismatch` for a forgery, `.invalidValue` for a tag not 16 bytes or a message too long |
| `AESGCM.seal(_:nonce:authenticating:lanes:)` | method | the same ciphertext and tag, split across up to `lanes` cores ([§2.11](#211-multi-core-entry-points)) |
| `AESGCM.open(_:nonce:authenticating:tag:lanes:)` | method, `throws(BytesError)` | the same check, split across cores |
| `ChaCha20Poly1305` | struct, `Sendable` | ChaCha20-Poly1305 (RFC 8439) with a 32-byte key |
| `ChaCha20Poly1305.maximumMessageByteCount` | static var | (2³² − 1) × 64 bytes |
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

Its documentation doesn't say what happens when the 64-bit counter wraps; the repository checked it (no carry into the
first eight bytes), and Bytes' 64-bit layout matches it byte for byte at the wrap. CryptoKit has no counter mode.
<!-- src: AES.Counter.Layout.bigEndian64 comment ("checked: a counter at 2⁶⁴ − 1 goes to 0 with the first half unchanged"); co-a's probe (the wrapping IV) -->

**Why it's faster.** Counter mode's blocks are independent, so Bytes keeps twelve of them in flight through the AES
units ([§3.1](#31-aes-counter-mode-twelve-chains-in-flight)), and what is left after the twelve- and eight-block
batches goes through one pass of 1, 2, 4, or 8 blocks (`counterModeTail`). At 1 MB, CommonCrypto's assembly stays ahead:

| AES-CTR 1 MB (M1 Max, final run, p50) | Bytes | CommonCrypto | BoringSSL | swift-crypto | Ratio |
|---|---:|---:|---:|---:|---:|
| AES-128 | 88 µs | 78 µs | 87 µs | 126 µs | 1.13 |
| AES-256 | 129 µs | 107 µs | 124 µs | 161 µs | 1.21 |
<!-- src: CryptoComparison baseline `cmp-final-optimized` (M1 Max, p50): rows "AES-128-CTR 1 MB", "AES-256-CTR 1 MB" (round 2 moved them within run-to-run drift: 90 and 135 µs) -->

That gap is 4.4 cycles a block against CommonCrypto's 3.8 ([§9](#9-what-swift-cannot-reach-yet)). At 1 KB, where the
fixed cost of a call counts, the one-pass tail brought Bytes level with BoringSSL in round 2, and CommonCrypto pays for
its cryptor per call:

| AES-CTR 1 KB (M1 Max, round 2, p50) | Bytes | CommonCrypto | BoringSSL | swift-crypto | Ratio |
|---|---:|---:|---:|---:|---:|
| AES-128 | 99 ns | 284 ns | 99 ns | 313 ns | 1.00 |
| AES-256 | 139 ns | 367 ns | 135 ns | 353 ns | 1.03 |
| mallocs, AES-128 | 0 | 2 | 0 | 2 | |
<!-- src: CryptoComparison baseline `cmp-round2-optimized` (M1 Max, p50): rows "AES-128-CTR 1 KB", "AES-256-CTR 1 KB", "Allocations: AES-128-CTR 1 KB"; CryptoComparison/RESULTS.md "the final run" Behind table (4.4 cycles a block against 3.8) and "2026-11-29: round 2" (AES-128-CTR 1 KB 252 → 99 ns) -->

Before round 2, the 1 KB row took 252 ns (2.60 times BoringSSL's): its last blocks went through the one-block cipher one
at a time. CryptoTiming counts the change at 2,801 → 1,827 instructions and 786 → 299 cycles for 1 KiB.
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
| `BLAKE2s` | struct | RFC 7693, 64-byte blocks, 32-byte digest by default; `init(key:digestByteCount:salt:personalization:)` for a keyed hash of 1 to 32 bytes; the same four members |
| `BLAKE2sp` | struct | BLAKE2s's eight-leaf tree (RAR5's file hash), whole 512-byte stripes compressed four leaves at a time, one per vector lane; the same initializers and members |
| `blockByteCount`, `digestByteCount`, `init()` on each | static vars, initializer | the protocol's requirements |
| `HMAC<H: HashFunction>` | struct, `Sendable` | a keyed MAC; keys longer than a block are hashed first (RFC 2104) |
| `HMAC.init(key:)` | initializer | the two padded states, the padded key cleared |
| `HMAC.update(_:)` | method | more message |
| `HMAC.finalize(into:)` | method | the MAC into the start of a span (`H.digestByteCount` bytes) |
| `HMAC.finalize()` | method | the MAC as `[UInt8]` (allocates) |
| `HMAC.authenticationCode(for:key:into:)` | static method | one message's MAC |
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

**Why it's faster.** PBKDF2's iterations each copy the keyed HMAC (two compressions a block) instead of keying it again,
and HKDF's expander keys once for every label:

| Row (M1 Max, p50) | Bytes | BoringSSL | CommonCrypto | swift-crypto | CryptoKit | Ratio |
|---|---:|---:|---:|---:|---:|---:|
| HKDF-SHA256, 32 B | 259 ns | 399 ns | | 2,142 ns | 3,748 ns | 0.65 |
| PBKDF2-HMAC-SHA1 ×1,000, 20 B | 69 µs | 94 µs | 190 µs | 96 µs | | 0.73 |
| PBKDF2-HMAC-SHA1 ×1,000, 66 B | 281 µs | 370 µs | 756 µs | 372 µs | | 0.76 |
| scrypt N = 2¹⁴, r = 8, p = 1 | 24 ms | 31 ms | | 31 ms | | 0.77 |
| mallocs, HKDF | 0 | 0 | | 12 | 22 | |
<!-- src: CryptoComparison baseline `cmp-final-optimized` (M1 Max, p50): rows "HKDF-SHA-256 32 B", "PBKDF2-HMAC-SHA-1 x1000 20 B", "… 66 B", "scrypt N=2^14 r=8 p=1" (bench-table prints 24000 and 31000 µs), "Allocations: HKDF-SHA-256 32 B" -->

On the M3 Ultra, PBKDF2-HMAC-SHA1 with 1,000 iterations for a 34-byte key (two blocks) ran 1.43 M instructions against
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
| `PBKDF2.Chain.init(password:salt:blockIndex:)`, `iterate(_:)`, `value(into:)`, `iterationCount`, `wipe()` | initializer, methods, property | the chain after its first iteration; more iterations; the value so far; clears the keyed HMAC and the running values |
| `Scrypt` | enum | RFC 7914's scrypt |
| `Scrypt.scratchByteCount(cost:blockSize:parallelism:lanes:)` | static method, `throws(BytesError)` | the scratch the allocation-free form needs; rejects what RFC 7914 rejects |
| `Scrypt.deriveKey(password:salt:cost:blockSize:parallelism:lanes:scratch:into:)` | static method, `throws(BytesError)` | in the caller's scratch; `.insufficientCapacity` if it's too small |
| `Scrypt.deriveKey(password:salt:cost:blockSize:parallelism:lanes:into:)` | static method, `throws(BytesError)` | allocates one scratch buffer, cleared before it's freed |

### 2.5 Elliptic curves: `P256` and `P384`

**What it is.** `P256` and `P384` hold the NIST curves' keys and ECDSA signatures, with ECDSA verification and signing
and ECDH ([CRYPTO-FOUNDATIONS.md §6](CRYPTO-FOUNDATIONS.md#6-elliptic-curves)). One private-key type serves both ECDSA and
ECDH, where CryptoKit has `P256.Signing` and `P256.KeyAgreement`: formats such as Apple Encrypted Archives use one key
for both. Keys read and write the raw, X9.63, compressed, DER (SEC 1, PKCS #8, SubjectPublicKeyInfo), and PEM forms, so
they convert to and from CryptoKit's. Signing uses RFC 6979's nonces, hedged with 32 random bytes by default; signing,
key generation, and ECDH are constant time in the key and the nonce, and verification, which handles only public values,
is not.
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

The fixed-size forms, `x963Bytes`, `compressedBytes`, and `rawBytes`, return `InlineArray`s, and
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
all constant time ([§3.8](#38-p-256-a-field-in-c-a-comb-masked-selection-signed-windows)); P-384 is the same Swift on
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

P-256's remaining gap is the field product, C against BoringSSL's assembly; the history (P-256 was 5.2× behind BoringSSL
on signing before the comb) is [§3.8](#38-p-256-a-field-in-c-a-comb-masked-selection-signed-windows).
<!-- src: CryptoComparison/RESULTS.md "the starting point" (P-256 sign 5.2) and "the final run" ("the field product: assembly against C") -->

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
| `compressedRepresentation`, `compressedBytes` | properties | `[UInt8]`; `InlineArray<33, UInt8>` (`<49, …>`) |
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
and parsing and verifying together, the common case, is within 7 to 12% of BoringSSL:

| Row (M1 Max, p50) | Bytes | BoringSSL | swift-crypto | Security | Ratio |
|---|---:|---:|---:|---:|---:|
| RSA-2048 public key parse | 0.124 µs | 0.301 µs | 2.37 µs | 6.84 µs | 0.41 |
| RSA-2048 parse and verify (PKCS #1 v1.5, SHA-256) | 16 µs | 15 µs | 17 µs | 28 µs | 1.07 |
| RSA-2048 verify with a key made earlier | 16 µs | 12 µs | 13 µs | 180 µs | 1.33 |
| RSA-2048 verify PSS with a key made earlier | 17 µs | 13 µs | 13 µs | 188 µs | 1.31 |
| mallocs, parse and verify | 0 | 27 | 48 | 26 | |
<!-- src: CryptoComparison baseline `cmp-final-optimized` (M1 Max, p50): rows "RSA-2048 public key parse", "RSA-2048 parse and verify PKCS #1 v1.5 SHA-256", "RSA-2048 verify PKCS #1 v1.5 SHA-256", "RSA-2048 verify PSS SHA-256", "Allocations: RSA-2048 parse and verify …" -->

Security's verify-only rows use a key from `SecKeyCopyPublicKey` of a key `SecKeyCreateRandomKey` made; its
parse-and-verify row makes the key from DER, and that path verifies in a fraction of the time. Verification alone is
BoringSSL's assembly Montgomery products against Swift's ([§3.11](#311-rsa-verification)); 3,072- and 4,096-bit keys
are 1.10 and 1.12 behind with parsing, 1.27 and 1.31 without.
<!-- src: CryptoComparison/Sources/Contestants/PublicKeys.swift (RSAContest init: securityKey = SecKeyCopyPublicKey(SecKeyCreateRandomKey(…)); the parseAndVerify case uses SecKeyCreateWithData); `cmp-final-optimized` rows "RSA-3072/4096 parse and verify" (1.10, 1.12) and "verify PKCS #1 v1.5" (1.27, 1.31) -->

**Reference**

| Declaration | Kind | What it is |
|---|---|---|
| `RSA` | enum | namespace |
| `RSA.DigestAlgorithm` | enum, `Sendable`, `Hashable`, `CaseIterable` | `.sha1`, `.sha224`, `.sha256`, `.sha384`, `.sha512` |
| `DigestAlgorithm.digestByteCount` | property | 20, 28, 32, 48, 64 |
| `DigestAlgorithm.init?(signatureAlgorithm:)` | initializer | from an X.509 `sha…WithRSAEncryption` identifier |
| `RSA.PublicKey` | struct, `Sendable`, `Equatable` | (n, e); an `id-RSASSA-PSS` key isn't equal to the same n and e as `rsaEncryption` |
| `minimumModulusBitCount`, `maximumModulusBitCount` | static vars | 1,024 and 4,096 |
| `publicExponent`, `modulusBitCount`, `modulusByteCount` | properties | e; n's bits; a signature's bytes |
| `init(modulus:publicExponent:)` | initializer, `throws(BytesError)` | big-endian magnitudes |
| `init(derRepresentation:)` | initializer, `throws(BytesError)` | SubjectPublicKeyInfo (`rsaEncryption` or `id-RSASSA-PSS`) or PKCS #1 |
| `init(pemRepresentation:)` | initializer, `throws(BytesError)` | "PUBLIC KEY" or "RSA PUBLIC KEY" |
| `init(certificate:)` | initializer, `throws(BytesError)` | a certificate's RSA key |
| `modulusBytes`, `pkcs1DERRepresentation`, `derRepresentation`, `pemRepresentation` | properties | n big-endian; PKCS #1 DER; SubjectPublicKeyInfo DER; PEM |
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
`encapsulatedKey` makes a new array on each read. `exportSecret(context:into:)` derives a secret from the context, and
`HPKE.deriveKey(from:)` is DHKEM's deterministic key derivation.
<!-- src: HPKE.swift (header "Nothing allocates after the private key is parsed"; Sender.encapsulatedKey; exportSecret; deriveKey(from:)) -->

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

On the M3 Ultra (`m3-final`), opening took 53 µs against CryptoKit's 97.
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
| `Recipient.exportSecret(context:into:)` | method, `throws(BytesError)` | Context.Export |
| `HPKE.Sender` | struct, `~Copyable`, `Sendable` | the sending context, with a random ephemeral key |
| `Sender.aead` | let | the AEAD |
| `Sender.encapsulatedKey` | property | enc, a new `[UInt8]` each read |
| `Sender.init(recipientKey:aead:info:)` | initializer | SetupBaseS |
| `Sender.seal(_:authenticating:)` (`inout MutableRawSpan`) | mutating method | the next message in place, returns the tag |
| `Sender.seal(_:authenticating:)` (`RawSpan`) | mutating method | ciphertext ‖ tag as a new `[UInt8]` |
| `Sender.exportSecret(context:into:)` | method, `throws(BytesError)` | Context.Export |

### 2.8 TLS 1.3

**What it is.** TLS 1.3's key schedule and record layer (RFC 8446), replayed byte for byte against RFC 8448's traces by
the tests. The handshake itself (building and parsing its messages, the key exchange, certificates) is the
application's: it hands the key schedule the shared secret and the transcript hashes at each point
([CRYPTO-FOUNDATIONS.md §7.6](CRYPTO-FOUNDATIONS.md#76-tls-13-the-key-schedule-and-the-record-layer)).
`TLSRecordProtection` seals and opens one record at a time; `TLSRecordSealer` and `TLSRecordOpener` are pipeline stages
(`ResettableByteTransform`s) that frame a byte stream into records, update keys before the suite's record limit, and
handle alerts and KeyUpdates ([OPTIMIZATION.md §10](OPTIMIZATION.md#10-pipelines-bytetransform-pipeline-and-why-composition-costs-nothing)).
<!-- src: TLS.swift header; TLSRecord.swift header and declarations -->

**Using it.**

```swift
var schedule = TLSKeySchedule(suite: .aes128GCMSHA256)                     // no PSK
schedule.addSharedSecret(ecdheSharedSecret.span.bytes)                     // after ServerHello
let clientHandshake = schedule.secret("c hs traffic", transcriptHash: helloHash.span.bytes)
schedule.finishHandshakeSecrets()                                          // to the master secret
let clientApplication = schedule.secret("c ap traffic", transcriptHash: serverFinishedHash.span.bytes)

var protection = TLSRecordProtection(secret: clientApplication)
let size = try protection.seal(content.span.bytes, type: .applicationData, into: &record)   // throws(TLSAlert)
```
<!-- src: TLS.swift TLSKeySchedule doc comment; TLSRecordProtection.seal; co-a's probe (examples.swift bytesTLSRecord: the record equals the hand-written CryptoKit record below) -->

The record's buffer needs room for the 5-byte header, the content, its type byte, any padding, and the 16-byte tag.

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

That is one record. The key and IV are expanded again per call here (cache them per direction), and the opener, padding,
KeyUpdate, the record limit, and alerts are still to write. The other route is Network.framework, which runs the whole
connection, handshake included.

**Why it's faster.** Each record is sealed in place with the keys expanded once per traffic secret, the HMAC keyed once
for both, and the sealer can seal full records on several cores, each straight into its place in the output
([§6.6](#66-tls-records-and-scrypt)). Sealing 4 MB of records on the M3 Ultra:

| TLS seal, 4 MiB per call (M3 Ultra, `m3-final`, p50) | 1 lane | 4 lanes | 8 lanes |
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
| `TLSCipherSuite.keyByteCount`, `hashByteCount` | properties | 16 or 32; 32 or 48 |
| `TLSCipherSuite.recordLimit` | property | records per key: 23,726,566 (⌊2^24.5⌋) for AES-GCM, `UInt64.max` for ChaCha20-Poly1305 |
| `TLSContentType` | enum, `UInt8`, `Sendable` | `.changeCipherSpec` (20), `.alert` (21), `.handshake` (22), `.applicationData` (23) |
| `TLSAlert` | enum, `UInt8`, `Error`, `Sendable` | RFC 8446's 27 alerts, `.closeNotify` (0) to `.noApplicationProtocol` (120) |
| `TLSAlert.isFatal` | property | all but `.closeNotify` and `.userCanceled` |
| `TLSSecret` | struct, `Sendable` | a secret as long as the suite's hash |
| `TLSSecret.suite`, `bytes` | properties | its suite; its bytes |
| `TLSSecret.init(_:suite:)` | initializer | precondition: the hash's length |
| `TLSSecret.expandLabel(_:context:into:)` | method | HKDF-Expand-Label |
| `TLSSecret.derive(_:transcriptHash:)` | method | Derive-Secret |
| `TLSSecret.updated`, `finishedKey` | properties | the KeyUpdate's next secret; a Finished message's key |
| `TLSSecret.verifyData(transcriptHash:)` | method | a Finished message's `verify_data` |
| `TLSTrafficKeys` | struct, `Sendable` | one direction's AEAD key and IV |
| `TLSTrafficKeys.suite`, `key`, `iv`, `keyBytes` | properties | `key` is `InlineArray<32, UInt8>`, `keyBytes` its used part, `iv` 12 bytes |
| `TLSTrafficKeys.init(secret:)` | initializer | key and IV from one expander |
| `TLSTrafficKeys.init(trafficSecret:)` | initializer | a 32-byte ChaCha20-Poly1305 traffic secret given as bytes |
| `TLSKeySchedule` | struct, `Sendable` | early, handshake, then master secret |
| `TLSKeySchedule.current`, `suite` | properties | the stage's secret (`private(set)`); its suite |
| `TLSKeySchedule.init(suite:preSharedKey:)` | initializer | the early secret |
| `TLSKeySchedule.secret(_:transcriptHash:)` | method | Derive-Secret from the current stage |
| `TLSKeySchedule.addSharedSecret(_:)` | mutating method | to the handshake secret |
| `TLSKeySchedule.finishHandshakeSecrets()` | mutating method | to the master secret |
| `TLSKeySchedule.applicationKeys(sharedSecret:suite:)` | static method | both directions' keys with empty transcripts, for tests and benchmarks |
| `TLSTranscript` | struct, `Sendable` | the running handshake hash |
| `TLSTranscript.suite`, `init(suite:)`, `add(_:)`, `hash` | members | its suite; a new one; a message added; the hash so far |
| `TLSRecordProtection` | struct, `Sendable` | one direction's AEAD, IV, and sequence |
| `TLSRecordProtection.suite`, `sequence`, `secret` | properties | its suite; the next sequence number; the traffic secret if known |
| `TLSRecordProtection.init(keys:)`, `init(secret:recordLimit:)` | initializers | without or with the secret (only the latter can update) |
| `TLSRecordProtection.needsKeyUpdate` | property | one record left before the limit |
| `TLSRecordProtection.update()` | mutating method | the next traffic secret's keys |
| `TLSRecordProtection.seal(_:type:padding:into:)` | mutating method, `throws(TLSAlert)` | one record; returns its size |
| `TLSRecordProtection.open(header:body:into:)` | mutating method, `throws(TLSAlert)` | one record; returns its type and length |
| `TLSRecordSealer` | struct, `~Copyable`, `ResettableByteTransform` | application data to records |
| `TLSRecordSealer.padding`, `sealingLanes`, `alert` | properties | zeros per record; cores for full records; the last failure's alert |
| `TLSRecordSealer.init(keys:)`, `init(secret:recordLimit:)` | initializers | without or with automatic key updates |
| `TLSRecordSealer.recordProtection` | property | the suite and sequence |
| `TLSRecordSealer.updateKeys(requestingPeerUpdate:)` | mutating method, `throws(TLSAlert)` | a KeyUpdate now |
| `TLSRecordSealer.send(_:)` | mutating method | an alert record |
| `TLSRecordSealer.Failure`, `reset()`, `transform(_:into:flush:)` | typealias, methods | the stage's conformance (`BytesError`) |
| `TLSRecordOpener` | struct, `~Copyable`, `ResettableByteTransform` | records to application data |
| `TLSRecordOpener.alert`, `receivedAlert`, `peerRequestedKeyUpdate`, `isClosed` | properties | the failure's alert; whether the peer sent it; a pending KeyUpdate request; close_notify seen |
| `TLSRecordOpener.allowsChangeCipherSpec` | property | drop TLS 1.3's tolerated change_cipher_spec records |
| `TLSRecordOpener.init(keys:)`, `init(secret:)` | initializers | without or with following KeyUpdates |
| `TLSRecordOpener.recordProtection` | property | the suite and sequence |
| `TLSRecordOpener.takePeerKeyUpdateRequest()` | mutating method | reads and clears the request |
| `TLSRecordOpener.maximumUnitByteCount`, `minimumOutputCapacity` | static vars | 16,645 and 16,624 bytes: a whole record, and its body |
| `TLSRecordOpener.Failure`, `reset()`, `reset(sequence:)`, `transform(_:into:flush:)` | typealias, methods | the stage's conformance; a sequence set for a replay |
<!-- src: TLS.swift and TLSRecord.swift public declarations; 16,645 = 5 + 2¹⁴ + 256 and 16,624 = 2¹⁴ + 256 − 16 (TLSRecord.headerSize, maximumEncrypted, tagSize) -->

### 2.9 Encodings and certificates

**What it is.** `X509Certificate` parses one certificate (RFC 5280) in place: every field is a view of the DER it came
from, found in one pass that allocates nothing, under strict DER rules (shortest lengths and integers, no trailing bytes
anywhere, RFC 5280's time forms, no duplicate extension). It is `~Escapable`, borrowing the DER, so a stored certificate
is stored as its bytes and parsed again. `isSigned(by:)` checks one signature with the issuer's key: RSA PKCS #1 v1.5,
RSASSA-PSS with SHA-256, -384, or -512, or ECDSA with P-256 or P-384. It does not validate a chain: names, validity,
constraints, and trust are the caller's ([CRYPTO-FOUNDATIONS.md §7.5](CRYPTO-FOUNDATIONS.md#75-der-pem-and-x509)). The
DER reader, object identifiers, times, and PEM are public too, for formats that carry their own DER.
<!-- src: X509Certificate.swift (doc comment, isSigned(by:) doc comment); ASN1DER.swift; DER.swift -->

**Using it.**

```swift
for der in try X509Certificate.decodePEM(pemText) {                  // [[UInt8]]: each block's DER
    let certificate = try X509Certificate(derEncoded: der.span.bytes) // a view of `der`
    print(certificate.subject.commonName ?? "?", certificate.notAfter)
    if certificate.isSelfIssued, certificate.isSigned(by: certificate) { … }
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

On the M3 Ultra (`m3-final`), parsing G3 took 8,135 instructions and 0.371 µs against Security's 36,000 and 1.56 µs.
<!-- src: BytesCompression baseline `m3-final` (M3 Ultra, p50): rows "X.509 parse G3 (x1000): Bytes / Security", instructions and time -->

**Reference: certificates**

| Declaration | Kind | What it is |
|---|---|---|
| `X509Certificate` | struct, `~Escapable` | a certificate parsed in place |
| `der` | let | the certificate's DER, exactly |
| `init(derEncoded:)` | initializer, `throws(BytesError)` | parses one certificate and nothing after it |
| `version` | property | 1, 2, or 3 |
| `tbsCertificate`, `serialNumber`, `signature` | properties | the signed bytes (tag and length included); the serial's contents; the signature's bytes |
| `signatureAlgorithm`, `signatureAlgorithmParameters` | properties | the algorithm's identifier; its parameters element or nil |
| `issuer`, `subject` | properties | `X509Name`s |
| `notBefore`, `notAfter` | properties | `X509Time`s |
| `subjectPublicKeyInfo`, `publicKeyAlgorithm`, `publicKeyParameters`, `namedCurve`, `publicKey` | properties | the key's DER, algorithm, parameters, curve, and bytes |
| `basicConstraints`, `keyUsage`, `extendedKeyUsage` | properties | the parsed extensions, or nil |
| `extensions`, `extension(_:)` | property, method | every extension; one by identifier |
| `isSelfIssued` | property | issuer and subject equal |
| `decodePEM(_:)` (`RawSpan`, `String`) | static methods, `throws(BytesError)` | each "CERTIFICATE" block's DER, as `[[UInt8]]` |
| `isSigned(by:)` | method | this certificate's signature checked with the issuer's key |
| `X509BasicConstraints` | struct, `Hashable`, `Sendable` | `isCertificateAuthority`, `pathLengthConstraint`, `init(isCertificateAuthority:pathLengthConstraint:)` |
| `X509KeyUsage` | struct, `OptionSet` | `rawValue`, `init(rawValue:)`, `.digitalSignature`, `.nonRepudiation`, `.keyEncipherment`, `.dataEncipherment`, `.keyAgreement`, `.keyCertSign`, `.cRLSign`, `.encipherOnly`, `.decipherOnly` |
| `X509Extension` | struct, `~Escapable` | `identifierContents`, `isCritical`, `value`, `identifier` |
| `X509Extensions` | struct, `~Escapable` | `next()` |
| `X509ObjectIdentifiers` | struct, `~Escapable` | `next()`, `contains(_:)` |
| `X509Name` | struct, `~Escapable` | `der`, `attributes`, `first(_:)`, `commonName` |
| `X509NameAttribute` | struct, `~Escapable` | `typeContents`, `valueTag`, `value`, `type`, `string` |
| `X509NameAttributes` | struct, `~Escapable` | `next()` |
| `X509Time` | struct, `Hashable`, `Comparable`, `Sendable` | `year`, `month`, `day`, `hour`, `minute`, `second`; `init(year:month:day:hour:minute:second:)`; `init(contents:tag:)`; `secondsSince1970`; `<`; `description` (ISO 8601) |

**Reference: DER and PEM**

| Declaration | Kind | What it is |
|---|---|---|
| `ASN1Tag` | struct, `RawRepresentable`, `Hashable`, `Sendable` | an identifier octet: `rawValue`, `init(rawValue:)`, `isConstructed`, `description` |
| `ASN1Tag` constants | static vars | `.boolean`, `.integer`, `.bitString`, `.octetString`, `.null`, `.objectIdentifier`, `.utf8String`, `.printableString`, `.teletexString`, `.ia5String`, `.utcTime`, `.generalizedTime`, `.universalString`, `.bmpString`, `.sequence`, `.set` |
| `ASN1Tag.contextSpecific(_:constructed:)` | static method | `[number]` tags |
| `ASN1Element` | struct, `Hashable`, `Sendable` | `tag`, `range`, `contents` (offsets in the reader's span), `init(tag:range:contents:)` |
| `ASN1ObjectIdentifier` | struct, `Hashable`, `Sendable` | an identifier held inline: `maximumByteCount` (63), `init(contents:)`, `init(_:)` from dotted text, `contents`, `matches(_:)`, `==`, `description` |
| `ASN1ObjectIdentifier` constants | static vars | signatures `.ecdsaWithSHA256`, `.ecdsaWithSHA384`, `.ecdsaWithSHA512`, `.sha1WithRSAEncryption`, `.sha256WithRSAEncryption`, `.sha384WithRSAEncryption`, `.sha512WithRSAEncryption`, `.rsassaPSS`, `.ed25519`; keys and curves `.ecPublicKey`, `.rsaEncryption`, `.prime256v1`, `.secp384r1`, `.secp521r1`; names `.commonName`, `.countryName`, `.organizationName`, `.organizationalUnitName`; extensions `.subjectKeyIdentifier`, `.keyUsage`, `.subjectAlternativeName`, `.basicConstraints`, `.certificatePolicies`, `.authorityKeyIdentifier`, `.extendedKeyUsage`; key usages `.serverAuthentication`, `.clientAuthentication`, `.codeSigning`, `.emailProtection`, `.timeStamping`, `.ocspSigning` |
| `readASN1Element()`, `readASN1Element(_:)` | `AlignedBytesReader` methods, `throws(BytesError)` | one element's header, its contents skipped; the second requires a tag |
| `nextASN1Tag` | `AlignedBytesReader` property | the next tag, or nil at the end |
| `readASN1Contents(_:)` | `AlignedBytesReader` method, `throws(BytesError)` | one element's contents as a `RawSpan` |
| `PEM` | enum | RFC 7468, strict |
| `PEM.decodeAll(_:label:)` (`RawSpan`, `String`) | static methods, `throws(BytesError)` | every block with the label, decoded |
| `PEM.decode(_:label:)` | static method, `throws(BytesError)` | the first such block |
| `PEM.encode(_:label:)` | static method | DER to PEM text in 64-character lines |
<!-- src: X509Certificate.swift, ASN1DER.swift, DER.swift public declarations (the integer, bit-string, and end readers and `sha224WithRSAEncryption`, `mgf1`, and the hash identifiers are internal or `package`) -->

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
| `KeyDerivationCache.derivationCount` | property | how many derivations ran (tests assert it) |

**Keys kept for many files.** An archive's files or folders usually share a salt, and the derivations are slow by
design (7-Zip's 2^19 SHA-256 rounds, RAR5's PBKDF2). `KeyDerivationCache` derives each key once: with workers starting
together, 8 workers took 4.66 s of CPU for one RAR5 key, one 0.53 s. The `wipe` closure given at `init` clears dropped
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

A message splits only when it fills at least two chunks of `ParallelCiphers.minimumChunk` (64 KiB); shorter ones run on
the caller's thread. `lanes` is clamped to `ParallelCiphers.maximumLanes` (32), and `defaultLanes` is the performance
cores (`hw.perflevel0.logicalcpu`), or every core where the system doesn't say. The calls block their thread until every
lane is done (`DispatchQueue.concurrentPerform`): from Swift concurrency, run them on a dedicated thread or offload them.
Dispatch's threads may allocate and make system calls, and the comparison has no allocation rows for the threaded
calls. On the M1 Max's eight performance cores, AES-128-GCM sealed 1 MB in 79 µs against 177 serially, and 16 MB in
421 µs. Eight lanes don't scale linearly at 1 MB: AES-128-CTR took 61 µs on eight against 88 serially, where an eighth
would be 11, so tens of microseconds a call don't scale (arithmetic on the two rows). The 64 KiB minimum is the doc
comment's estimate of the wake-up cost; it wasn't tuned by measurement.
<!-- src: ParallelCiphers.swift (parallelChunks, ParallelCiphers, minimumChunk's doc comment, header); CryptoComparison baseline `cmp-final-optimized` (M1 Max, p50): rows "AES-128-GCM seal 1 MB 8 lanes" (79), "AES-128-GCM seal 1 MB" (177), "AES-128-GCM seal 16 MB 8 lanes" (421), "AES-128-CTR 1 MB 8 lanes" (61), "AES-128-CTR 1 MB" (88) -->

**Reference**

| Declaration | Kind | What it is |
|---|---|---|
| `ParallelCiphers` | enum | the parallel forms' limits |
| `ParallelCiphers.maximumLanes` | static var | 32 |
| `ParallelCiphers.minimumChunk` | static var | 65,536 bytes |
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

All figures M1 Max, p50, baseline `cmp-final-optimized` except the cipher rows marked "round 2"
(`cmp-round2-optimized`, which changed only the short AES-GCM and AES-CTR 1 KB rows) and the ChaCha20-Poly1305 range
marked `cmp-round2-chacha` (after Poly1305's carry change); "allocations" are mallocs per call, Bytes against the
replacement in the second column:

| API | Replaces | Allocations | Best effect | Where it loses |
|---|---|---|---|---|
| `AESGCM`, `ChaCha20Poly1305` | CryptoKit `AES.GCM`, `ChaChaPoly` | 0 against 26–27 | 64-byte AES-GCM seal 82 ns against CryptoKit's 2,200 (round 2) | BoringSSL: AES-GCM seal at every size (1.16–1.46, round 2; 1.18–1.34 from 16 B to 1,373 B on the M3 Ultra, [§8.6](#86-results-on-the-m3-ultra)), ChaCha20-Poly1305 seal from 16 B to 1,373 B (1.18–1.32, `cmp-round2-chacha`) |
| `AES.counterMode` | CommonCrypto CTR cryptor | 0 against 2 | 1 KB: 99 ns against 284, level with BoringSSL (round 2) | 1 MB: CommonCrypto 78 µs against 88 |
| `SHA256`, `HMAC` | CryptoKit `SHA256`, `HMAC` | 0 against 8 (HMAC, 64 B) | HMAC-SHA256 64 B 148 ns against 1,637 | SHA-1/224/256 at 1 MB, 1.07–1.13 |
| `HKDF`, `PBKDF2` | CryptoKit `HKDF`, CommonCrypto PBKDF2 | 0 against 22 (HKDF) | HKDF 0.65 of BoringSSL; PBKDF2 69 µs against CommonCrypto's 190 | none measured |
| `Scrypt` | BoringSSL `EVP_PBE_scrypt` (no Apple API) | 0 against 1 | 24 ms against 31 | none measured |
| `P256` | CryptoKit `P256.Signing`/`KeyAgreement`, Security | 0 against 2 (CryptoKit) and 14 (Security), ECDH | ECDH 49 µs against CryptoKit's 118 | BoringSSL 1.09–1.31 (ECDH 1.30, signing 1.23 on the M3 Ultra, [§8.6](#86-results-on-the-m3-ultra)) |
| `P384` | the same | 0 against 2 and 14, ECDH | ahead of every library, 0.71–0.81 (§2.5's rows; 0.64–0.75 on the M3 Ultra, [§8.6](#86-results-on-the-m3-ultra)) | none measured |
| `RSA.PublicKey` | Security `SecKey` | 0 against 26 (parse and verify) | key parse 0.124 µs against 6.84 | BoringSSL: verification 1.26–1.33, with parsing 1.07–1.12 |
| `HPKE` | CryptoKit `HPKE` | 0 against 151 | open 53 µs against 136 | BoringSSL 1.16 / 1.20 |
| `TLSKeySchedule`, `TLSRecord…` | HKDF-Expand-Label and `AES.GCM` by hand | (no competitor row) | records on 8 lanes ([§2.8](#28-tls-13), M3 Ultra) | |
| `X509Certificate` | Security `SecCertificate` | 0 against 10–33 | parse 0.12–0.25 of Security's time | none measured |
| `SecretBytes`, `secureZero` | a `Data` left to the allocator | one allocation, by design | the store the optimizer keeps | |
<!-- src: CryptoComparison baselines `cmp-final-optimized`, (rows marked round 2) `cmp-round2-optimized`, and (the ChaCha20-Poly1305 range) `cmp-round2-chacha` (M1 Max, p50), the rows quoted in §2.1–§2.9 with their "Allocations:" rows (scrypt: BoringSSL 1); CryptoComparison/RESULTS.md "the final run" (Ahead and Behind) and "2026-11-29: round 2" -->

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

**Listings.** Assembly in this section comes from the release object of BytesCrypto (Xcode 27.3, Swift 6.4.4, the
default traits), disassembled with `xcrun objdump -d --no-show-raw-insn --symbolize-operands` or summarized by
`Tools/loops`, in the files of the documents' `listings/` set named at each excerpt, or from a probe compiled for this
document, named where it appears. Addresses are the object's. Nothing is typed from memory.

**Machines.** Each number names its machine: the 2026-11-27 and 2026-11-28 records and `CryptoComparison` through 2026-11-29
are an M1 Max, and `CryptoComparison`'s 2026-12-05 pass is an M3 Ultra; the older `Bytes/Benchmarks/RESULTS.md` sections and baselines (`m3-final`, `d2-*`, `trk-*`, `p2crypto-*`),
`RESULTS-scrypt-x509.md`, and the "harness" numbers of the 2026-11-15 section are an M3 Ultra. No table or figure here
mixes the two.

| § | Technique | The problem it answers |
|---|---|---|
| [3.1](#31-aes-counter-mode-twelve-chains-in-flight) | Twelve AES blocks in flight, one straight-line loop per key size and counter layout; the tail in one pass | Eight 3-cycle round chains leave the AES units waiting; a short tail ran one block at a time |
| [3.2](#32-aes-gcm-stitching-aggregated-ghash-and-the-short-path) | GHASH stitched into the AES rounds; eight products reduced once; one pass for open; a short-message path; round keys and powers read at constant indices | Two passes leave one unit idle at a time; short messages paid per-block setup and copied tables every round |
| [3.3](#33-chacha20-eight-blocks-across-lanes-and-the-three-short-paths) | One ChaCha20 block per vector lane, eight lanes; a path per message size | A quarter round is a chain of twelve steps |
| [3.4](#34-poly1305-limbs-and-stitching-with-chacha20) | Radix-2⁶⁴ limbs; Poly1305 blocks between ChaCha20's double rounds | The multiplier idles during ChaCha20, the vector pipes during Poly1305 |
| [3.5](#35-sha-hardware-rounds-constants-and-the-register-assignment-limit) | SHA instructions with constants in registers and typed blocks; the assignment limit | A rolled loop, checked loads, and one destructive instruction |
| [3.6](#36-hmac-hkdf-pbkdf2-reuse-the-keyed-state) | Keyed hash states copied, not recomputed | Every HMAC hashes two pad blocks before the message |
| [3.7](#37-scrypt-memory-and-a-chain-that-stays-scalar) | Caller's scratch, lanes for `p`, scalar Salsa20/8 | A data-dependent read of a large table; a chain with no parallel work |
| [3.8](#38-p-256-a-field-in-c-a-comb-masked-selection-signed-windows) | A field type for p's shape (its product in C in the hardware build), the generator's comb, masked table selection, signed windows | P-256 started furthest behind BoringSSL: a generic field and no generator tables |
| [3.9](#39-p-384-in-swift) | *A result*: the generic field at six limbs | |
| [3.10](#310-ecdsa-verification-and-signing) | Variable-time verification, constant-time signing | Public work need not pay for constant time; secret work must |
| [3.11](#311-rsa-verification) | CIOS in blocks of four limbs (product scanning until 2026-12-21), and entering Montgomery form by long division | The work is the product loop; parsing computed R² mod n |
| [3.12](#312-the-portable-builds-bitsliced-aes-ghash-by-integer-products-renamed-rounds) | Bitsliced AES, GHASH by integer products, renamed SHA rounds | No AES, `pmull`, or SHA instructions, and no tables allowed |
| [3.13](#313-parsing-without-allocating-asn1-der-pem-x509) | *A result*: parsing as views of the input | |

### 3.1 AES counter mode: twelve chains in flight

#### The problem

Counter mode encrypts counter blocks and XORs them with the data
([CRYPTO-FOUNDATIONS §3.4](CRYPTO-FOUNDATIONS.md#34-counter-mode-and-its-three-layouts)). Every block is independent,
but inside one block the rounds are a chain: each `aese`/`aesmc` pair needs the previous pair's result. On the M1 Max a
fused pair has 3 cycles of latency, and the core issues 3.7 to 3.95 pairs a cycle.<!-- src: Bytes/Benchmarks/RESULTS.md "What the cores can do: instruction and memory measurements (one P core)" (M1 Max, Tools/cpu-probe insn, re-run 2026-11-21), rows "aese+aesmc pair (fused)" and "aese / aesmc" -->
On the M3 Ultra the pair measures 2.70 cycles of latency (`aese` alone 2.67) and 4 pairs a cycle at 16 chains.<!-- src: Tools/probes/results/M3-Ultra-2026-11-29/insn.tsv, rows "aese" (2.67 / 4.00), "aese+aesmc pair" (2.70 / 4.00); same within noise as M3-Ultra-2026-11-20 -->
The earlier kernel kept eight blocks in flight. Each round of the eight then waits 3 cycles for the last, so a group of
128 bytes takes about ten rounds of 3 cycles plus the final XOR: about 32 cycles, 4 bytes a cycle, a bound of
12.8 GB/s at 3.21 GHz. The measured AES-128-CTR (12 GB/s at 1 MB) sat at that bound.<!-- src: Bytes/Benchmarks/RESULTS.md "What the cores can do" (M1 Max), the paragraph after the table ("a group of 128 bytes takes about ten rounds of 3 cycles plus the final XOR (about 32 cycles), 4 bytes a cycle or 12.8 GB/s at 3.21 GHz. The measured AES-128-CTR (12 GB/s at 1 MB) is at that bound") -->

#### Why the CPU behaves so

A unit that accepts four operations a cycle with 3 cycles of latency is full only when about twelve independent
operations are waiting: latency times throughput, the rule of
[FOUNDATIONS §1.2](FOUNDATIONS.md#12-latency-throughput-and-dependency-chains) and
[CRYPTO-FOUNDATIONS §8.2](CRYPTO-FOUNDATIONS.md#82-aes-aese-aesmc-and-why-twelve-blocks). Eight chains fill eight of
those twelve slots: eight pairs issue in a cycle or two, then nothing can issue until the first result returns. More
blocks in flight need more registers. Twelve states fit beside the round keys (11 for AES-128, 15 for AES-256: twelve
and fifteen are 27 of the 32 vector registers); sixteen would leave no room for the counter and the data.

#### The technique

`AES.counterModeBatches12` (`Bytes/Sources/BytesCrypto/AES.swift`) keeps twelve blocks, 192 bytes, in flight. It is
an `@inline(never)` switch over the nine combinations of key size and counter layout, each case calling one
`@inline(__always)` body, `batches12`, with both as constants:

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
  128-bit little-endian counter it stops before the low word would carry inside a batch
  (`if layout == .littleEndian128, low > UInt64.max &- 12 { break }`). The eight-block kernel,
  `counterModeBatches`, then takes 128 to 191-byte remainders and the carry, and `counterModeTail` the rest, under
  128 bytes, in one pass (below).

The eight-block kernel's own doc comment records why the rounds are written out at all: in a loop over `rounds` with
the keys read from the schedule, the states went to the stack every round, 7.5 times slower than CommonCrypto (a source
comment; it does not name the machine).<!-- src: Bytes/Sources/BytesCrypto/AES.swift, doc comment of counterModeBatches ("in a loop over `rounds` with keys read from the schedule, the states went to the stack every round, 7.5x slower than CommonCrypto") -->

#### The machine code

The nine loops are 296 to 414 instructions. AES-128 with GCM's counter layout is 296: 120 `aese`, 108 `aesmc`, 12
`eor3`, 12 loads, 12 stores, 12 `rev32` and 11 `add.4s` for the counters, and no stack traffic. Every `aesmc` follows
its `aese` on the same register, which the cores need to fuse the pair: 1,188 pairs in the nine loops.<!-- src: listings/aes-ctr-batches12.txt (Tools/loops BytesCrypto.o 'AES\.counterModeBatches12' --body), loop 1 summary line and loops 1–9; Bytes/Benchmarks/RESULTS.md "2026-11-27: AES-CTR with 12 blocks in flight" ("No stack traffic in any of the nine loops; every `aesmc` right after its `aese` (1,188 pairs, checked in the disassembly)") -->
The end of block 0 and the start of block 1:

```asm
// listings/aes-ctr-batches12.txt, AES.counterModeBatches12, loop 1 (AES-128, GCM's counter layout)
// v31 = block 0's state; v0-v7, v16, v17 = round keys 0-9 in order; v19 = the final key (round 10);
// v18 = the counter base (native byte order); v20 and up = per-block counter offsets; x0 = data pointer, x4 = offset.
// The leading numbers are addresses: ARM64 instructions are 4 bytes, so they step by 4.
1148: aese.16b   v31, v7            // block 0, round 8: AddRoundKey with key 7, SubBytes, ShiftRows
114c: aesmc.16b  v31, v31           // round 8's MixColumns (fused with the aese above)
1150: add        x9, x0, x4         // address of this block's input: base pointer + byte offset
1154: ldr        q8, [x9]           // load 16 bytes of input into the vector register v8 (q8 = all 128 bits of v8)
1158: aese.16b   v31, v16           // round 9 on block 0: key 8
115c: aesmc.16b  v31, v31           // round 9's MixColumns
1160: aese.16b   v31, v17           // last round: key 9, SubBytes, ShiftRows; no MixColumns in the final round
1164: eor3.16b   v31, v8, v31, v19  // v31 = input ^ state ^ final key in one instruction: AddRoundKey and the CTR XOR
1168: add.4s     v8, v18, v20       // block 1's counter: base + offset, added in four 32-bit lanes
116c: rev32.16b  v8, v8             // byte-swap each 32-bit lane: GCM's counter is big-endian
1170: aese.16b   v8, v0             // block 1, round 1 (v8 is reused: block 0's input is already consumed)
1174: aesmc.16b  v8, v8             // block 1's MixColumns
```

`v0` to `v7`, `v16`, and `v17` are the round keys, `v19` the final one, `v18` the counter base, `v20` and up the
counter offsets. The source applies each round to all twelve blocks before the next round; the compiled loop runs
block 0's ten rounds, then block 1's, reusing `v8`. The instruction order does not decide the overlap: register renaming
gives each block's `v8` its own physical register, and the out-of-order core issues each `aese` as soon as its input is
ready, so the twelve chains run side by side
([FOUNDATIONS §1.1, "Out of order, and the window"](FOUNDATIONS.md#out-of-order-and-the-window)).
`Bytes/codegen-gates.tsv` holds the loops to this: `aese`, `aesmc`, and `eor3` required, calls forbidden.<!-- src: Bytes/codegen-gates.tsv, row "AES\.counterModeBatches12\(	vector128,aese,aesmc,eor3	bl,blr" (CryptoComparison/codegen.txt's until 2026-12-21) -->

<!-- viz: co-twelve-chains -->
Blocks in flight against the four vector issue slots, after the record's model (one batch in flight, rounds of 3
cycles, a final XOR of 2; the model is schematic, computed in the figure; the probe
`probes/co-b/chains-model.mjs` prints these rows). "Rounds only" counts the round chains alone; "every µop" adds about
1.5 more vector µops a block, 12.5 a block in all for AES-128 (the plan review's estimate; the compiled loop has 12.9).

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

| Row (1 MB, M1 Max, p25, BytesCompression's harness) | 8 blocks | 12 blocks |
|---|---|---|
| AES-128-CTR | 85 / 84 µs | 70 / 69 µs (−18%, 15.1 GB/s) |
| AES-256-CTR | 120 / 120 µs | 90 / 90 µs (−25%, 11.6 GB/s) |
| Instructions (AES-128 / AES-256) | 1.782 M / 2.331 M | 1.698 M / 2.222 M (−4.7%) |
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-27: AES-CTR with 12 blocks in flight; …" (M1 Max), first table: BytesCompression baselines ctr12-old-{1,2} → ctr12-new-{1,2}, old and new built alternately on an idle machine, p25, two runs each -->

This table measures the change from eight chains to twelve, and only that. The record took p25 because the new kernel's
p50 swung between runs (AES-128 79 and 69 µs) while p25 agreed.<!-- src: Bytes/Benchmarks/RESULTS.md same section ("The new kernel's p50 swung between runs (AES-128 79 and 69 µs, AES-256 90 and 102) while the old one's didn't; p25 agreed") -->
The comparison with other implementations is `CryptoComparison`'s final run, below, where Bytes is still behind
CommonCrypto at 1 MB.

The gain is less than the 1.5 times that counting rounds predicted, and the reason is the lesson of this subsection:
**count every vector µop, not only the bound you are attacking.** Rounds are not the only vector work. Each block also
needs its counter's add and byte swap, the last `aese`, and the final XOR. The plan counted about 14 vector µops a
block and its review about 12.5, in all; the compiled loop has 155 vector µops a batch of twelve (108 fused pairs, 12
lone `aese`, 12 `eor3`, 12 `rev32`, 11 `add.4s`), about 12.9 a block.<!-- src: listings/aes-ctr-batches12.txt loop 1 summary line (arithmetic: 108 + 12 + 12 + 12 + 11 = 155, ÷ 12 = 12.9); Bytes/Benchmarks/RESULTS.md "2026-11-27: AES-CTR with 12 blocks in flight" ("about 12.5 vector µops a block in all"); LESSONS.md "Count every vector µop, not just the bound you're attacking" -->
At four a cycle, eight blocks need 8 × 12.5 ÷ 4 = 25 issue cycles, under their 32-cycle chains: the chains bind. Twelve
blocks need 12 × 12.5 ÷ 4 = 37.5, over the chains' 32: the issue slots bind, and the plan review's estimate was up to
about +30% for AES-128 (arithmetic on the plan's numbers). Measured, 15.1 GB/s at 3.21 GHz is about 41 cycles a
192-byte batch (arithmetic on the record's throughput and the clock of "What the cores can do").
The same lesson in a single line: `aese` and `aesmc` fuse into one issue slot, so 152 of them (eight blocks of
AES-128, 19 instructions each) ran in 33 cycles.<!-- src: LESSONS.md "Count every vector µop, not just the bound you're attacking" ("`aese`+`aesmc` fuse into one slot: 152 of them ran in 33 cycles") -->

The steps before the eight-block kernel are history, not baselines: on the M3 Ultra, AES-CTR went from 453 to 80 to
62 µs a megabyte with unrolled eight-block batches ("along the way" in the 2026-11-18 record).<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-18, crypto in Swift, TLS 1.3, parallel sealing, parsing API" (M3 Ultra), "Along the way: AES-CTR 453 → 80 → 62 µs (unrolled eight-block batches)" -->

In `CryptoComparison`'s final run (M1 Max, p50), the comparison of record, AES-128-CTR at 1 MB takes 88 µs against
CommonCrypto's 78 and BoringSSL's 87, and AES-256-CTR 129 µs against CommonCrypto's 107: behind CommonCrypto 1.13 and
1.21 times, 4.4 cycles a block against 3.8. That gap is [§9](#9-what-swift-cannot-reach-yet)'s.<!-- src: CryptoComparison/RESULTS.md "2026-11-28: the final run (baseline `cmp-final-optimized`…)" (M1 Max), Behind table, row "AES-CTR 1 MB": 88 / 129 µs, CommonCrypto 78 / 107, 1.13 / 1.21, "4.4 cycles a block against 3.8"; BoringSSL 87 µs: Tools/bench-table CryptoComparison --metric 'wall clock' --filter 'AES-128-CTR 1 MB' cmp-final-optimized, row "AES-128-CTR 1 MB: BoringSSL" 87 -->
(The two tables use different harnesses and percentiles: the 2026-11-27 rows are BytesCompression's p25, the final run
CryptoComparison's p50. Compare within a table only.)

#### The tail in one pass (round 2, 2026-11-29)

**The problem.** A kilobyte is five 192-byte batches and 64 bytes over. In the final run those 64 bytes went through
`AES.encrypt(_:)` one block at a time: four calls of one block each, "four dependent-in-time passes" in the code's
words, and every round of each copied the round-key array to the stack (§3.2.5 has that cause). AES-128-CTR at 1 KB took 252 ns
against BoringSSL's 97, 2.6 times, with 1.24 times the instructions; the record read the rest as about 170 ns of fixed
cost a call, front-end bound (37% delivery, 13.5% discarded).<!-- src: CryptoComparison/RESULTS.md "the final run" (M1 Max), Behind table, row "AES-CTR 1 KB": 252 / 349 ns, BoringSSL 97 / 132, 2.6, "1.24× the instructions, 2.6× the time: about 170 ns fixed a call, front-end bound (37% delivery, 13.5% discarded)"; Bytes/Sources/BytesCrypto/AES.swift, doc comment of counterModeTail ("One block at a time, the 64 bytes a kilobyte leaves after the 12-block batches cost four dependent-in-time passes") -->

**The technique.** `AES.counterModeTail` runs what the batches leave, under 128 bytes, as one pass of 1, 2, 4, or 8
blocks, the smallest that holds it. `counterModePass` fills only the slots the length needs from the counter (the
counter advances once per block used), encrypts the pass with `encryptBlocks`, so its blocks are independent chains as in
the batches, XORs the whole blocks, and keeps a partial block's unused keystream as `pending`:

```swift
// AES.counterModePass (Bytes/Sources/BytesCrypto/AES.swift)
let needed = (length &+ 15) &>> 4
for index in 0..<blocks {
    pass[index] = index < needed ? counter.next() : .zero
}
encryptBlocks(&pass)
```

The partial last block is handled once, for every pass size, after the pass: one padded load, two XORs, and at most four
stores (`xorPartialBlock`, §3.2.4), not a byte loop in each of the four passes.<!-- src: Bytes/Sources/BytesCrypto/AES.swift counterModeTail ("A partial last block, once for every pass size"), counterModePass (returns the keystream block after the whole blocks); AESGCM.swift xorPartialBlock -->

The tests gained every pass size's edges, alone and after a 12-block batch (31–33, 47–49, 63–65, … 1,024 bytes), and
splits inside a tail; breaking the pending count once failed them for every counter layout.<!-- src: CryptoComparison/RESULTS.md "Round 2 in detail", "Step 2, counter mode's tail in one pass" -->

**Measured** (M1 Max). `CryptoTiming`, AES-128-CTR over 1 KiB, alternated with the binary from before round 2: 2,801 →
1,827 instructions, 786–795 → 299 cycles. This counts the tail pass and the constant-index keys of §3.2.5 together.<!-- src: CryptoComparison/RESULTS.md "Round 2 in detail", CryptoTiming table, row "ctr-1kb (AES-128-CTR, 1 KiB)" (M1 Max, idle, 20,000 iterations, alternated with the before binary) -->

| Row (M1 Max, p50) | Final run | Round 2 | BoringSSL (round 2) | Bytes ÷ best other |
|---|---:|---:|---:|---:|
| AES-128-CTR 1 KB | 252 ns | 99 ns | 99 ns | 1.00 (was 2.60) |
| AES-256-CTR 1 KB | 349 ns | 139 ns | 135 ns | 1.03 (was 2.64) |
<!-- src: CryptoComparison/RESULTS.md "2026-11-29: round 2 (baseline `cmp-round2-optimized`…)" (M1 Max), rows "AES-128-CTR 1 KB" and "AES-256-CTR 1 KB" (the final run's values from `cmp-final-optimized`, as that table gives them) -->

The tail pass and the constant-index keys together removed most of what the record had called fixed cost: at 1 KB,
Bytes is now level with BoringSSL.

#### When not to

- **A loop that is not waiting on chains.** AES-GCM's stitched loop runs about 65 cycles a group against the chains'
  32, and more AES chains cannot help it (§3.2.1).
- **Short inputs.** The twelve-block loop needs 192 bytes; below that only the eight-block kernel and the tail pass run,
  and more blocks in flight do nothing for a message with fewer blocks than chains.
- **More than twelve.** Sixteen AES-256 states and fifteen keys need 31 of the 32 vector registers before the counter
  and the data: the loop would spill.

Multi-core counter mode, which splits a message into chunks with `AES.Counter.advance(by:)`, is
[§6.2](#62-counter-mode-advance-by-the-chunks-start).

### 3.2 AES-GCM: stitching, aggregated GHASH, and the short path

AES-GCM is counter mode plus GHASH, a polynomial MAC in GF(2¹²⁸)
([CRYPTO-FOUNDATIONS §4.2](CRYPTO-FOUNDATIONS.md#42-gf2-and-ghash) and
[§4.3](CRYPTO-FOUNDATIONS.md#43-aes-gcm-assembled)). Five techniques shape `AESGCM`: the AES rounds and GHASH share
one loop (3.2.1), GHASH multiplies with `pmull` and reduces once per eight blocks (3.2.2), opening hashes and decrypts in
one pass and restores the buffer on a forgery (3.2.3), messages under 128 bytes, and every message's tail, take a path
of their own (3.2.4), and that path reads its round keys and powers of H at constant indices (3.2.5, from the second
performance round of 2026-11-29).

#### 3.2.1 Stitched seal and open

**The problem.** AES runs on the AES units and GHASH on the carry-less multiplier (`pmull`). Counter mode over the whole
message and then GHASH over the ciphertext keep one of them idle at a time. A source comment on `sealBatches` records the
two passes at 61 µs (counter mode) and 107 µs (GHASH) a megabyte; the comment does not say which machine.<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift, doc comment of sealBatches ("Separately, counter mode and GHASH took 61 and 107 µs per MB"); machine not recorded -->

**The technique.** `AESGCM.sealBatches` encrypts groups of eight blocks. In each group's first eight rounds it hashes
one block of the previous group, whose ciphertext is already written and in L1. After the ninth round it reduces the
eight products once. The last group's hash runs alone after the loop. `openBatches` does the same with the group it is
decrypting, reading each block before the group is overwritten:

```swift
// AESGCM.sealBatches (Bytes/Sources/BytesCrypto/AESGCM.swift)
AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k0); if hashing { unsafe accumulate(previous, 0, true) }
AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k1); if hashing { unsafe accumulate(previous, 1, false) }
…
AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k7); if hashing { unsafe accumulate(previous, 7, false) }
AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k8)
if hashing { y = AESGCM.reduceInVectors(low: low, middle: middle, high: high) }
```

`accumulate` loads a block, byte-reverses it into a 128-bit integer, XORs the running hash `y` into the first, and adds
its three Karatsuba products against H⁸ … H¹ to three running sums (3.2.2).

**What the compiler made of it.** The source interleaves round k with block k; the compiled loop does not. In
`sealBatches`'s loop (450 instructions) LLVM emits the eight blocks' loads and products first, then the reduction, then
the group's rounds; `openBatches`'s loop (408) has the same shape.<!-- src: listings/aes-gcm-batches.txt (Tools/loops BytesCrypto.o 'AESGCM\.(seal|open)Batches' --body): sealBatches loop 1, 0xba38–0xc13c, 450 instructions, products at 0xbad4–0xbcb0, reduction 0xbcb8–0xbd30, rounds from 0xbd8c; openBatches loop 1, 408 instructions, products at 0xc504–0xc764, rounds from 0xc768 -->
The two still run at once, because nothing in the rounds depends on the products: the out-of-order core issues each as
its inputs are ready, as in §3.1. Stitching here means the two kinds of work share a loop body, close enough for the
core's window to hold both; the order inside the body is the compiler's.

<!-- viz: co-gcm-stitch -->
Panel A (schematic, AES-128, one group of eight blocks; steps are AES rounds, not cycles): which unit has work. The
figure animates it as a data flow. Eight counter blocks stream through the AES units into `eor3` (XOR with the key and
the data) and the ciphertext store; the previous group's ciphertext streams from the store to the `pmull` unit, three
products a block against H⁸ … H¹ with y XORed into the first, and the eight sums are reduced once into the new y.
Stitched, the two flows run in the same ten steps; as two passes, the AES units finish all ten before the `pmull` unit
starts (steps 11–19), and each is idle while the other works.

| Step | AES units (group n) | `pmull`, stitched (group n − 1) | Two passes |
|---|---|---|---|
| 1–8 | round k on blocks 0–7 | block k − 1: three products against H⁹⁻ᵏ | AES only |
| 9 | round 9 | the eight sums reduced once (two `pmull`) | AES only |
| 10 | last `aese`, `eor3` with the key and the data | idle | AES only |
| 11–19 | (none) | (none) | GHASH of group n, then its reduction |

Panel B (measured, M1 Max): the stitched loop runs about 65 cycles a 128-byte group against 32 for its AES chains;
67% of issue slots retire useful work at 2.30 SIMD instructions a cycle (the 12-block CTR loop: 2.64); seal 1 MB
168–172 µs. A source comment records the two passes at 61 and 107 µs a megabyte on an unrecorded machine.
<!-- /viz -->
<!-- src: schematic from AESGCM.sealBatches; panel B: Bytes/Benchmarks/RESULTS.md "2026-11-27: … GCM measured and left …" (M1 Max), paragraph "AES-GCM's stitched loops: not changed" -->

**Measured.** On the M3 Ultra, the 2026-11-18 record gives the steps as "GHASH 191 → 168 µs per MB before stitching,
133 after", and its table has AES-128-GCM seal 1 MB × 1 at 133 µs against CryptoKit's 111.<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-18, crypto in Swift, TLS 1.3, parallel sealing, parsing API (baselines `d2-start` → `d2-final`…)" (M3 Ultra): "GHASH 191 → 168 µs per MB before stitching, 133 after"; table row "AES-128-GCM seal 1 MB × 1": 133 µs, CryptoKit 111 -->
Read with the table, the 168 and 133 are whole seals of a megabyte, and 61 + 107 = 168 matches the source comment's two
passes (an inference from arithmetic: the record does not say so).

On the M1 Max, the stitched loop was measured again on 2026-11-27, and the figure's panel B is the result: about 65
cycles a group against 32 for the AES chains, so more chains cannot help; 67% of issue slots retiring useful work, 2.30
SIMD instructions a cycle against the CTR loop's 2.64. The loop is busy.<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-27: …" (M1 Max), "AES-GCM's stitched loops: not changed" ("They run about 65 cycles a group of 128 bytes against 32 for the AES chains, so more chains can't help … The counters say throughput: 67% of slots retiring useful work, 2.30 SIMD instructions a cycle (CTR's 12-block loop: 2.64)") -->
Two restructurings were tried on that reading and reverted:

- **GHASH's recurrence shortened** (the plan review's theory: the loop waits on `y`, which goes through the stack, and on
  a reduction in general registers): `y·H⁸` added last and the reduction kept in vector registers. Instructions fell 6 to
  8%; time did not move (seal 1 MB 168–172 µs either way; open of 16 KB × 64, the row's 64 messages, 188 → 186 µs).
- **Karatsuba's middle term in vectors.** LLVM computes the middle factor `x₀ ⊕ x₁` in general registers (only lane 0 of
  `x ⊕ swap(x)` is used). Forcing it into vectors with `ext` made open 18% slower (158 → 188 µs for 64 opens of 16 KB): in a loop
  bound by vector throughput, the integer pipes are free capacity. Schoolbook's fourth `pmull` lost the same way.<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-27: …" (M1 Max), same paragraph ("with `y·H⁸` added last and the reduction kept in vector registers, instructions fell 6–8% and time didn't move (seal 1 MB 168–172 µs either way, open 16 KB 188 → 186) … moving lane picks from general registers into vectors (`ext` for `SIMD2(x[1], x[0])`, the reduction's lanes) slowed open by 18% (158 → 188 µs at 16 KB)"; baselines gcm-before, gcm-old-{1,2}, gcm-new-{1,2}); LESSONS.md "The compiler's scalarization can be the better code" ("Schoolbook's fourth `pmull` lost the same way") -->

The scalarized middle term is visible in the listing: per block, `mov.d x20, v20[1]`, `fmov x21, d20`, `eor x20, x21, x20`,
`fmov d20, x20`, then the `pmull` (3.2.2's excerpt). The two-`pmull` reduction itself was not among the reverted
changes: it has been the design since the first version of 2026-11-18.<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-18, crypto in Swift …" ("AES-GCM (GHASH by `pmull` Karatsuba, eight blocks aggregated per reduction, reduction by two `pmull`s; stitched seal; tag checked before decrypting)") -->

**The lesson.** A loop running at twice its chain bound looks like a chain problem. Measure first:
`Tools/counters --mode bottlenecks` and `--mode simd_fp_unit_instructions` say whether the slots are busy before you
restructure for latency.<!-- src: LESSONS.md "A loop running 65 cycles against a 32-cycle chain bound isn't necessarily waiting on a chain" -->

**When not to.** Stitching needs whole groups: `sealBatches` and `openBatches` take multiples of 128 bytes, and a message
under 128 bytes never enters them (3.2.4). It also needs two kinds of work on different units; two kinds of vector work
would compete for the same pipes (§3.4's NEON Poly1305).

#### 3.2.2 GHASH by `pmull`: three products, eight blocks, one reduction

**The problem.** GHASH multiplies 128-bit elements of GF(2¹²⁸) and reduces each 256-bit product modulo
x¹²⁸ + x⁷ + x² + x + 1. Done block by block, it is a chain: Y ← (Y ⊕ X)·H, a multiply and a reduction per block
([CRYPTO-FOUNDATIONS §4.2](CRYPTO-FOUNDATIONS.md#42-gf2-and-ghash) has the field and the algebra; the figure there,
`cf-ghash`, steps through it).

**The technique**, in three parts:

- **Three products, not four.** `AESGCM.multiply` reads each block as a 128-bit integer (byte-reversed with `rev64` and
  `ext`) and multiplies with Karatsuba: `pmull` of the low halves, `pmull2` of the high halves, and one `pmull` of the
  XORed halves. The middle term is corrected by the other two afterwards.
- **Eight products, one reduction.** Reduction is linear, so eight blocks' products against H⁸ … H¹ are XORed unreduced
  and reduced once. `AESGCM.init` computes H¹ … H⁹ and each one's halves XORed (`powers`, `powerSums`), so the middle
  factor of the key is ready-made. The loops hash with H⁸ … H¹; the ninth power serves the short path (3.2.4).
- **The reduction as two more `pmull`s.** `reduceInVectors` shifts the product left by one (the reflected bit order makes
  `pmull`'s product one bit short) and folds the low half twice by the constant c = `0xC200000000000000`,
  x⁶³ + x⁶² + x⁵⁷: T = L × c, M = swap(L) ⊕ T, U = M × c, and the result is H ⊕ swap(M) ⊕ U. The scalar form, `reduce`,
  computes the same fold with 64-bit shifts and XORs, and is the tests' reference:
  `AESGCMTests.vectorReductionMatchesTheScalarOne` compares the two, and `multiplicationMatchesTheBitSerialForm` compares
  the product with SP 800-38D's bit-serial algorithm.<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift reduceInVectors (doc comment: "The scalar form's `(x₀ ≪ 63) ⊕ (x₀ ≪ 62) ⊕ (x₀ ≪ 57)` and `(x₀ ≫ 1) ⊕ (x₀ ≫ 2) ⊕ (x₀ ≫ 7)` are the low and high halves of x₀ × c") and reduce; Bytes/Tests/BytesCryptoTests/AESGCMTests.swift vectorReductionMatchesTheScalarOne, multiplicationMatchesTheBitSerialForm -->

```swift
// AESGCM.reduceInVectors (Bytes/Sources/BytesCrypto/AESGCM.swift)
let middle = middle ^ low ^ high
// The 256-bit product as two halves: L = (x₀, x₁), H = (x₂, x₃).
var l = low ^ SIMD2(0, middle[0])
var h = high ^ SIMD2(middle[1], 0)
// Shifted left by one: the product of two reflected elements is the reflected product shifted right by one.
h = h &<< 1 | SIMD2(l[1] &>> 63, h[0] &>> 63)
l = l &<< 1 | SIMD2(0, l[0] &>> 63)
let c = SIMD2<UInt64>(0xC200_0000_0000_0000, 0)
let t = bytes_pmull_low(l, c)
let m = swapped(l) ^ t
let u = bytes_pmull_low(m, c)
return h ^ swapped(m) ^ u
```

**The machine code.** One block's products in the stitched loop, and the group's reduction:

```asm
// listings/aes-gcm-batches.txt, AESGCM.sealBatches, loop 1: block 1 of the previous group
// v20 = the block, v7 = its power of H (H⁷), v1 = that power's halves XORed (loaded from the stack);
// v19, v18, v17 = the running low, middle, and high sums; x19 = a pointer into the group's ciphertext.
// pmull is a carry-less multiply: a 64 × 64 -> 128-bit product with XOR in place of addition (the field's arithmetic).
// Karatsuba: low × low, high × high, and (low ^ high) × (low ^ high) stand in for four products.
bb0c: ldur       q20, [x19, #-0x70]  // load the 16-byte block (ldur: the offset is negative, so unscaled)
bb10: rev64.16b  v20, v20            // reverse the bytes inside each 64-bit half (GHASH reads blocks big-endian)
bb14: ext.16b    v20, v20, v20, #0x8 // rotate by 8 bytes: swaps the halves, completing a 16-byte reversal
bb18: mov.d      x20, v20[1]         // high 64 bits of the block into a general register
bb1c: fmov       x21, d20            // low 64 bits (d20 is the low half of v20) into a general register
bb20: pmull.1q   v21, v20, v7        // low half × low half of H⁷: a 128-bit product
bb24: eor.16b    v19, v19, v21       // add it (XOR) to the low sum
bb28: pmull2.1q  v20, v20, v7        // high half × high half of H⁷ (pmull2 reads the upper halves)
bb2c: eor.16b    v17, v17, v20       // add it to the high sum
bb30: eor        x20, x21, x20       // low ^ high of the block: Karatsuba's middle factor, in general registers
bb34: fmov       d20, x20            // back into a vector register for pmull
bb38: ldr        q1, [sp, #0x30]     // H⁷'s halves XORed, from the stack (not enough vector registers to keep it)
bb3c: pmull.1q   v20, v20, v1        // the middle product
bb40: eor.16b    v18, v18, v20       // add it to the middle sum
```

```asm
// the same loop: the shift by one and the two multiplications by c (x7 = 0xC200000000000000, set before the loop)
// Before the shift, the four 64-bit words of the 256-bit product, low to high, are in x19, x22, x20, x21.
// The shifted words come out in x19 (word 0), x21 (word 1), x23 (word 2), x20 (word 3).
// extr xd, xn, xm, #63 takes the 128-bit pair xn:xm, shifts it right by 63, and keeps the low 64 bits:
// that is (xn << 1) | (xm >> 63), one word of a left shift by one whose top bit comes from the word below.
bce8: extr       x23, x20, x22, #0x3f  // shifted word 2: x20 << 1, plus the top bit of x22
bcec: extr       x20, x21, x20, #0x3f  // shifted word 3: x21 << 1, plus the top bit of x20
bcf0: extr       x21, x22, x19, #0x3f  // shifted word 1: x22 << 1, plus the top bit of x19
bcf4: lsl        x19, x19, #1          // shifted word 0 (nothing below it to borrow a bit from)
bcf8: fmov       d17, x19              // word 0 into a vector register: the low half of L, for pmull
bcfc: fmov       d18, x7               // the constant c into a vector register
bd00: pmull.1q   v17, v17, v18         // T = L's low half × c
bd04: mov.d      x22, v17[1]           // T's high 64 bits
bd08: fmov       d19, x19              // word 0 into v19's low lane (M = swap(L) ^ T is XORed in pieces)
bd0c: fmov       x19, d17              // T's low 64 bits
bd10: eor        x19, x19, x21         // M's low half = T's low half ^ shifted word 1
bd14: mov.d      v19[1], x19           // into v19's high lane: v19 now holds (word 0, M's low half)
bd18: fmov       d17, x19              // M's low half, the operand of the second multiplication
bd1c: pmull.1q   v17, v17, v18         // U = M's low half × c
bd20: eor        x19, x23, x22         // shifted word 2 (H's low half) ^ T's high half
bd24: fmov       d18, x19              // into the low lane of v18
bd28: mov.d      v18[1], x20           // and shifted word 3 into the high lane
bd2c: eor3.16b   v1, v18, v17, v19     // the reduced result = v18 ^ v17 ^ v19: three-way XOR in one instruction
```
<!-- src: listings/aes-gcm-batches.txt, sealBatches loop 1, 0xbb0c–0xbb40 and 0xbce8–0xbd2c; the constant: xcrun objdump --disassemble-symbols of sealBatches in listings/BytesCrypto.o, 0xba28 "mov x7, #-0x3e00000000000000 ; =-4467570830351532032" (0xC200000000000000) -->

The general-register work is the compiler's choice: the shift by one runs as `extr` on 64-bit registers, and so does
the middle factor. 3.2.1's experiments moved both into vectors: the middle factor cost open 18% of its time, and the
reduction saved instructions and no time. Each block's middle factor of the key (`powerSums`), two of
the eight powers, and the running `y` come from the stack (`ldr q1, [sp, …]`): eight states, the round keys, and the
powers do not all fit in 32 vector registers.

**Measured.** No record times the two reductions against each other. A probe compiles each as its own function: 30
instructions for `reduceInVectors` (two `pmull`) and 31 for `reduce` (none). Both give GCM test case 2's
X₁ = C·H = `5e2ec746917062882c85b0685353deb7` and GHASH = `f38cbb1ad69223dcc3457ae5b6b0f885`.<!-- src: probe probes/co-b/ghash-reduce/probe.swift (both functions copied from AESGCM.swift; xcrun swiftc -O -import-objc-header shim.h, Xcode 27.3, Swift 6.4.4): `-S` output, reduceInVectors 30 instructions before `ret`, reduce 31; run output "reduceInVectors X1 = 5e2ec746917062882c85b0685353deb7 GHASH = f38cbb1ad69223dcc3457ae5b6b0f885" and the same for reduce; test case 2: McGrew and Viega, "The Galois/Counter Mode of Operation (GCM)" (2005), App. B -->
The vector form moves the fold onto the multiplier, which has spare capacity in GHASH-only loops (`absorbBatches`, the
AAD); in the stitched loops the compiler spreads it across both register files, as the listing shows.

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

Instructions, each form compiled alone (probe, Xcode 27.3, Swift 6.4.4, `-O`): `reduceInVectors` 30 with two `pmull`,
`reduce` 31 with none.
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
// AESGCM.open, hardware build (Bytes/Sources/BytesCrypto/AESGCM.swift)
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

**Measured** (instructions, M3 Ultra, `p2crypto-before` → `p2crypto-after`):

| Row | One pass after two | Change |
|---|---|---|
| AES-128-GCM open 1 KB × 1,024 | 4.64 → 4.10 M | −11.7% |
| AES-128-GCM open 16 KB × 64 | 3.46 → 3.03 M | −12.5% (CryptoKit 3.67 M) |
| TLS open 4 MB, AES-128-GCM, one lane | 14 → 12 M | −14% |
<!-- src: Bytes/Benchmarks/RESULTS.md "Crypto cleanup (2026-11-19): SHA-512 instructions, one-pass AES-GCM open, HKDF expander" (M3 Ultra; p2crypto-before → p2crypto-after, instruction counts; times there are indicative, other agents were building) -->

On the M1 Max's final run, AES-128-GCM open at 16 KB and 1 MB is ahead of every other implementation, 0.91 to 0.94 times
the best.<!-- src: CryptoComparison/RESULTS.md "the final run" (M1 Max), "Ahead" paragraph ("AES-128-GCM open at 16 KB and 1 MB (0.91–0.94)") -->

**How it is tested.** Forgeries of every kind at 16 lengths and three key sizes, and every Wycheproof vector with its
tag forged, must leave the buffer byte for byte as it was.<!-- src: Bytes/Benchmarks/RESULTS.md "Crypto cleanup (2026-11-19)", bullet "AES-GCM open in one pass" -->
A restore that is never exercised is a restore that may not work: the test is what makes the one-pass form safe to ship.

**When not to.** The one-pass form is not for a buffer another thread may read during the call. The hardware build has
no check-first mode at 128 bytes and up, so in that case decrypt a copy, or into a buffer nothing else can read until
`open` returns.

#### 3.2.4 Short messages and tails

**The problem.** At the start of the 2026-11-28 work, short AEAD messages ran one block at a time: the general
`encrypt`, the counter's layout switch, and a GHASH multiply and reduction per block, about 350 instructions a block
against BoringSSL's ~70. A 64-byte seal took 2,867 instructions against BoringSSL's 1,037.<!-- src: CryptoComparison/RESULTS.md "2026-11-28: the starting point (baseline `cmp-before-optimized`…)" (M1 Max), Behind table row "AES-GCM 0–1,373 B" ("64 B: 2,867 / 1,037") and "Where the gaps come from", bullet "Short AEAD messages" -->
Every message has such a tail: its last fewer-than-128 bytes.

**The technique** (phase 6 of the performance plan, M1 Max):

- **J₀ from two loads** (`AESGCM.j0`): the nonce's eight and four bytes and the constant 1, with no byte loop.
- **One interleaved AES pass for J₀ and the tail.** E(K, J₀), which masks the tag, and the tail's counter blocks are
  encrypted together by `AES.encryptBlocks`, which applies each round to all of them before the next: independent chains,
  as in §3.1. `tailKeystream` picks the smallest pass of 2, 4, 6, or 9 blocks that fits; nine is J₀ and the eight blocks of
  a 127-byte tail.
- **The tail's GHASH aggregated.** The tail's blocks and the lengths block are multiplied against Hᵏ … H¹ and reduced once
  (`absorbTail`, `absorbAggregated`). Eight tail blocks and the lengths block are nine, which is why `AESGCM.init` keeps
  nine powers of H. The AAD's remainder is hashed the same way.
- **A partial block by overlapping loads.** `loadPaddedWords` reads 1 to 15 bytes without reading past them: two
  overlapping 8-byte loads for 8 or more, two 4-byte loads for 4 to 7, bytes below that, each shifted into place. The
  earlier code inserted bytes into a vector one at a time, a chain of dependent lane inserts: a 13-byte TLS header cost
  more than a block's GHASH. One to three bytes take no loop either: the first, the middle, and the last byte, ORed into
  place (they coincide for one and two bytes). One bounds check covers all the loads; checked, each cost four
  instructions.<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift, doc comment of loadPaddedWords ("Inserting the bytes into a vector one at a time was a chain of dependent lane inserts: a 13-byte TLS header cost more than a block's GHASH"; "One bounds check for all the loads (each checked load cost four instructions)"), the 1-to-3-byte branch; LESSONS.md "Inserting bytes into a vector one at a time is a dependent chain" -->
The rest of the tail path (the M3 Ultra pass, measured in instructions per call):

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
  guard band of bytes in an array, compared after the call, can't see it. `GuardPageTests` seals and opens in place flush
  against an inaccessible page on either side (`mmap`, `PROT_NONE`): messages of 0 to 300 bytes for AES-GCM (128-, 192-,
  and 256-bit keys) and 0 to 600 bytes for ChaCha20-Poly1305, each with a fixed list of AAD lengths. Counter mode has its
  own test, in place and out of place, over three pieces and three counter layouts. The test died on an over-read that every
  result check passed.<!-- src: Bytes/Tests/BytesCryptoTests/GuardPageTests.swift header, `checkAtPageEdges` calls (`lengths: 0...300`, `0...600`, `aadLengths:` lists) and the counter-mode test; LESSONS.md "A benchmark pass on the M3 Ultra" ("Guard pages (`mmap`, `PROT_NONE` either side) catch over-reads a guard band in an array can't … gave correct results and died only there") -->

```swift
// loadPaddedWords (Bytes/Sources/BytesCrypto/AESGCM.swift), abridged to the 8-to-15-byte case
precondition(offset >= 0 && count >= 1 && count <= bytes.byteCount &- offset, "A partial block past the bytes")
// Unsafe (each load): unchecked. Safe: every load is within the `count` bytes from `offset`, checked above.
low = UInt64(littleEndian: unsafe bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: UInt64.self))
// Bytes count − 8 … count − 1; the first 16 − count of them are low's again, shifted out.
let last = UInt64(littleEndian: unsafe bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: offset &+ count &- 8, as: UInt64.self))
high = count == 8 ? 0 : last &>> UInt64(truncatingIfNeeded: 8 &* (16 &- count))
```

Overlapping loads are the same idea as [OPTIMIZATION.md's odd widths](OPTIMIZATION.md#odd-widths-from-overlapping-loads),
applied to a block's padding. Poly1305 uses the same function for its last block.

**Measured** (M1 Max, `CryptoComparison` phase 6, time a message, best other BoringSSL):

| Row | Before | Bytes | BoringSSL | Ratio |
|---|---:|---:|---:|---:|
| AES-128-GCM seal 0 / 16 / 64 B | 0.108–0.29 µs | 0.104 / 0.114 / 0.155 µs | 0.046 / 0.057 / 0.063 µs | 2.0–2.5 |
| AES-128-GCM seal 1,350 / 1,373 B | 0.82 µs | 0.416 / 0.432 µs | 0.262 / 0.269 µs | 1.59 / 1.61 |
| AES-128-GCM open 1,350 / 1,373 B | | 0.365 / 0.392 µs | 0.287 / 0.297 µs | 1.27 / 1.32 |
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 6, the AEADs (baseline `cmp-phase6-aead`)" (M1 Max), rows "AES-128-GCM seal 0 / 16 / 64 B", "seal 1,350 / 1,373 B", "open 1,350 / 1,373 B" -->

The 64-byte seal halved, from 0.29 to 0.155 µs, and 1,350 bytes went from 0.82 to 0.42 µs; 1 MB and 16 KB did not
change.<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 6, the AEADs" (M1 Max) -->
In the final run, AES-GCM at 0 to 64 bytes takes 102–169 ns against BoringSSL's 45–68 (1.8 to 2.6 times), and 1,350
bytes 369–481 ns against 271–320.<!-- src: CryptoComparison/RESULTS.md "the final run" (M1 Max), Behind table rows "AES-GCM 0–64 B" and "AES-GCM 1,350 B" -->
Phase 6's record read what was left as mispredicted loop exits: `Tools/counters` found 12.8% of cycles discarded, the
AAD's loops and the tail's running different trip counts from call to call.<!-- src: CryptoComparison/RESULTS.md "phase 6" ("What's left below 64 bytes is mispredicted loop exits (12.8% of cycles discarded): the AAD's and the tail's loops run different trip counts"); LESSONS.md "At short sizes, the shortest chain wins, not the fewest instructions" -->
Round 2 found most of the rest somewhere the counters had not pointed: in copies of the round keys and the powers of H,
made by every pass of this path (3.2.5).

The stores, the registers, and the counters together (M3 Ultra, instructions per call, `Bytes` rows before and after):
AES-GCM at 16 to 64 bytes, and at 1,373 bytes (a tail), retire 4 to 10% fewer; at 0 and 1,350 bytes, 2 to 4% fewer.
CTR, ChaCha20-Poly1305, scrypt, RSA, and the hashes stay within ±0.3%. In wall time against BoringSSL (Bytes ÷ BoringSSL,
a loaded machine, so rough): AES-GCM open from 64 to 1,373 bytes is level, 1.00 to 1.05, and seal from 16 to 1,373 bytes
is 1.18 to 1.34.<!-- src: CryptoComparison/RESULTS.md "2026-12-05: the M3 Ultra benchmark pass" (M3 Ultra; instruction table rows "AES-GCM 16–64 B, and 1,373 B (a tail)" −4 to −10%, "AES-GCM 0 B and 1,350 B" −2 to −4%, "CTR, ChaCha20-Poly1305, scrypt, RSA, hashes" within ±0.3%; "AES-GCM open of 64 B–1,373 B matches BoringSSL (1.00–1.05); seal of 16 B–1,373 B is still 1.18–1.34 of it"; "wall times below are rough (one loaded run)") -->

**When not to.** This is the only path under 128 bytes; there is nothing to choose. The lesson that carries over: at
short sizes, look for chains, mispredicted exits, and memory traffic in the listing before counting instructions
([FOUNDATIONS §1.5](FOUNDATIONS.md#15-branches-prediction-and-mispredicts)).

#### 3.2.5 Round keys and powers at constant indices (round 2, 2026-11-29)

**The problem.** The short path of 3.2.4 ran `AES.encryptBlocks` over a loop of rounds, reading `roundKeys[round]`, and
`absorbAggregated` over a loop of blocks, reading `powers[count − 1 − index]` and `powerSums[…]`. Both are stored
`InlineArray`s indexed by a variable. In the release object of 2026-11-28 that copied the whole round-key array to the
stack around every round (7 `ldp` and 7 `stp` a round) and both power tables for every block hashed (17 `ldp`, 16
`stp` a block): about 320 extra loads and stores on a 64-byte seal. `AES.encrypt(_:)`, which counter mode's last blocks
used (§3.1), did the same.<!-- src: Bytes/Sources/BytesCrypto/AES.swift, doc comment of encryptBlocks ("indexing the stored `InlineArray` with the loop's variable copied the whole array to the stack around every round (7 `ldp` and 7 `stp` a round, in the release object of 2026-11-28)"); AESGCM.swift, doc comment of absorbAggregated ("copied both to the stack for every block hashed (17 `ldp`, 16 `stp` a block in the release object of 2026-11-28)"); CryptoComparison/RESULTS.md "Round 2 in detail", step 1 ("about 320 extra loads and stores on a 64-byte seal") -->

**Why the compiler behaves so.** A variable index into an `InlineArray` stored in a struct is an access LLVM does not
turn into a register pick: here it copied the whole array to the stack (the `ldp`/`stp` pairs) and loaded the element
from the copy. Each copy's loads then wait on its own stores, so the cost is store-to-load forwarding on every round, far more cycles than the extra
instructions suggest. Two obvious fixes do not work: a local copy (`let keys = roundKeys`) is merged back by LLVM, and
going through the array's `span` copies the whole struct with `memcpy`. Only constant indices remove the copies.<!-- src: LESSONS.md "A stored `InlineArray` indexed by a variable is copied to the stack for the access" (2026-11-29); CryptoComparison/RESULTS.md "Round 2 in detail", step 1 ("Only constant indices remove them") -->
`batches12` (§3.1) had found the same and been written around it.

**The technique.** Read the table at constant indices, and switch on the count once:

```swift
// AES.encryptBlocks (Bytes/Sources/BytesCrypto/AES.swift)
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

`encrypt(_:)` is now a one-block pass of `encryptBlocks`. For GHASH, `absorbAggregated` switches on the block count into
`aggregate(_:hash:of:)`, an `@inline(__always)` function whose loop has a constant trip count where it is inlined, so
every `powers[count − 1 − index]` is a constant index:

```swift
// AESGCM.absorbAggregated (Bytes/Sources/BytesCrypto/AESGCM.swift)
switch count {
case 1: aggregate(blocks, hash: hash, of: 1)
case 2: aggregate(blocks, hash: hash, of: 2)
…
default: aggregate(blocks, hash: hash, of: 9)
}
```

In the round-2 object, the seal's keystream pass loads the round keys once, at fixed offsets from `self`, and its
rounds run on registers with no store between them:

```asm
// listings/r2-gcm-seal.txt (AESGCM.seal(_:nonce:authenticating:), listings/BytesCrypto-r2.o,
// the release object after round 2)
// x20 = self (the AESGCM value, which holds the round-key schedule); v30 = J₀ (the first counter block's state),
// v0 = the second counter block's state; v5, v6, v7, v16-v19, v4, v3, v2, v1 = the eleven round keys (AES-128).
// ldp loads two registers from consecutive addresses; [x20, #0x20] is the address x20 + 0x20 (no register changes).
9624: ldp        q5, q6, [x20]             // round keys 0 and 1: 32 bytes from the start of the schedule
9628: ldp        q7, q16, [x20, #0x20]     // keys 2 and 3, at constant offsets from self
962c: ldp        q17, q18, [x20, #0x40]    // keys 4 and 5
9630: ldp        q19, q4, [x20, #0x60]     // keys 6 and 7
9634: ldp        q3, q2, [x20, #0x80]      // keys 8 and 9
9638: ldr        q1, [x20, #0xa0]          // key 10, the last
963c: ldr        x9, [x20, #0xf0]          // a 64-bit field of self, loaded into a general register (x9)
9640: aese.16b   v30, v5                   // block J₀, round 1: AddRoundKey, SubBytes, ShiftRows
9644: aesmc.16b  v30, v30                  // MixColumns
9648: aese.16b   v0, v5                    // the other block, round 1: the same key, an independent chain
964c: aesmc.16b  v0, v0                    // its MixColumns
9650: aese.16b   v30, v6                   // J₀, round 2, with key 1
9654: aesmc.16b  v30, v30                  // its MixColumns; the rounds go on with no store to the stack between
```
<!-- src: listings/r2-gcm-seal.txt, 0x9624–0x9654 (the two-block pass: J₀ in v30 and one counter block in v0); listings/README.md "Round 2" -->

`seal` now calls only `absorb`, `absorbTail`, and `sealBatches`; `absorbTail` itself went out of line (its body grew
past the inliner's limit), one call a message.<!-- src: Tools/calls listings/BytesCrypto-r2.o 'AESGCM\.seal\(_:nonce:authenticating:\)' (FILE form): calls to AESGCM.absorb(_:into:), AESGCM.absorbTail(_:hash:aadByteCount:messageByteCount:), AESGCM.sealBatches(_:count:counter:hash:), ___stack_chk_fail; CryptoComparison/RESULTS.md "Round 2 in detail", step 1 -->

**Measured** (M1 Max). `CryptoTiming`, per operation, alternated with the binary from before round 2:

| Operation | Instructions before → after | Cycles before → after |
|---|---:|---:|
| `gcm-seal-0` (an empty message) | 850 → 546 | 255 → 100 |
| `gcm-seal-64` (AES-128-GCM, 64 bytes) | 1,238 → 769 | 411 → 141 |
| `gcm-seal-1350` | 5,316 → 4,802 | 1,245 → 983 |
<!-- src: CryptoComparison/RESULTS.md "Round 2 in detail", CryptoTiming table, rows gcm-seal-0, gcm-seal-64, gcm-seal-1350 (M1 Max, idle, 20,000 iterations; "after" is the tree after step 4, so these include round 2's later steps, none of which touch GCM's path) -->

At 64 bytes, instructions fell 38% and cycles 66%: the copies cost far more in cycles than in instructions.<!-- src: LESSONS.md "A stored `InlineArray` indexed by a variable is copied to the stack for the access" ("a 64-byte GCM seal: −38% instructions, −66% cycles") -->
In `CryptoComparison` (M1 Max, p50; time a message):

| Row | Final run | Round 2 | BoringSSL (round 2) | Bytes ÷ BoringSSL |
|---|---:|---:|---:|---:|
| AES-128-GCM seal 0 / 16 / 64 B | 102 / 114 / 154 ns | 67 / 80 / 82 ns | 46 / 58 / 62 ns | 1.46 / 1.38 / 1.32 |
| AES-128-GCM open 0 / 16 / 64 B | 107 / 112 / 153 ns | 70 / 71 / 71 ns | 54 / 64 / 65 ns | 1.30 / 1.11 / 1.09 |
| AES-256-GCM seal 0 / 64 B | 118 / 169 ns | 65 / 86 ns | 45 / 67 ns | 1.44 / 1.28 |
| AES-256-GCM open 0 / 64 B | 122 / 167 ns | 67 / 72 ns | 54 / 67 ns | 1.24 / 1.07 |
| AES-128-GCM seal / open 1,350 B | 445 / 369 ns | 354 / 287 ns | 259 / 288 ns | 1.37 / 1.00 |
| AES-256-GCM seal / open 1,350 B | 469 / 426 ns | 381 / 322 ns | 300 / 313 ns | 1.27 / 1.03 |
<!-- src: CryptoComparison/RESULTS.md "2026-11-29: round 2 (baseline `cmp-round2-optimized`…)" (M1 Max), table (the final run's values from `cmp-final-optimized` as that table gives them) -->

**What is left.** Open is now level with BoringSSL or near it at every short size; seal is still 1.27 to 1.46 times
BoringSSL from 0 to 1,373 bytes. Seal and open share the keystream pass and the aggregated GHASH, so the gap is seal's
own fixed cost, and its cause has not been found.<!-- src: CryptoComparison/RESULTS.md "2026-11-29: round 2", "What's left, with the cause known", first bullet ("AES-GCM seal at 0–1,373 B (1.27–1.46×). Open is level or near it at the same sizes, so the gap is seal's own fixed cost; not yet found") -->
One lead is in the listing: the cases for 7 to 9 blocks of `absorbAggregated` (tails of 81 to 127 bytes with their
lengths block) still copy the 9-entry tables to the stack (`stp q…, [x10 … x13, …]`); the smaller cases do not. (Fixed
2026-12-21: `aggregate`'s steps are written out, so no block count depends on LLVM unrolling a loop; a 1,350-byte seal
is 0.87 times BoringSSL's time.<!-- src: Bytes/Benchmarks/RESULTS.md "AES-GCM's tail: nine steps written out, not a loop" -->) For the
empty message's one block, the powers come straight from `self` at constant offsets:

```asm
// listings/r2-gcm-absorb-tail.txt (AESGCM.absorbTail, BytesCrypto-r2.o): the lengths block alone
// x20 = self, which holds the precomputed powers of H; v0 = the lengths block, the only one absorbed here.
// d1, d2 are the low 64-bit halves of v1, v2: a d register is the bottom half of a v register.
// The point to see: every table read is [x20, #constant], with no index register and no copy to the stack.
dae8: ldp        d1, d2, [x20, #0x110]  // two 64-bit values of the key's tables, at constant offsets from self
daec: pmull.1q   v0, v0, v1             // 64 × 64 -> 128-bit carry-less product against H
daf0: fmov       x8, d0                 // the product's low 64 bits into a general register
daf4: fmov       d1, x9                 // another operand (x9) into a vector register, ready for the next product
daf8: pmull.1q   v1, v1, v2             // second product, against the value loaded into v2
dafc: fmov       d2, x10                // the next operand (x10) into v2
db00: ldr        d3, [x20, #0x1a0]      // 64 bits of another power, again at a constant offset from self
```
<!-- src: listings/r2-gcm-absorb-tail.txt, 0xdae8–0xdb00 (the empty-ciphertext case) and the `stp q…, [x10…x13, …]` stores at 0xe2b8–0xe370, 0xe514–0xe5cc, 0xe764–0xe81c; listings/README.md "Round 2" ("the cases for 7–9 blocks still copy the 9-entry tables to the stack …, the smaller ones don't (a remaining lead)") -->

**When not to.** A table read once, outside any loop, costs one copy at most: the constant-index form pays where the
read sits inside a loop over rounds or blocks. And the `switch` grows code by one specialization per case, so it suits
small, fixed counts: three key sizes, nine block counts. The check is in the listing: `ldp`/`stp` pairs of q-registers
around each round mean the table is going through memory.

#### 3.2.6 The key schedule's SubWord on `aese`

ARM has no key-expansion instruction, but the key schedule's SubWord (each byte of a word through the S-box) is what `aese`
computes. With the instructions, `AES.subWord` puts the word in all four columns of a register and runs `aese` with a zero
round key: SubBytes on every byte, and ShiftRows, which moves bytes between columns, changes nothing when the columns are
equal. That is about ten instructions a word, against about 600 for the arithmetic S-box (the field inversion and affine map on
sixteen lanes, constant time), which makes a 128-bit key's schedule 7,269 instructions. Portable builds use the
arithmetic S-box here, where `aese` doesn't exist.<!-- src: Bytes/Sources/BytesCrypto/AES.swift subWord doc comment ("About ten instructions a word; the arithmetic S-box below took about 600 (a 128-bit key schedule 7,269 instructions)") and the file header; CryptoComparison/RESULTS.md "2026-12-05: the M3 Ultra benchmark pass" ("the AES key schedule's SubWord on `aese`") -->

### 3.3 ChaCha20: eight blocks across lanes, and the three short paths

#### The problem

A ChaCha20 quarter round is twelve dependent steps: add, XOR, rotate, four times
([CRYPTO-FOUNDATIONS §4.4](CRYPTO-FOUNDATIONS.md#44-chacha20-add-rotate-xor)). A block's four column quarter rounds are
independent of each other, and so are its four diagonal ones, but every block is independent of every other. Four
blocks in `SIMD4<UInt32>` lanes give four chains, which kept the vector pipes half busy.<!-- src: Bytes/Benchmarks/RESULTS.md "ChaCha20-Poly1305 against CryptoKit (µs per iteration; `pipe-1` → `final-1`)" (2026-11-15 section, M3 Ultra), first bullet ("four blocks are four dependent quarter-round chains and leave half the vector pipes idle") -->

#### The technique

One block per lane, sixteen state-word vectors, and eight lanes. `ChaCha20.xor` holds word w of blocks 0 to 7 in one
`SIMD8<UInt32>` (two registers), so each step of the quarter round is one vector instruction for all eight blocks, and
the sixteen words fill all 32 vector registers. The constants and the key are splatted again at the end of the rounds
instead of being kept in registers:

```swift
// ChaCha20.xor (Bytes/Sources/BytesCrypto/ChaCha20Poly1305.swift): the eight-block loop's start and its first steps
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
left, under 256 bytes, one more four-block pass (`blocks4`). `Bytes/codegen-gates.tsv` requires `add`, `eor`, `usra`,
and `rev32` in `ChaCha20.xor`'s vector loops and forbids calls.<!-- src: Bytes/codegen-gates.tsv, row "ChaCha20\.xor\(	vector128,add,eor,usra,rev32	bl,blr" (CryptoComparison/codegen.txt's until 2026-12-21) -->

The four-block pass in the machine code, one quarter round on four blocks interleaved with the start of the next:

```asm
// listings/chacha-seal.txt, ChaCha20Poly1305.seal(_:nonce:authenticating:), loop 5
// (the four-block pass, 122 instructions a double round)
// Each v register holds one of ChaCha20's 16 state words for four blocks at once (four 32-bit lanes, suffix .4s),
// so one instruction advances all four blocks. The ARX steps, as the listing shows them:
//   add.4s: a += b      eor.16b: d ^= a (bitwise, so the lane width does not matter)      rotation left by n:
//   shl.4s #n then usra.4s #(32 - n) (shift left, then shift right and accumulate: the two halves ORed together),
//   except the rotation by 16, which is one rev32.8h (swap the two 16-bit halves of each 32-bit lane).
// The compiler interleaves two quarter rounds, so the registers do not follow one quarter round in order.
146b4: add.4s     v28, v28, v8         // a += b on four blocks (the start of the interleaved next quarter round)
146b8: add.4s     v30, v30, v21        // the same step of another quarter round
146bc: add.4s     v9, v9, v27          // and another
146c0: add.4s     v10, v10, v22        // and another
146c4: eor.16b    v29, v9, v29         // d ^= a
146c8: rev32.8h   v29, v29             // d <<<= 16: swap the 16-bit halves of every 32-bit lane
146cc: add.4s     v24, v29, v24        // c += d
146d0: eor.16b    v26, v30, v26        // d ^= a, for the other quarter round
146d4: rev32.8h   v11, v26             // its rotation by 16, written to a new register
146d8: add.4s     v12, v11, v31        // its c += d
146dc: eor.16b    v26, v24, v27        // b ^= c
146e0: shl.4s     v27, v26, #0xc       // b <<<= 12, first half: shift left by 12 (0xc)
146e4: usra.4s    v27, v26, #0x14      // second half: shift right by 20 (0x14) and add in; together a rotation
146e8: add.4s     v9, v27, v9          // a += b
146ec: eor.16b    v26, v9, v29         // d ^= a
146f0: shl.4s     v29, v26, #0x8       // d <<<= 8: shift left by 8
146f4: usra.4s    v29, v26, #0x18      // and shift right by 24 (0x18), accumulating
146f8: add.4s     v24, v29, v24        // c += d
146fc: eor.16b    v27, v24, v27        // b ^= c
14700: shl.4s     v26, v27, #0x7       // b <<<= 7: shift left by 7
14704: usra.4s    v26, v27, #0x19      // and shift right by 25 (0x19), accumulating
```

The eight-block double round is 264 instructions in today's object: 64 `add.4s`, 64 `eor.16b`, 48 `shl.4s`, 48
`usra.4s`, and 16 `rev32.8h`, twice the four-block pass's work, and 24 others, 17 of them stack loads and stores: with
the state in all 32 registers, the temporaries of the rotations do not all fit, and the record notes the loop's
spills.<!-- src: Tools/loops listings/BytesCrypto.o 'ChaCha20\.(seal|keyBlock)' (FILE form, no build): "static ChaCha20.seal(_:key:counter:nonce:mac:)" loop 3, 264 instructions, "64 add.4s, 64 eor.16b, 48 shl.4s, 48 usra.4s, 16 rev32.8h, 5 str, 3 ldr, 3 ldur, 3 mov.16b, 3 stur, 2 ldp, 1 add, 1 b.ne, 1 cbnz, 1 cmp, 1 stp"; listings/chacha-seal.txt loop 5, 122 instructions; Bytes/Benchmarks/RESULTS.md "ChaCha20-Poly1305, stitched" ("with the same spills") -->
The lane layout and the transpose are drawn in [CRYPTO-FOUNDATIONS §4.4](CRYPTO-FOUNDATIONS.md#44-chacha20-add-rotate-xor)
(figure `cf-chacha`) and [§8.5](CRYPTO-FOUNDATIONS.md#85-neon-for-arx-chacha20-across-lanes).

#### Measured

Four blocks to eight took sealing 1 MB from 1.00 to 1.34 GB/s (M3 Ultra, a harness of the 2026-11-15 work, not a
benchmark baseline).<!-- src: Bytes/Benchmarks/RESULTS.md "ChaCha20-Poly1305 against CryptoKit (µs per iteration; `pipe-1` → `final-1`)" (2026-11-15 section, M3 Ultra), first bullet ("ChaCha20 eight blocks at a time (`SIMD8<UInt32>`, all 32 NEON registers …) 1.00 → 1.34") -->

**Rejected: ChaCha20's rotate by 8 as `tbl`.** A byte shuffle is one instruction where `shl` + `usra` is two. But the
eight-block state already fills the 32 registers, so the shuffle's index vector was rebuilt every round (`dup`,
`mov.b`, `zip1`), and the double round grew from 264 to 323 instructions. Reverted.<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-18, crypto in Swift …" (M3 Ultra), "Tried and reverted: ChaCha20's rotate by 8 as a `tbl` (double round 264 → 323 instructions: the table's register forced spills)"; Bytes/Sources/BytesCrypto/ChaCha20Poly1305.swift, comment before `rotate(_: SIMD8<UInt32>, _:)` ("the shuffle's index vector was rebuilt every round (`dup`, `mov.b`, `zip1`), and the double round grew from 264 to 323 instructions") -->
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

Two observations drove the table:

- **The shortest chain wins at the shortest sizes.** `keyBlock` computes one block in scalar code: four independent
  quarter rounds of 1-cycle operations (98 instructions a double round: 32 `add`, 32 `eor`, 32 `ror`). One block from the
  four-lane vector pass is one chain of 2- and 3-cycle vector operations. For an empty message the scalar block wins; from
  16 bytes on, the vector pass wins, because it also makes the keystream.<!-- src: LESSONS.md "At short sizes, the shortest chain wins, not the fewest instructions"; Tools/loops listings/BytesCrypto.o: "specialized static ChaCha20.keyBlock(key:counter:nonce:)" loop 1, 98 instructions, "32 add, 32 eor, 32 ror" -->
- **One pass for the key and the keystream.** Computed one block at a time in scalar code, a 64-byte seal ran five
  blocks' rounds in series (the `blocks4` doc comment). `blocks4` with counter 0
  makes the Poly1305 key and blocks 1 to 3 in one four-lane pass, enough for 192 bytes.

#### Measured at short sizes

The records give these, each with its harness:

- `keyBlock`'s doc comment: an empty message sealed in 0.183 µs with the scalar key block, 0.295 µs with the key taken
  from a vector pass (the comment does not name the machine).<!-- src: Bytes/Sources/BytesCrypto/ChaCha20Poly1305.swift, doc comment of ChaCha20.keyBlock ("an empty message sealed in 0.183 µs with this, 0.295 with the key from a vector pass") -->
- `CryptoComparison` phase 6 (M1 Max): empty seal 0.183 → 0.12 µs, measured with `CryptoTiming` (BoringSSL 0.209); 64-byte
  seal 0.376 → 0.31 µs (BoringSSL 0.25).<!-- src: CryptoComparison/RESULTS.md "phase 6, the AEADs (baseline `cmp-phase6-aead`)" (M1 Max), rows "ChaCha20-Poly1305 seal 0 B" (0.183 → 0.12 (`CryptoTiming`), BoringSSL 0.209, 0.57) and "seal 64 B" (0.376 → 0.31, 0.25, 1.24) -->
- The plan's phase 6 (M1 Max): a 64-byte seal from 4,874 to 2,350 instructions.<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 6, the AEADs" ("64-byte seal 0.376 → 0.31 µs (BoringSSL 0.25), instructions 4,874 → 2,350") -->

In the final run, ChaCha20-Poly1305 at 16 to 1,373 bytes is 1.03 to 1.38 times BoringSSL (313–1,436 ns against
228–1,232), which the record attributes to the vector passes' latency, and ahead at 0 bytes, 16 KB, and 1 MB (0.67 to
0.90 times the best other).<!-- src: CryptoComparison/RESULTS.md "the final run" (M1 Max), Behind row "ChaCha20-Poly1305 16–1,373 B" and Ahead paragraph ("ChaCha20-Poly1305 at 0 B, 16 KB, and 1 MB (0.67–0.90)") -->

#### The fixed calls inlined (round 2, 2026-11-29)

**The problem.** In the release object of 2026-11-28, `ChaCha20Poly1305.seal` called `Poly1305.blocks(_:)` out of line
three times, although it was marked `@inline(__always)`, and called `Poly1305.lengths` and `Poly1305.tag()` too.
`blocks4`'s nested `place` captured `var blocks`, which cost a `swift_beginAccess` call on every message of 1 to 511
bytes. Each is a fixed cost a message, which at 64 bytes is a large share.<!-- src: Tools/calls listings/BytesCrypto.o 'ChaCha20Poly1305\.seal\(_:nonce:authenticating:\)' (the 2026-11-28 object): call 3 Poly1305.blocks(_:), call 2 Poly1305.lengths(aad:ciphertext:), call 1 Poly1305.tag(), call 2 _swift_beginAccess; CryptoComparison/RESULTS.md "Round 2 in detail", "Step 3, ChaCha20-Poly1305's fixed costs" -->

**Why.** `@inline(__always)` is a hint the SIL inliner may decline when the caller has grown past its limit; it
declined it three times in one function. A nested function that captures a `var` makes the variable an access the
compiler checks dynamically.<!-- src: LESSONS.md "`@inline(__always)` on a function a caller grew past was ignored three times in one function" (2026-11-29) -->
[OPTIMIZATION.md §5](OPTIMIZATION.md#5-inlining-and-specialization) has the inliner's limits.

**The technique.** `Poly1305.blocks` is `@inline(always)`, which is not a hint, and its capturing nested `process` is
gone (it calls the static `absorb` with the locals); `lengths` and `tag` are `@inline(__always)`; `place` is a static
function taking the array `inout`:

```swift
// Poly1305.blocks (Bytes/Sources/BytesCrypto/ChaCha20Poly1305.swift)
/// `@inline(always)`: with `@inline(__always)` the SIL inliner left three calls to it in `ChaCha20Poly1305.seal`
/// (the release object of 2026-11-28), a fixed cost on every short message.
@inline(always)
mutating func blocks(_ data: RawSpan) {
```

In the round-2 object (`listings/BytesCrypto-r2.o`, built before §3.4's carry change), `seal` calls no Poly1305
function and no `swift_beginAccess`: its only calls are `keyBlock`,
`ChaCha20.seal`, `ChaCha20.xor`, and the stack guard, and the 43-instruction Poly1305 loop appears in it four times,
inlined.<!-- src: Tools/calls listings/BytesCrypto-r2.o 'ChaCha20Poly1305\.(seal|open)\(_:nonce:authenticating:' (FILE form): seal calls ___stack_chk_fail, specialized static ChaCha20.keyBlock, static ChaCha20.seal, static ChaCha20.xor; Tools/loops listings/BytesCrypto-r2.o 'ChaCha20Poly1305\.seal\(_:nonce:authenticating:\)': loops 2, 3, 6, 10, 43 instructions each, "6 mul, 4 umulh" -->

**Measured** (M1 Max). `CryptoTiming`, alternated with the binary from before round 2:

| Operation | Instructions before → after | Cycles before → after |
|---|---:|---:|
| `chacha-seal-0` | 1,520 → 1,441 | 376 → 364 |
| `chacha-seal-64` | 2,356 → 2,097 | 980 → 912 (−7%) |
| `chacha-seal-1350` | 13,957 → 13,707 | 4,432 → 4,354 |
<!-- src: CryptoComparison/RESULTS.md "Round 2 in detail", CryptoTiming table, rows chacha-seal-0, chacha-seal-64, chacha-seal-1350 (M1 Max, idle, 20,000 iterations) -->

In `CryptoComparison` (M1 Max, p50), baseline `cmp-round2-chacha`: round 2's code with Poly1305's carry change of §3.4
("Carries that became branches"), time a message:

| Row | Bytes | BoringSSL | Bytes ÷ BoringSSL |
|---|---:|---:|---:|
| ChaCha20-Poly1305 seal 0 / 16 / 64 B | 157 / 278 / 305 ns | 209 / 221 / 258 ns | 0.75 / 1.26 / 1.18 |
| ChaCha20-Poly1305 seal 1,350 / 1,373 B | 1,358 / 1,371 ns | 1,034 / 1,042 ns | 1.31 / 1.32 |
| ChaCha20-Poly1305 open 0 / 16 / 64 B | 136 / 284 / 311 ns | 223 / 237 / 252 ns | 0.61 / 1.20 / 1.23 |
| ChaCha20-Poly1305 open 1,350 / 1,373 B | 1,200 / 1,214 ns | 1,190 / 1,204 ns | 1.01 / 1.01 |
<!-- src: CryptoComparison/RESULTS.md "2026-11-29: round 2 …", paragraph "Poly1305's carries without branches" ("baseline `cmp-round2-chacha`, this run; Bytes ÷ BoringSSL: seal 0 / 16 / 64 / 1,350 B 0.75 / 1.26 / 1.18 / 1.31 (157 / 278 / 305 / 1,358 ns), open 0.61 / 1.20 / 1.23 / 1.01"); every cell read with Tools/bench-table CryptoComparison --metric 'Time \(wall clock\)' --filter '^ChaCha20-Poly1305 (seal|open) (0|16|64|1,?350|1,?373) B: (Bytes|BoringSSL)' cmp-round2-chacha (µs, shown here in ns) -->

For comparison, the final run had the 64-byte seal and open at 339 and 360 ns.<!-- src: CryptoComparison/RESULTS.md "2026-11-29: round 2", table row "ChaCha20-Poly1305 seal / open 64 B", column "Final run" -->
The calls were a small share. Seal at 16 to 1,373 bytes is still 1.18 to 1.32 times BoringSSL and open at 16 and 64
bytes 1.20 and 1.23; open at 1,350 bytes is level. The record puts the rest on the four-block vector pass's latency.<!-- src: CryptoComparison/RESULTS.md "2026-11-29: round 2", "What's left, with the cause known" ("ChaCha20-Poly1305 seal at 16–1,373 B (1.18–1.32× after the carry change), and open at 16 and 64 B (1.20, 1.23). Open at 1,350–1,373 B is level (1.01). The four-block vector pass's latency.") -->
**When not to:** `@inline(always)` forces the body into every caller, so keep it for small functions on fixed-cost
paths, and check the result with `Tools/calls`: a declined hint leaves no warning.

#### When not to

More lanes do not help a message with fewer blocks than lanes: below 192 bytes the four-block pass, and for an empty
message the scalar block. The eight-block loop is for 512 bytes and more.

### 3.4 Poly1305: limbs, and stitching with ChaCha20

#### The problem

Poly1305 computes h ← (h + block)·r mod 2¹³⁰ − 5 for each 16-byte block
([CRYPTO-FOUNDATIONS §4.5](CRYPTO-FOUNDATIONS.md#45-poly1305-the-field-2--5)): one chain of multiplications on the
integer units. Run after ChaCha20's vector pass, it leaves the vector pipes idle; run during it, it needs instructions
that interleave with ChaCha20's.

#### Limbs: fewer, wider products

`Poly1305` keeps h in radix 2⁶⁴: two 64-bit limbs and a few bits more (`h0`, `h1`, `h2`), as OpenSSL's 64-bit code
does. A block is four 64 × 64 → 128-bit products and two 64-bit ones. Clamping zeroes r1's two low bits, so the
products that pass 2¹³⁰ fold back exactly as r1 + (r1 >> 2) (`s1`):

```swift
// Poly1305.absorb (Bytes/Sources/BytesCrypto/ChaCha20Poly1305.swift)
// h × r, folding the products past 2^130 back (2^130 ≡ 5).
let d0 = UInt128(a0) &* UInt128(r0) &+ UInt128(b1) &* UInt128(s1)
let d1 = UInt128(a0) &* UInt128(r1) &+ UInt128(b1) &* UInt128(r0) &+ UInt128(h2 &* s1) &+ (d0 &>> 64)
let top = h2 &* r0 &+ UInt64(truncatingIfNeeded: d1 &>> 64)
// Partial reduction: top × 2^128 = (top >> 2) × 2^130 + (top & 3) × 2^128, and 2^130 ≡ 5.
let fold = (top &>> 2) &+ (top & ~3)
```

With 44-bit limbs (poly1305-donna-64) a block took nine 128-bit products. Radix 2⁶⁴ took the loop from 56 to 43
instructions per 16 bytes and sealing 1 MB from 1.34 to 1.50 GB/s (M3 Ultra, harness).<!-- src: Bytes/Benchmarks/RESULTS.md "ChaCha20-Poly1305 against CryptoKit (µs per iteration; `pipe-1` → `final-1`)" (2026-11-15 section, M3 Ultra), first bullet ("Poly1305 in radix 2^64 (OpenSSL's scheme: 4 wide and 2 narrow products per block instead of 9 wide; the loop went from 56 to 43 instructions per 16 bytes) 1.34 → 1.50") -->
Today's `Poly1305.blocks(_:)` loop is still 43 instructions, and so is each copy of it in `ChaCha20Poly1305.seal`
(inlined everywhere since round 2: §3.3, "The fixed calls inlined"): six `mul`, four `umulh`, and the carries in
`adds`/`adc`:

```asm
// listings/chacha-seal.txt, ChaCha20Poly1305.seal(_:nonce:authenticating:), loop 3 (a Poly1305 block), the products
// x12, x13, x11 = the accumulator's limbs h0, h1, h2 (after adding the block); x8 = r0, x10 = r1, x9 = s1.
// A 64 × 64 -> 128-bit product is two instructions: mul gives the low 64 bits, umulh the high 64 bits.
// adds adds and sets the carry flag; adc adds the carry flag in, so an adds/adc pair is a 128-bit addition.
14268: umulh      x17, x12, x8         // high half of h0 × r0
1426c: mul        x0, x12, x8          // low half of h0 × r0
14270: umulh      x1, x13, x9          // high half of h1 × s1
14274: mul        x2, x13, x9          // low half of h1 × s1
14278: adds       x0, x2, x0           // d0 = h0 × r0 + h1 × s1, low words: sets the carry flag
1427c: adc        x17, x1, x17         // high words plus the carry: d0 is now the 128-bit pair x17:x0
14280: umulh      x1, x12, x10         // high half of h0 × r1
14284: mul        x12, x12, x10        // low half of h0 × r1 (overwrites h0, whose last use this is)
14288: umulh      x2, x13, x8          // high half of h1 × r0
1428c: mul        x13, x13, x8         // low half of h1 × r0 (overwrites h1)
14290: adds       x12, x13, x12        // h0 × r1 + h1 × r0, low words, carry set
14294: adc        x13, x2, x1          // high words plus carry: the 128-bit pair x13:x12 (part of d1)
14298: mul        x1, x11, x9          // h2 × s1: only 64 bits are needed (h2 is a few bits), so no umulh
```
<!-- src: listings/chacha-seal.txt, loop 3, 0x14228–0x142d0, 43 instructions, "9 adds, 6 mul, 5 add, 4 umulh, 3 adc, …"; Tools/loops listings/BytesCrypto.o 'Poly1305\.blocks' (FILE form): "Poly1305.blocks(_:)" loop 1, 43 instructions -->

Three smaller choices keep the loop at that size. The accumulator lives in locals inside `blocks(_:)` and the stitched
loop, so it stays in registers. Whole blocks are read through a typed view, `data.chunks(of: InlineArray<16, UInt8>.self)`,
each block two words by `bitCast`, with no check inside a block
([OPTIMIZATION.md, typed spans of blocks](OPTIMIZATION.md#typed-spans-of-blocks-one-bounds-check-for-the-whole-loop)).
The last partial block comes from `loadPaddedWords` (3.2.4).

#### Carries that became branches (a defect, found and fixed in round 2's code review)

**The problem.** The excerpt above is the 2026-11-28 object. Further down the same loop, the partial reduction's
carries are branches:

```asm
// listings/chacha-seal.txt, ChaCha20Poly1305.seal(_:nonce:authenticating:), loop 3, the end of a block
// x12, x13, x11 = the accumulator's limbs h0, h1, h2. adds sets the flags (including carry); a following b.lo
// reads them: "lo" means the carry flag is clear, so b.lo jumps when the addition did NOT carry.
// 0x14228 is the start of the loop (the next block), so the no-carry path loops back from here.
142bc: adds       x12, x0, x12         // h0 += the folded top bits; the carry flag says whether it wrapped
142c0: b.lo       0x14228              // no carry: back to the top of the loop. A branch on secret data
142c4: adds       x13, x13, #0x1       // carry: add 1 to h1 and set the flags again
142c8: b.lo       0x14228              // no second carry: back to the top of the loop
142cc: add        x11, x11, #0x1       // second carry: add 1 to h2
```
<!-- src: listings/chacha-seal.txt, loop 3, 0x142bc–0x142cc (the release object of 2026-11-28, Xcode 27.3, Swift 6.4.4) -->

`adds` adds the folded top bits into the low limb, and `b.lo` jumps on "no carry"; only when a carry occurs does the
code go on to add it into the next limb and, on a second carry, into `h2`. The accumulator h depends on the secret r, so
whether these branches are taken depends on secret state, and so can the code's timing. The round's code review found this in the whole-block loop, where it had been since
before the round, and in three more places where round 2 had inlined `lengths` and `tag`.<!-- src: CryptoComparison/RESULTS.md "2026-11-29: round 2", paragraph "Poly1305's carries without branches" ("the release object branched on carries of the Poly1305 accumulator, which depends on the secret r. The whole-block loop had done so since before this round; the round's inlining of `lengths` and `tag` added three more branches"); CryptoComparison/RESULTS.md "Round 2 in detail", "The code review's fixes" -->
§4 states the rule this broke: no branch on secret data
([§4.1](#41-the-rules-in-the-sources)).

**Why the compiler did it.** The carries were written as `Bool`s turned into integers, `c ? 1 : 0`:

```swift
// Poly1305.absorb, as of 2026-11-28 (Bytes/Sources/BytesCrypto/ChaCha20Poly1305.swift)
let (a0, c0) = h0.addingReportingOverflow(t0)
let (a1, c1) = h1.addingReportingOverflow(t1)
let (b1, c2) = a1.addingReportingOverflow(c0 ? 1 : 0)
h2 &+= 1 &+ (c1 ? 1 : 0) &+ (c2 ? 1 : 0)
…
let (e0, c3) = UInt64(truncatingIfNeeded: d0).addingReportingOverflow(fold)
let (e1, c4) = UInt64(truncatingIfNeeded: d1).addingReportingOverflow(c3 ? 1 : 0)
h2 &+= c4 ? 1 : 0
```

Swift makes no promise about how a `Bool` becomes an integer. LLVM compiled the same source to `cset` (a flag copied
into a register, no branch) in some inlined copies and to `adds; b.lo` in others, depending on the code around each
copy.<!-- src: LESSONS.md "A carry written as a `Bool` can become a branch, depending on where it's inlined" (2026-11-29) -->
A branch the predictor gets right is cheaper than a serial data dependency, so the choice is reasonable for speed and
wrong for a secret.

**The technique.** Take every carry as the top word of a 128-bit sum, so it is data, never a `Bool`:

```swift
// Poly1305.absorb, now (Bytes/Sources/BytesCrypto/ChaCha20Poly1305.swift)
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

`tag()` takes its carries the same way and already selected between h and h − p with a mask. The check is the static
branch list: `Tools/calls --branches` on `ChaCha20Poly1305.seal` and `open` and on `ChaCha20.seal` and `open` now shows
every remaining `b.lo`/`b.hs` testing a length or an offset, none fed by an accumulator's `adds`.<!-- src: Bytes/Sources/BytesCrypto/ChaCha20Poly1305.swift, Poly1305.absorb and tag() (comments: "Every carry here is a 128-bit sum's top word, never a Bool"); CryptoComparison/RESULTS.md "2026-11-29: round 2", paragraph "Poly1305's carries without branches" -->
In the object built after the change, the block step adds the block with `adds`/`adcs`/`adc` and takes the partial
reduction's carries with `adcs` and `cinc`; the only branch is the loop's own:

```asm
// listings/r3-chacha-seal.txt (ChaCha20Poly1305.seal(_:nonce:authenticating:), BytesCrypto-r3.o): a Poly1305 block step
// x13, x12, x11 = the accumulator's limbs h0, h1, h2; x14 = the cursor in the input; x15 = the pad bit (1);
// x23 = blocks left. adds/adcs/adc chain the carry flag through the limbs: the flag is the carry between them.
// adcs is adc that also sets the flags; xzr is the always-zero register, so adcs x12, x12, xzr only adds the carry.
165a0: ldp        x16, x17, [x14, #-0x8]  // the block's two 64-bit words (x14 points 8 bytes into the block)
165a4: adds       x13, x16, x13           // h0 += word 0, setting the carry flag
165a8: adcs       x12, x17, x12           // h1 += word 1 + carry, setting the carry flag again
165ac: adc        x11, x11, x15           // h2 += pad bit + carry
165b0: umulh      x16, x13, x8            // the products with r start (some instructions omitted)
…
165f8: and        x13, x11, #0xfffffffffffffffc  // top bits cleared of the low two (top & ~3)
165fc: add        x13, x13, x11, lsr #2           // plus top >> 2 (the operand's shift is part of the add): the fold
16600: and        x11, x11, #0x3                  // h2 = top & 3: only two bits stay in the top limb
16604: adds       x13, x17, x13                   // h0 = the product's low word + the fold: carry flag set
16608: adcs       x12, x12, xzr                   // h1 += the carry (adding zero plus the flag)
1660c: cinc       x11, x11, hs                    // h2 += 1 if the carry flag is set ("hs": carry set): no branch
16610: add        x14, x14, #0x10                 // advance the cursor by 16 bytes, the next block
16614: subs       x23, x23, #0x1                  // one fewer block; subs sets the flags
16618: b.ne       0x165a0                         // loop while the count is not zero (reads the flags subs set)
```
<!-- src: listings/r3-chacha-seal.txt, 0x165a0–0x165b0 and 0x165f8–0x16618 (the release object after round 2's code review, BytesCrypto-r3.o); listings/README.md, the table after "Round 2" -->

Compare 0x16604–0x1660c with the 2026-11-28 object's `adds; b.lo; adds; b.lo` above. Additions through `UInt128`
compile to `adds`/`adcs`, flags carried from one to the next with no branch.<!-- src: LESSONS.md "Borrows through UInt128's bit 127 compile badly" ("Additions through UInt128 compile fine (`adcs`)") -->

**The cost.** Constant time is not free here. `CryptoTiming` (M1 Max): the empty seal went from 378 to 448 cycles, the
carry chains now serial where predicted branches had let the core run ahead; the 64- and 1,350-byte seals got faster,
894 and 4,273 cycles. In `CryptoComparison`, the empty seal lost 20 ns (137 → 157 ns) and is still ahead of BoringSSL
(0.75).<!-- src: CryptoComparison/RESULTS.md "Round 2 in detail", "The code review's fixes" ("the empty seal +70 cycles, 378 → 448, and 64 and 1,350 bytes faster, 894 and 4,273 cycles"); CryptoComparison/RESULTS.md "2026-11-29: round 2", paragraph "Poly1305's carries without branches" ("The empty seal lost 20 ns (CryptoTiming: 378 → 448 cycles; the carry chains are serial where predicted branches let the core run ahead), and is still ahead"); 137 ns: the same section's table (`cmp-round2-optimized`), 157 ns: `cmp-round2-chacha` -->

**The lesson.** Constant time is a property of the machine code, not of the source. Code that handles secret state
needs its branch list checked in every inlined copy, again whenever its inlining changes: round 2's inlining of
`lengths` and `tag` added three more such branches to `seal` ([§4.5](#45-calls---branches-loops---require--forbid-and-the-codegen-list)).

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
One 512-byte batch, in steps of one double round (schematic). The figure animates it as a data flow: the eight blocks'
state streams into the vector pipes and out through the XOR to the output, while the Poly1305 blocks stream from the
batch's data (the previous batch's ciphertext when sealing, this batch's ciphertext before the XOR overwrites it when
opening) into the integer multiplier and its accumulator h. Stitched, three blocks of Poly1305 move with each double
round; as two passes, the multiplier waits for the whole ChaCha20 pass.

| | Vector pipes | Integer multiplier |
|---|---|---|
| Two passes | ten double rounds and the XOR, then idle | idle, then 32 Poly1305 blocks |
| Stitched | ten double rounds and the XOR | three Poly1305 blocks with each double round, two at the end: 32 |

Sealing hashes the previous batch's ciphertext; opening hashes this batch's before the XOR overwrites it. Measured, 1 MB,
M3 Ultra (`trk-t0` → `trk-final`): 691–764 → 419–421 µs (−40%), 8.77 → 8.64 M instructions; the loop is the
264-instruction double round plus 127 for the Poly1305 blocks (389 in today's object).
<!-- /viz -->
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-17, the proposals pass …" (M3 Ultra), "Results, t0 → final" row "ChaCha20-Poly1305 seal 1 MB, time (interleaved A/B, 3 rounds)" and "ChaCha20-Poly1305, stitched"; today's loop: Tools/loops listings/BytesCrypto.o, "static ChaCha20.seal" loop 2, 389 instructions -->

#### Measured

| Row (M3 Ultra, `trk-t0` → `trk-final`) | Two passes | Stitched | Change |
|---|---|---|---|
| ChaCha20-Poly1305 seal 1 MB, time (interleaved A/B, 3 rounds) | 691–764 µs | 419–421 µs | −40% (1.52 → 2.50 GB/s) |
| ChaCha20-Poly1305 seal 16 KB × 64, time | 717 µs | 433 µs | −40% |
| ChaCha20-Poly1305 seal 1 MB, instructions | 8.77 M | 8.64 M | −1.5% |
| SocketStream protect, TLS records, time | 1,162 µs | 715 µs | −38% |
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-17, the proposals pass … (baselines `trk-t0` … `trk-final` …)" (M3 Ultra), "Results, t0 → final" rows; "ChaCha20-Poly1305, stitched" ("Instructions for 1 MB: 8.77 → 8.64 M; time −40%") -->

The instructions barely moved and the time fell 40%: by instruction counts alone, stitching looked like a failure
([FOUNDATIONS §5.1](FOUNDATIONS.md#51-instructions-cycles-and-time)). On the same machine's `m3-final` baseline, sealing
1 MB takes 443 µs against CryptoKit's 1,241.<!-- src: Tools/bench-table BytesCompression --filter 'ChaCha20-Poly1305 seal 1 MB' m3-final (M3 Ultra): "ChaCha20-Poly1305 seal 1 MB (x1): Bytes" Time 443, ": CryptoKit" Time 1241 (µs) -->
On the M1 Max's final run, ChaCha20-Poly1305 at 16 KB and 1 MB is ahead of every other implementation (with 0 bytes,
0.67 to 0.90 times the best).<!-- src: CryptoComparison/RESULTS.md "the final run" (M1 Max), Ahead paragraph -->

#### When not to

- **NEON Poly1305: not pursued.** Poly1305 in 26-bit limbs across vector lanes would compete with eight-block ChaCha20
  for the vector pipes, while the scalar chain runs in ChaCha20's shadow on units that are otherwise idle.<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-17 …", "Reverted or not done, with the measurement" row "NEON Poly1305" ("would compete with eight-block ChaCha20 for the vector pipes in the stitched loop", "not pursued") -->
- **Below 512 bytes.** The stitched loop's split tail cost 180 instructions more per 64-byte seal, so shorter messages
  take two passes.<!-- src: Bytes/Sources/BytesCrypto/ChaCha20Poly1305.swift, ChaCha20Poly1305.seal ("the stitched path's split tail cost 180 instructions more per 64-byte seal") -->
- **A chain with nothing to stitch it to.** scrypt's Salsa20/8 is one chain with no independent work beside it, and
  there the right form is scalar (§3.7).

Combining Poly1305 across cores, which needs rᴸ and a general product in 26-bit limbs because rᴸ is not clamped, is
[§6](#6-multi-core-parallelciphers-tls-lanes-scrypt-lanes).

### 3.5 SHA: hardware rounds, constants, and the register-assignment limit

#### Hardware rounds

On Apple silicon, `SHA256.compressWithInstructions` (`Bytes/Sources/BytesCrypto/SHA.swift`) runs four rounds per
`sha256h`/`sha256h2` pair and extends the schedule four words per `sha256su0`/`sha256su1`
([CRYPTO-FOUNDATIONS §8.4](CRYPTO-FOUNDATIONS.md#84-sha-instructions); the rounds themselves are
[§5.2](CRYPTO-FOUNDATIONS.md#52-sha-256-schedule-rounds-and-sha-512s-pairing)). SHA-1 has the same shape with
`sha1c`/`sha1p`/`sha1m`/`sha1h`, and SHA-512 with `sha512h`/`sha512h2`, two rounds a pair. The whole block is written
out as sixteen calls of one `@inline(__always)` function:

```swift
// SHA256.compressWithInstructions
@inline(__always) func quad(_ w: SIMD4<UInt32>, _ c: SIMD4<UInt32>) {
    let wk = w &+ c
    let previous = abcd
    abcd = bytes_sha256h(abcd, efgh, wk)
    efgh = bytes_sha256h2(efgh, previous, wk)
}
…
quad(w0, c0); w0 = bytes_sha256su1(bytes_sha256su0(w0, w1), w2, w3)
quad(w1, c1); w1 = bytes_sha256su1(bytes_sha256su0(w1, w2), w3, w0)
```

Two techniques made this loop what it is:

- **Round constants as sixteen vector constants, loaded once.** The function builds `c0` … `c15` from the table before
  the block loop. Built inside the loop from the table, with the schedule's conditional, the loop stayed rolled: 5.5 M
  instructions a megabyte, 2.07 M after (M3 Ultra). A source comment puts the rolled form at 2.8 times CryptoKit's
  instructions.<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-18, crypto in Swift …" (M3 Ultra), "Along the way: … SHA-256 5.5 M → 2.07 M instructions (round constants as vector literals)"; Bytes/Sources/BytesCrypto/SHA.swift, comment in SHA256.compressWithInstructions ("in a loop over the groups, building each from the table and the schedule's conditional kept the loop rolled (2.8x CryptoKit's instructions)") -->
- **Typed blocks.** `SHA.wholeBlocks(_:of:)` views the input as `Span<InlineArray<64, UInt8>>`: one bound for the loop,
  and each block read by `bitCast` with no check inside it. With four or eight checked loads a block, SHA-256's loop was
  126 instructions with 8 compares and 9 branches (a source comment). Today it is 100 instructions with two branches,
  the loop's own.<!-- src: Bytes/Sources/BytesCrypto/SHA.swift, doc comment of SHA.wholeBlocks ("SHA-256's loop was 126 instructions with 8 compares and 9 branches"); listings/sha-instructions.txt, SHA256.compressWithInstructions loop 1, 100 instructions, "… 1 b.ne, 1 cbz, 1 subs" -->

SHA-512 needed one more: **state in structs, not captured variables.** Its first version kept the state and schedule in
variables that `@inline(__always)` nested functions mutated, and they lived in memory behind 12 `swift_beginAccess` calls a
block. Structs with mutating methods, `SHA512Pairs` and `SHA512Window`, fixed it: the loop went from 638 instructions
to 519 ([OPTIMIZATION.md §1](OPTIMIZATION.md#1-keep-hot-state-in-registers) has this example; the record also notes that a loop
condition of whole blocks, `byteCount - offset >= 128`, cost 30 more), and the loop shipped at 489. With the SHA-512 instructions, which the code before used none of, 1 MB went from
38 M to 4.01 M instructions, CryptoKit's 4.34 M (M3 Ultra).<!-- src: Bytes/Benchmarks/RESULTS.md "Crypto cleanup (2026-11-19)" (M3 Ultra; p2crypto-before → p2crypto-after), table row "SHA-512 1 MB: Bytes" (38 M → 4.01 M, CryptoKit 4.34 M) and bullet "SHA-512/384 on ARM's SHA-512 instructions" (489 instructions a block; 12 `swift_beginAccess` calls; 519 / 638) -->
Today's object has 462 instructions in the SHA-512 loop.<!-- src: listings/sha-instructions.txt, SHA512Core.compressWithInstructions loop 1, 462 instructions -->

One quad of today's SHA-256 loop:

```asm
// listings/sha-instructions.txt, SHA256.compressWithInstructions, loop 1
// A quad is four SHA-256 rounds. v8 = the hash state half ABCD, v26 = the other half EFGH (each four 32-bit words);
// v29, v28, v27, v30 = sixteen words of the message schedule, four to a register; v3 = four round constants.
// The q9 and q26 in sha256h are the same registers as v9 and v26 viewed as 128-bit values: that is how the
// instruction's syntax writes them.
b9c08: add.4s       v31, v29, v3     // add the four constants to the four schedule words (the rounds' W + K)
b9c0c: mov.16b      v9, v8           // copy ABCD: sha256h overwrites its first operand, but sha256h2 needs the old one
b9c10: sha256h.4s   q9, q26, v31     // four rounds on the copy: new ABCD in v9
b9c14: sha256h2.4s  q26, q8, v31     // the same rounds' EFGH half, from the old ABCD in v8: new EFGH in v26
b9c18: sha256su0.4s v29, v28         // message schedule, first part: the next four schedule words, into v29
b9c1c: sha256su1.4s v29, v27, v30    // the schedule's second part, completing them
```

#### The limit: which register `sha256h` writes

**The problem.** SHA-256 over 1 MB takes 92.8 cycles a block (`CryptoTiming sha256-1mb`) against about 82 to 83 for the
libraries, with fewer instructions: 100 a block against BoringSSL's 116 (M1 Max).<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 5, the hashes" (M1 Max) -->
In the final run, SHA-1, SHA-224, and SHA-256 at 1 MB are 1.07 to 1.13 times the best other implementation.<!-- src: CryptoComparison/RESULTS.md "the final run" (M1 Max), Behind row "SHA-1/224/256 1 MB (and HMACs)": 455–476 µs against 423–436, 1.07–1.13, "`sha256h`'s register assignment (inline asm)" -->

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
// (TestData/swift-crypto/Sources/CCryptoBoringSSL/gen/bcm/sha256-armv8-apple.S, lines 1084–1086)
// This is assembler source, not a disassembly: the register arrangement is on the operands (v0.16b), the older
// spelling of what the other listings write as a suffix on the mnemonic (`sha256h.4s q0, ...`). The `.long` lines are
// instructions written as raw 32-bit words (for assemblers that predate them); the comment names the instruction.
// v0 = ABCD, v1 = EFGH, v2 = a scratch copy of ABCD, v17 = four schedule words plus round constants.
	orr	v2.16b,v0.16b,v0.16b	// copy ABCD into v2: orr of a register with itself is a register move
.long	0x5e114020	//sha256h v0.16b,v1.16b,v17.4s: four rounds in place, new ABCD overwrites v0
.long	0x5e115041	//sha256h2 v1.16b,v2.16b,v17.4s: the EFGH half from the copy of the old ABCD in v2
```

Here the chain runs from `sha256h` to `sha256h` on `v0`, and the copy into `v2` branches off it.

**Measured.** A C probe that pins BoringSSL's assignment with inline assembly ran 85.1 cycles a block, against 93.4 for
the same C without it (M1 Max). No source order changes LLVM's choice: BoringSSL's instruction order exactly, or
`sha256h2` first, changed nothing. SHA-1 is the same (89 cycles against about 82); SHA-384 and SHA-512 are at parity.<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 5, the hashes" ("A C probe with that assignment pinned by inline assembly: 85.1 cycles a block against 93.4 for the same C without it. Reordering in Swift (BoringSSL's instruction order exactly, or `sha256h2` first) changed nothing. SHA-1 likewise (89 against ~82); SHA-384/512 at parity"); LESSONS.md "A destructive instruction run on a just-copied register costs latency" -->
The records measure the difference between the two assignments; they do not measure the copy's own latency. The fix is
a three-instruction inline-assembly helper in `CBytesCrypto`, and this repository does not write assembly: the plan
leaves it to the user ([§9.2](#92-the-levers-that-exist-and-are-not-pulled)). The source records the same in a comment
before the quads.<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 5, the hashes" ("The fix is a three-instruction inline-assembly helper in CBytesCrypto, which this repository doesn't write: left for the user"); Bytes/Sources/BytesCrypto/SHA.swift, comment before the first `quad` call in SHA256.compressWithInstructions -->

<!-- viz: co-sha-assignment -->
Four quads in each assignment, and the ABCD chain through them.

```asm
// Bytes, as LLVM assigned it (listings/sha-instructions.txt, SHA256.compressWithInstructions, 0xb9c08–0xb9c2c)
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
// BoringSSL (sha256-armv8-apple.S, lines 1077–1086, `.long` words shown by their comments)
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
<!-- src: listings/sha-instructions.txt (0xb9c08–0xb9c2c); TestData/swift-crypto/Sources/CCryptoBoringSSL/gen/bcm/sha256-armv8-apple.S lines 1077–1086 (swift-crypto 5.2.0, fetched by Tools/test-data); cycles: CryptoComparison/RESULTS.md "2026-11-28: phase 5, the hashes" (M1 Max). The comments in both blocks are this document's -->

#### Portable rounds

Without the instructions, the portable builds rename the working variables instead of shifting them: each round of
SHA-256 changes two of eight, so `compressPortably` writes eight rounds at a time with the variables' roles rotated,
the schedule in sixteen words with constant indices; SHA-1 does five at a time. SHA-1 went from 2,163 to 1,858 µs a
megabyte (BoringSSL's portable C 1,542) and SHA-256 from 3,195 to 3,131 (2,904), on the M1 Max.<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 9, the portable builds (portable Bytes against BoringSSL's portable C, `NoAsm`)" (M1 Max), rows "SHA-1 1 MB" and "SHA-256 1 MB"; Bytes/Sources/BytesCrypto/SHA.swift SHA1.compressPortably ("Five rounds at a time with the variables renamed") and SHA256.compressPortably ("Eight rounds at a time with the variables renamed") -->
SHA-512's portable function, five groups of sixteen rounds with the schedule in sixteen locals, is about 2,570
instructions a block against about 4,600 for the rolled loop it replaced (M3 Ultra).<!-- src: Bytes/Benchmarks/RESULTS.md "Crypto cleanup (2026-11-19)" (M3 Ultra), bullet "The portable SHA-512 block function" -->
The portable builds as a whole are [§3.12](#312-the-portable-builds-bitsliced-aes-ghash-by-integer-products-renamed-rounds).

#### When not to

Nothing here is a reason to leave the instructions: they are the fastest SHA on these cores, and the remaining gap is
one register assignment. What is not implemented is the technique that would hide the chain's latency: **multi-buffer
hashing**, several independent messages interleaved so that one message's `sha256h` issues while another's waits. It
needs a batch API, and the plan lists it as not done.<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 8, multi-core" ("Not done: batch hashing across messages and PBKDF2's blocks in parallel") and "Left open after the 2026-11-28 and 2026-11-29 rounds" -->

### 3.6 HMAC, HKDF, PBKDF2: reuse the keyed state

#### The problem

HMAC hashes the key XORed with an inner pad, then the message, then hashes the key with an outer pad and the inner
digest ([CRYPTO-FOUNDATIONS §5.3](CRYPTO-FOUNDATIONS.md#53-hmac)). Keying costs two compressions, one per pad block,
before any message byte. PBKDF2 makes thousands of HMACs under one key, and HKDF's expand makes one per output block.

#### The technique

The hash functions are plain values (`InlineArray`s of words and a count), so a keyed state can be copied. `HMAC.init`
hashes each pad block once and keeps the two states, `inner` and `outer`; a message starts from a copy. PBKDF2 copies
the keyed MAC once per iteration, so an iteration is two compressions when the digest fits in a block:

```swift
// PBKDF2.deriveKey (Bytes/Sources/BytesCrypto/KeyDerivation.swift)
let keyed = HMAC<H>(key: password)
…
for _ in 1..<iterations {
    var next = keyed
    next.update(u.span.bytes.extracting(first: digestByteCount))
    var span = u.mutableSpan
    var bytes = MutableRawSpan(mutating: &span)
    next.finalize(into: &bytes)
    for byte in 0..<digestByteCount {
        t[byte] ^= u[byte]
    }
}
```

`HKDF<H>.Expander` keys the HMAC with the pseudorandom key once and copies it for each `expand(info:into:)`. TLS 1.3's
traffic keys expand the key and the IV from one expander, which saves two compressions a direction.<!-- src: Bytes/Benchmarks/RESULTS.md "Crypto cleanup (2026-11-19)", bullet "`HKDF<H>.Expander`" ("TLS traffic keys expand the key and IV from one expander (two compressions saved per direction)") -->
[CRYPTO-FOUNDATIONS §5.4](CRYPTO-FOUNDATIONS.md#54-hkdf) and [§5.5](CRYPTO-FOUNDATIONS.md#55-pbkdf2) define both.

#### Measured

| Row (M3 Ultra, baseline `m3-final`, p50) | Bytes | CommonCrypto |
|---|---:|---:|
| PBKDF2-HMAC-SHA1 × 1,000, 34 bytes: time | 117 µs | 346 µs |
| PBKDF2-HMAC-SHA1 × 1,000, 34 bytes: instructions | 1.427 M | 2.791 M |
<!-- src: Tools/bench-table BytesCompression --filter PBKDF2 m3-final (M3 Ultra): "PBKDF2-HMAC-SHA1 x1000, 34 bytes: Bytes" Time 117, Instructions 1427000; ": CommonCrypto" Time 346, Instructions 2791000 -->

On the M1 Max's final run, the key-derivation and MAC rows are among those ahead of every other implementation: PBKDF2
0.73 to 0.76 times the best other, HKDF 0.65, HMAC at 64 bytes 0.64 to 0.78.<!-- src: CryptoComparison/RESULTS.md "the final run" (M1 Max), Ahead paragraph ("PBKDF2 (0.73–0.76), scrypt (0.77–0.78), HKDF (0.65), HMAC at 64 B (0.64–0.78)") -->

#### The cost of hygiene

`HMAC.init` clears the padded key with `secureZero` (a store the optimizer keeps; [§4.6](#46-wiping-secrets)) once
it has hashed the two pads. That is a `memset_s` call per HMAC made, about 60 instructions, and it shows where a MAC is
keyed per message (instructions, M1 Max, BytesCompression baselines `cc-hmac-nowipe` → `cc-hmac-wipe-block`):

| Row | Without the wipe | With it | Change |
|---|---:|---:|---:|
| HMAC-SHA256, 64-byte messages, a MAC made per message (16,384 messages) | 21.0 M | 22.0 M | +4.8% |
| HKDF-SHA256, 32 bytes, × 1,000 | 2.43 M | 2.55 M | +5.2% |
| HMAC-SHA256 1 MB; PBKDF2-HMAC-SHA1 × 1,000 | | | unchanged |
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-28, latest: ECDSA signing, RSA-PSS, SHA-224, and constant time checked (M1 Max)", paragraph "HMAC clears its padded key"; Tools/bench-table BytesCompression --metric Instructions --filter 'HMAC|HKDF|PBKDF2' cc-hmac-nowipe cc-hmac-wipe-block: HKDF 2425000 → 2552000 (+5.2%), HMAC-SHA256 64 B (x16384) 21000000 → 22000000 (+4.8%), HMAC-SHA1/SHA256 1 MB and PBKDF2 +0.0% -->

The wipe stayed: the buffer holds the key itself, and TLS's secrets pass through it. Even with it, HMAC-SHA256 over
64-byte messages runs 22.0 M instructions against CryptoKit's 341 M for the same 16,384 messages. Clearing only the 64
bytes of the block that were written, instead of the buffer's 128, saved 10 K of the 137 K: the call is the cost.<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-28, latest", paragraph "HMAC clears its padded key" ("still 15× fewer than CryptoKit's 341 M"; "Clearing only the block (64 of the buffer's 128 bytes) saved 10 K of the 137 K: the call is the cost. Kept: the buffer is the key itself (TLS's secrets go through it)") -->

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
- **The table is not zeroed first.** Zeroing the N × 128 × r bytes cost a pass over them (16 MiB at N = 2¹⁴, r = 8) and
  their page faults up front. Every byte is written before it is read: PBKDF2 writes B, ROMix copies its block into V[0],
  BlockMix writes V[1…N − 1] and X, and Y is written before it is read. The scratch span therefore starts over
  uninitialized bytes, which a `MutableRawSpan` is meant to view only once initialized; that is safe here because nothing
  loads a byte before a store has written it. A test, `keyIndependentOfScratchContents`, derives the same key from
  scratch of zeros, of 0xFF, and of random bytes.<!-- src: Bytes/Sources/BytesCrypto/Scrypt.swift deriveKey (the comment on `buffer`: "Not zeroed first: every byte is written before it's read … `keyIndependentOfScratchContents` derives the same key from zero, 0xFF, and random scratch"); CryptoComparison/RESULTS.md "2026-12-05: the M3 Ultra benchmark pass" ("scrypt's table not zeroed first"; scrypt rows within ±0.3% in instructions; scrypt 0.67–0.73 of the best other in wall time) -->
  The scrypt rows' instruction counts stayed within ±0.3%.
- **Lanes for p.** The p ROMix runs are independent, so they run on up to `lanes` threads
  (`DispatchQueue.concurrentPerform`), each with its own table. For p = 4 and N = 2¹⁴: 70 ms on one lane, 17 ms on four,
  4.1 times, with the same 775 M instructions (M3 Ultra).<!-- src: Bytes/Benchmarks/RESULTS-scrypt-x509.md "Against OpenSSL" (M3 Ultra): "p = 4, N = 2^14: 70 ms on one lane, 17 ms on four (4.1x; same 775 M instructions)" -->
  [§6.6](#66-tls-records-and-scrypt) covers the lanes with the other multi-core forms.
- **Scalar Salsa20/8.** `SalsaState` keeps the sixteen words in general-purpose registers. Each step is two
  instructions, an `add` and an `eor` with a rotated operand, and the four quarter rounds of a round run side by side on
  the integer pipes. Today's loop is 66 instructions a double round: 32 `add`, 32 `eor`, and the loop's two (each
  `eor` takes the rotated operand: `eor …, ror #k`).<!-- src: Tools/loops listings/BytesCrypto.o 'Scrypt\.romix' --forbid mov.s,fmov,ins,umov (FILE form): "specialized static Scrypt.romix(_:table:n:r:)" innermost loops 3, 5, 8, 10: 66 instructions, "32 add, 32 eor, 1 b.ne, 1 subs"; the check prints "ok … forbid [fmov,ins,mov.s,umov]" -->

#### Measured

| ROMix kernel, N = 2¹⁴, r = 8 (M3 Ultra, min of 20) | Time | A Salsa20/8 |
|---|---:|---:|
| Scalar: 16 words in general registers (`add` + `eor …, ror #k` a step) | 16.5 ms | ~127 cycles |
| `SIMD4<UInt32>` diagonals (`add.4s`, `shl` + `usra`, `eor3`, `ext` for the lane rotations) | 49.2 ms | ~380 cycles |
<!-- src: Bytes/Benchmarks/RESULTS-scrypt-x509.md "Salsa20/8: scalar beats vector here" (M3 Ultra), table -->

**Rejected: SIMD4 Salsa20/8.** The vector form compiled to clean `vector128` code, 176 instructions a block with no
lane moves, and ran three times slower: each step is four dependent vector instructions of 2 to 3 cycles, where the
scalar step is two instructions, about 3 cycles (the record: 32 steps × ~3 cycles ≈ 96 cycles, plus the block
boundary, against the ~127 measured). Vectors pay only with four or more independent blocks, p ≥ 4 on one thread, and threads already
give that.<!-- src: Bytes/Benchmarks/RESULTS-scrypt-x509.md "Salsa20/8: scalar beats vector here" (M3 Ultra) ("The vector form compiled cleanly (`Tools/loops`: `vector128`, rounds unrolled, 176 instructions per block, no lane moves) but each step is four dependent vector instructions of 2–3 cycles; the scalar step is two … Vector code would pay only with four or more independent blocks, i.e. p ≥ 4 on one thread; threads already give that"); LESSONS.md "Vectorize independent work, not a dependent chain" -->
This is the opposite case of §3.3 and §3.4, and
[OPTIMIZATION.md tells it as a chain that should not be vectorized](OPTIMIZATION.md#and-the-opposite-a-chain-that-should-not-be-vectorized).

**SLP's trap.** The first scalar version loaded and stored the sixteen words as consecutive `UInt32`s. LLVM's SLP
vectorizer turned the XOR before the rounds and the add after them into vector operations, moving every word between
the register files: 24 `mov.s`/`fmov` a block, on the chain from one block to the next. `SalsaState` now loads and stores
64-bit pairs and splits them with a shift, which keeps them scalar: median 18.2 → 17.1 ms (−6%), the same as compiling
with `-vectorize-slp=false` (17.0 ms), though instructions rose from 181 M to 194 M for the splits (M3 Ultra).<!-- src: Bytes/Benchmarks/RESULTS-scrypt-x509.md "Salsa20/8: scalar beats vector here", last paragraph (M3 Ultra) ("24 `mov.s`/`fmov` per block … median 18.2 → 17.1 ms over 4 interleaved rounds (−6%), the same as compiling with `-vectorize-slp=false` (17.0 ms), though instructions rose 181 M → 194 M") -->
`Tools/loops … romix --forbid mov.s,fmov,ins,umov` keeps it so; today's object passes.
[FOUNDATIONS §4.10](FOUNDATIONS.md#410-the-two-vectorizers-and-their-remarks) explains the two vectorizers.

Against OpenSSL 4.1.0 through Python's `hashlib.scrypt`, N = 2¹⁴, r = 8, p = 1 takes 17.0 ms against 25.6 (OpenSSL 1.51
times as long), and the ratio holds to N = 2²⁰ (1.50 to 1.53) (M3 Ultra).<!-- src: Bytes/Benchmarks/RESULTS-scrypt-x509.md "Against OpenSSL" (M3 Ultra), table, rows N = 2^14 … 2^20, column "Bytes vs hashlib" -->
On the M1 Max's final run, scrypt is 0.77 to 0.78 times the best other implementation.<!-- src: CryptoComparison/RESULTS.md "the final run" (M1 Max), Ahead paragraph ("scrypt (0.77–0.78)") -->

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
is implemented here.

### 3.8 P-256: a field in C, a comb, masked selection, signed windows

P-256 is where BytesCrypto was furthest behind BoringSSL when the comparison began: key generation 10.3× and signing 5.2×
BoringSSL's time, ECDH 1.9×, verification 1.7×.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: the starting point (baseline cmp-before-optimized)" (M1 Max), "Behind" table, rows "P-256 key generation" 10.3, "P-256 sign" 5.2, "P-256 ECDH" 1.9, "P-256 verify" 1.7 -->
BoringSSL's `ecp_nistz256` has two things the Swift code lacked: assembly field arithmetic, and precomputed tables for
multiplying the generator G. This section takes the operations apart in the order the work went: the field product,
its subtraction, the inversion, the generator's comb and its table scan, the variable-base ladder, and a regression
that had nothing to do with any of them. The group law, the coordinates, and the proof that the masked special cases
cannot arise are in [CRYPTO-FOUNDATIONS §6.3](CRYPTO-FOUNDATIONS.md#63-coordinates-affine-projective-jacobian) and
[§6.4](CRYPTO-FOUNDATIONS.md#64-scalar-multiplication); Montgomery form is
[§2.3](CRYPTO-FOUNDATIONS.md#23-montgomery-form).

Every operation is built from the same few pieces:

```mermaid
flowchart TD
  F["P256Field: *, +, −"] --> D["doubled: 3M + 5S"]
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
figure `co-ec-windows` below). The generic `Residue<4, P256FieldModulus>` computes it by CIOS, a row of a·bᵢ followed by
a reduction step that multiplies by all four limbs of p. Its source comment puts that at about 200 instructions a product.
<!-- src: Bytes/Sources/BytesCrypto/P256Field.swift, header comment ("The generic `Residue<4, …>` spent about 200 instructions on a product … this one about 165"); machine not stated in the comment -->

**Why.** P-256's prime has a shape a generic reduction ignores. Its limbs are `FFFFFFFFFFFFFFFF`, `00000000FFFFFFFF`, `0`,
`FFFFFFFF00000001`, so −p⁻¹ mod 2⁶⁴ is 1 (`P256FieldModulus.negativeInverse`): the Montgomery multiplier m of a round is
the low limb itself, with no multiplication to find it. And m·p splits into pieces the CPU makes cheaply:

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
conditional subtraction of p chosen by a mask. The source comment puts this at about 165 instructions a product.
<!-- src: Bytes/Sources/BytesCrypto/P256Field.swift, header comment (about 165) -->

```swift
// P256Field.reductionRound (Bytes/Sources/BytesCrypto/P256Field.swift)
let (high, low) = m.multipliedFullWidth(by: p3)
var c: UInt64 = 0
s1 = adc(s1, m &<< 32, &c)
s2 = adc(s2, m &>> 32, &c)
s3 = adc(s3, low, &c)
s4 = adc(s4, high, &c)
return c
```

**The carries as clang writes them.** Until 2026-12-12 the optimized build ran the same algorithm in C,
`bytes_p256_multiply` in `CBytesCrypto.h`, written with clang's `__builtin_addcll` and `__builtin_subcll`. Swift's
`UInt128` additions compile to `adcs`, but where two carry chains interleave LLVM saves and restores the flags between
them; the C form made 12% fewer cycles an ECDH. Clang lowers `__builtin_addcll` to two `llvm.uadd.with.overflow` calls
and the OR of their overflow bits, and Swift's `Builtin` module reaches the same intrinsic
(`Builtin.uadd_with_overflow_Int64`, `Builtin.or_Int1`, `Builtin.zextOrBitCast_Int1_Int64`): `P256Field.adc` and
`sbb` are that, and the product, written with the C's structure (each reduction round's carry run on to z₈), compiles to
the C's instructions (the squaring loop in `inverted`: 109 instructions, 35 `adcs`, 6 `cset`, 7 `cinc`, no flag saves,
in both). CryptoTiming on the M3 Ultra, best of five, C → Swift: ECDH 513 K → 505 K instructions, 139 K → 133 K cycles;
signing 199 K → 197 K, 54.8 K → 53.4 K; verification 561 K → 554 K, 146 K → 144 K; public key 132 K → 131 K,
33.7 K → 33.4 K.
<!-- src: CryptoTiming p256-ecdh/p256-sign/p256-verify-control/p256-public-key --secret random:1 --iterations 2000, five interleaved rounds, 2026-12-12 (shared machine; minimums) -->
The listing below was taken from the C; the Swift's is the same code.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves" ("the product in C for the optimized build (`bytes_p256_multiply`, clang's carry builtins: −12% of ECDH's cycles; the portable builds keep the Swift product"), CryptoTiming on an idle M1 Max (that file's "Method"); LESSONS.md "Interleaved carry chains make LLVM save the flags" -->
Every build now runs the Swift form, which the tests compare with the generic field. What follows describes the C as it
shipped until then. In the release object of BytesCrypto (Xcode 27.3, Swift 6.4.4), every specialized P-256 function
inlined the C product fully unrolled: `JacobianPoint.doubled` for P-256 is about 1,240 straight-line instructions, with no loop and no
call, and the nine words of z stay in registers. The only calls to `bytes_p256_multiply` come from `P256Field`'s generic
protocol witnesses for `*` and `squared`, the unspecialized path. That standalone copy (`listings/p256-multiply-c.txt`)
has its loops rolled and its limbs in a stack array, because the Release build compiles the header's code with
`optsize`, and LLVM doesn't fully unroll under `optsize`; the inlined copies take their callers' attributes. The −12% is
the inlined, unrolled code. One reduction round, inlined into `doubled` (`xcrun objdump --disassemble-symbols` of the
P256Curve specialization, 0x4d3b0–0x4d3e8):

```asm
; One Montgomery reduction round of P-256's field product (inlined into JacobianPoint.doubled).
; x8 = m, the word being cleared (z_i); x9, x10, x12, x13, x14, x15, x16 = the next words of z (z_{i+1} and up);
; p3 = 2^64 - 2^32 + 1 is P-256's top prime word; the next round's work (x0, x2) is already interleaved here.
; adds/adcs chain the carry flag from one word to the next; xzr is the always-zero register, so adcs ..., xzr
; just adds the carry. w16 is the low 32 bits of x16 (writing a w register zeroes the upper 32 bits).
mov	x21, #-0xffffffff       ; =-4294967295: x21 = p3 as a 64-bit constant (0xffffffff00000001)
umulh	x17, x8, x21            ; high 64 bits of m × p3 (umulh: the high half of a 64 × 64 product)
lsl	x0, x8, #32             ; m << 32
sub	x1, x8, x0              ; m - (m << 32): the low 64 bits of m × p3 (no mul needed)
adds	x9, x9, x0              ; z_{i+1} += m << 32: starts the carry chain (z_i itself becomes zero)
lsr	x8, x8, #32             ; m >> 32
lsl	x0, x9, #32             ; the next round's m << 32, from the word just updated
sub	x2, x9, x0              ; the next round's low half of m × p3
adcs	x8, x10, x8             ; z_{i+2} += m >> 32, plus the carry
adcs	x10, x12, x1            ; z_{i+3} += the low half of m × p3, plus the carry
adcs	x12, x13, x17           ; z_{i+4} += the high half of m × p3, plus the carry
adcs	x13, x14, xzr           ; carry on into the next word: add zero plus the carry
adcs	x14, x15, xzr           ; and the next
adcs	x15, x16, xzr           ; and the next, up to the top word
cset	w16, hs                 ; w16 = 1 if the last addition carried out (carry set), else 0
```

m is in x8 here: `m ≪ 32` and `m ≫ 32` are the two shifts, `m − (m ≪ 32)` is the low half of m·p₃ (p₃ = 2⁶⁴ − 2³² + 1),
`umulh` by p₃ its high half, and the `adcs` chain carries through to the top word. The next round's shifts of x9 are
already interleaved into this one.

The figure runs the product on two field elements you type, stepping through the rows, the four rounds, and the final
subtraction, and checks the result against a·b·R⁻¹ mod p computed with `BigInt`.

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
`UInt128`, with the borrow read from bit 127 of `(a − b − borrow)`, it took five instructions a limb; two
`subtractingReportingOverflow` calls make one `sbcs`. That change alone removed 13% of an ECDH's instructions.
<!-- src: LESSONS.md "Borrows through UInt128's bit 127 compile badly"; CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves" ("−13% of ECDH's instructions"), CryptoTiming, idle M1 Max -->

```swift
// P256Field.sbb (Bytes/Sources/BytesCrypto/P256Field.swift)
let (first, under1) = a.subtractingReportingOverflow(b)
let (second, under2) = first.subtractingReportingOverflow(borrow)
borrow = UInt64(under1 ? 1 : 0) | UInt64(under2 ? 1 : 0)
return second
```

A probe shows the two forms on a four-limb subtraction (`probes/co-c/borrow.swift`, `xcrun swiftc -O -emit-assembly`,
Swift 6.4.4). The `UInt128` form, per limb after the first:

```asm
; One limb of a - b through UInt128: x1 = a's limb, x5 = b's limb, x10 = the previous limb's borrow (0 or -1).
; subs subtracts and sets the flags; on ARM the carry flag after a subtraction means "no borrow".
subs	x11, x1, x5             ; a - b, setting the flags (carry clear if it borrowed)
ngc	x12, xzr                ; x12 = 0 if no borrow, -1 (all ones) if it borrowed: the high word
adds	x11, x10, x11           ; add the previous borrow to the difference, setting the flags
adc	x10, x10, x12           ; add the high words and the carry
asr	x10, x10, #63           ; arithmetic shift right by 63: copies the sign bit (bit 127) over the whole word
```

and the overflow-reporting form, all four limbs:

```asm
; a - b on four limbs: x0-x3 = a's limbs (low to high), x4-x7 = b's limbs, x9-x12 = the difference.
subs	x9, x0, x4              ; limb 0: a0 - b0, setting the flags (the carry flag records "no borrow")
sbcs	x10, x1, x5             ; limb 1: a1 - b1 - the borrow from the flags, setting the flags again
sbcs	x11, x2, x6             ; limb 2, the same
sbcs	x12, x3, x7             ; limb 3; the final flags say whether the whole subtraction borrowed
```

Additions through `UInt128` compile to `adcs` already; only the borrow needed the other spelling.
<!-- src: LESSONS.md "Borrows through UInt128's bit 127 compile badly" ("Additions through UInt128 compile fine (`adcs`)") -->

#### Inversion by an addition chain

Leaving Jacobian coordinates takes one inversion, a^(p − 2) by Fermat (constant time: the same operations for every a).
The generic `Residue.power` scans the exponent four bits at a time. `P256Field.inverted` uses an addition chain built
from p − 2's bits instead: it computes xₖ = a^(2ᵏ − 1) for k = 1, 2, 3, 6, 12, 15, 30, 32, then shifts by squaring and
fills each run of ones with one product, 255 squarings and 12 products in all. The derivation is
[CRYPTO-FOUNDATIONS §6.5](CRYPTO-FOUNDATIONS.md#65-field-inversion-and-square-roots).

On this exponent the window costs less than its source comment says. Counting `power`'s own loop on p − 2 gives 252
squarings and 46 products (14 for the table a²…a¹⁵, and one for each of the 32 nonzero nibbles after the first: p − 2
has 31 zero nibbles, which the loop skips because the exponent is public). The comment's "about 78" is the count for an
exponent with no zero nibbles. So the chain replaces 298 field products with 267: 31 fewer, about one ECDH product in a
hundred. The plan lists the chain among phase 3's changes without a measurement of its own.
<!-- src: counts computed by the figure co-inversion and probes/co-c/check-math.mjs from P256Field.power's and P256Field.inverted's loops; the comment is P256Field.inverted's doc comment ("against the window power's 256 and about 78"); CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves" ("What did it") -->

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

**The problem.** Key generation, public keys, and signing all multiply the generator G by a secret scalar. Before phase
3 they used the same ladder as ECDH, about 256 doublings and the additions, for a point known in advance.

**The technique.** A fixed-base comb (`JacobianPoint.multiplyGenerator`): the scalar's 256 bits in 37 signed 7-bit
windows (Booth recoding, BoringSSL's `booth_recode_w7`: digits −64…64), and for window i a table of 1·2⁷ⁱG … 64·2⁷ⁱG in
affine coordinates. Each window adds its entry with one mixed addition (`addingAffine`, 7M + 4S), 37 in all; there
are no doublings between windows, because the windows' weights are in the tables. The last window computes and selects
one doubling, defensively: the case where the accumulator equals the entry, which a review's exhaustive check found
unreachable for P-256 (the `multiplyGenerator` doc comment). The tables are literal data in `ECGeneratorTables.swift`,
written by `swift run CryptoTables` and checked against the arithmetic by the tests: 37 × 64 entries of 8 limbs, 18,944
words, which compile in 1.3 s into `__DATA,__const`. A lazily computed `static let` would put a `swift_once` check in
every use.
<!-- src: Bytes/Sources/BytesCrypto/ECCurve.swift (`combWindows`, `combEntries`, `multiplyGenerator`, `ECGeneratorTables`); CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves" ("no `swift_once`: an 18,944-entry literal compiles in 1.3 s into `__DATA,__const`") -->

**Selecting an entry without an index.** Reading `window[digit − 1]` would load from an address that depends on the
secret digit. `JacobianPoint.combSelect` reads all 64 entries instead: each entry's eight limbs as four 128-bit vectors,
ANDed with a mask that a vector compare (`cmeq`) of a running index with the digit makes all ones for one entry and
zero for the rest, and ORed into four accumulators.

```swift
// JacobianPoint.combSelect (Bytes/Sources/BytesCrypto/ECCurve.swift)
for entry in 0..<64 {
    index &+= one
    let mask = SIMD2<UInt64>.zero.replacing(with: allOnes, where: index .== target)
    let base = entry &* vectors &* 16
    for vector in 0..<vectors {
        sum[vector] |= unsafe raw.loadUnaligned(fromByteOffset: base &+ vector &* 16, as: SIMD2<UInt64>.self) & mask
    }
}
```

The loop compiles to 14 instructions an entry, with no branch but the loop's own (the release object of BytesCrypto,
Xcode 27.3, Swift 6.4.4, `Tools/loops … combSelect --body`, `listings/p256-comb-select.txt`):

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
b.ne	0x6dd94                 ; the loop's only branch: back to the top while entries remain (reads subs's flags)
```

Selecting limb by limb through the field type's `select` took twice the instructions (the `combSelect` doc comment).
The sign is applied afterwards by another mask (y or −y), and the addition's special cases (an accumulator still at the
identity, a zero digit, and in the last window equal points) are chosen by masks too. At 14 instructions an entry, a
window's scan is 896 instructions and a k·G's 37 windows 33,152 (arithmetic on the listing's count).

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
points, a doubling that `multiply`'s doc comment proves unreachable for both curves' orders but still computes and
selects, so the ladder stays right for any order. Unsigned 4-bit windows took 64 additions, 12 more, about 5% of an
ECDH's products.
<!-- src: Bytes/Sources/BytesCrypto/ECCurve.swift, `JacobianPoint.multiply` doc comment ("Unsigned 4-bit windows took 64 additions for P-256: 12 more, about 5% of an ECDH's products"); CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves" ("52 additions instead of 64: −5%") -->

```swift
// JacobianPoint.multiply, one window (Bytes/Sources/BytesCrypto/ECCurve.swift)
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

The `if window == 0` tests the public loop counter. The choice of Jacobian coordinates with masked special cases, over
complete formulas that need no masks, is older: it removed 28% of an ECDH's instructions (1,138 K → 820 K, M3 Ultra; the
first version also differed in other ways). A Jacobian doubling is 3M + 5S against the complete formulas' 8M + 3S.
<!-- src: Bytes/Benchmarks/RESULTS-ecc.md "Optimization log" (v1 1,138, v6 820, P-256 ECDH, thousands of instructions) and "What worked, what didn't" (8M + 3S against 3M + 5S), Apple M3 Ultra (the file's machine per Bytes/Benchmarks/RESULTS.md's header) -->

#### The 2.4× regression nobody saw

Before any of this, P-256's ECDH had gone from 818 K to 1,943 K instructions between two baselines (`ecc-final` and
`api-before`) with no change to the curve code. The only change was access levels: `Residue` and the moduli became
`package`, which moved the inliner's decisions. The ladder, with point doubling and addition inlined into it, grew past
the inliner's budget, and `specialized InlineArray<>._checkIndex` stayed a call at 5,383 sites, even for constant
indices that would otherwise fold.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 0, the curves' 2.4× regression"; LESSONS.md "A function past the inliner's budget keeps `InlineArray`'s index checks as calls" -->

The fix made `JacobianPoint.doubled` and `addingReportingDoubling` (`addingDistinct` calls it) `@inline(never)`: each
is small enough for its field arithmetic to fold its checks. `Bytes/codegen-gates.tsv` (`CryptoComparison/codegen.txt`
until 2026-12-21) forbids `_checkIndex` calls in the curve code (a `none` row on `JacobianPoint|P256Field|Residue|…`).

| `CryptoTiming`, instructions per operation (idle M1 Max) | Regressed | Fixed |
|---|---:|---:|
| P-256 ECDH | 1.94 M | 0.816 M |
| P-384 ECDH | 7.91 M | 2.95 M |
| P-256 signing | 2.01 M | 0.89 M |
| P-384 signing | 8.23 M | 3.24 M |
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 0, the curves' 2.4× regression" (CryptoTiming per operation; idle M1 Max) -->

Two lessons came out of it. An access-level change is a performance change: compare instruction counts against old
baselines after any sweeping edit. And ask the old baselines first: `Tools/bench-table PKG --metric Instructions OLD NEW`
across the history found the regression in seconds, after a plan built on that day's numbers alone had blamed the whole
gap on missing tables (LESSONS.md, **"Ask the old baselines first"**). The general mechanism is
[OPTIMIZATION.md Part II §5](OPTIMIZATION.md#forcing-has-a-ceiling-the-inliners-caller-limit) and
[§2](OPTIMIZATION.md#2-remove-the-checks-the-compiler-cannot-prove-away).

#### The order's own type, a dedicated square, and carries ORed (2026-12-21)

Signing's ~312 products mod n ran in the generic `Residue<4, P256OrderModulus>`, about 195 instructions each.
`P256Scalar` (`P256Curve.Scalar`) is the order's `P256Field`: four limbs as properties, CIOS rows whose m·n₂ + m·n₃·2⁶⁴
is one borrow chain (n₂ is all ones and n₃ is 2⁶⁴ − 2³², so it is (m·2⁶⁴ + m·2¹²⁸) − (m + m·2⁹⁶): only m·n₀ and m·n₁
multiply), and k⁻¹ by an addition chain for n − 2 (x₂…x₃₂ for its top 128 bits, 4-bit windows over self¹…self¹⁵ for
the rest: 53 products and 253 squarings against the window power's 69 and 252). `P256Field.squared` became BoringSSL's
dedicated square, written with `Builtin` carries: the six cross products in three chains, doubled as x + x by
`adds`/`adcs` (not by shifts, the serial chain that lost in C), the diagonal in one chain, then the same reduction:
102 instructions a squaring against 109. `Residue`'s generic row lost its saved flags too: two `Builtin` chains per
half, with the first half's top carry ORed into the second's last (the two can't both be set) instead of added, which
LLVM had turned into a `cinc` on flags saved through general registers (`mrs`/`msr`). P-256 signing went 195.4 K →
176.2 K instructions and 53.1 K → 49.0 K cycles (CryptoTiming, M3 Ultra); P-384, which runs on `Residue`, −14% in both.

The inversion's window steps first took their 512-byte table by value, and LLVM copied it with `memcpy` at every step:
32 copies an inversion, whose cost followed the stack's alignment, so the same secret counted 180,104 or 180,296
instructions a signature by the environment's size. A per-process mode that size sits in `Tools/ct-check`'s noise and
can hide a real leak of about three times as much. The steps now read the table through a `Span`, the gate in
`codegen-gates.tsv` forbids `bl` in every loop of `P256Scalar.inverted`, and ct-check's noise went from 189 to 0–30
instructions an operation. Numbers and checks: CryptoComparison/RESULTS.md, "2026-12-21: P-256 order and field
products".
<!-- src: Bytes/Sources/BytesCrypto/P256Scalar.swift, P256Field.swift (`square`, `reduce`), ECField.swift (`Residue.montgomeryRow`); CryptoComparison/RESULTS.md "2026-12-21: P-256 order and field products" (CryptoTiming, M3 Ultra, interleaved minimums); LESSONS.md 2026-12-21 -->

#### Measured and rejected

| Experiment | Result | Source |
|---|---|---|
| A dedicated square in Swift (ten products instead of sixteen) | 787 K instructions an ECDH against 776 K, 239 K cycles against 223 K, with `UInt128` carries; with `Builtin` carries and x + x doubling, kept on 2026-12-21 (above) | `P256Field.squared` comment |
| A rolling-window reduction with m·p₃ by a borrow chain (2026-12-21) | ECDH 505.1 K → 510.0 K instructions, cycles unchanged | `P256Field.reduce` comment (on its reduction rounds) |
| `P256Scalar` as the 512-bit product, then four reduction rounds (2026-12-21) | 0.8% fewer instructions a signature, 1.8% more cycles: each round's m is a multiplication (−n⁻¹ ≠ 1), and the rounds wait on each other | CryptoComparison/RESULTS.md, 2026-12-21 |
| P-384's 6-limb square with two-chain rows (2026-12-21) | ECDH +31% instructions, +15% cycles | `Residue.montgomerySquare` comment |
| A dedicated square in C | 520 K instructions an ECDH against 537 K, but 170 K cycles against 164 K: the doubling's shifts are one serial chain | `P256Field.squared` comment |
| The reduction's carries folded into one chain | −10% instructions (the flags' saves gone), +3.5% cycles: the rounds then wait on each other | `P256Field.*` comment; LESSONS.md **"Interleaved carry chains make LLVM save the flags"** |
| m·p₃ by shifts (m·2⁶⁴ − m·2³² + m) | 203 K cycles an ECDH against 186 K: its borrow chain brought the flags' saves back | `P256Field.reductionRound` comment |
| CIOS in C (each row's reduction right after it) | 721 K instructions and 215 K cycles an ECDH, against 537 K and 164 K | `P256Field.squared` comment; `CryptoComparison/RESULTS.md` phase 3 |
| A C row helper with loops over computed bounds; the reduction as its own function taking limbs by pointer | twice the instructions (rolled, limbs in stack arrays); +8% cycles | `CBytesCrypto.h` comment; LESSONS.md **"C in a module header is compiled by Swift's LLVM, with its limits"** |
| P-256's special reduction inside the generic `Residue` (v2, M3 Ultra) | +5% verification, +7% ECDH instructions | `RESULTS-ecc.md` "Optimization log" |
| Rows as LLVM wide integers, `Builtin.Int384` (v3, M3 Ultra) | a standalone multiply 284 → 185 instructions, but +10–16% inlined into the point formulas | `RESULTS-ecc.md` "What worked, what didn't" |
<!-- src: Bytes/Sources/BytesCrypto/P256Field.swift (comments on `squared`, `swiftProduct`, `reductionRound`); the same comments as they stood in `CBytesCrypto.h` around `bytes_p256_multiply` until 2026-12-12 (now in P256Field.swift); these comments record CryptoTiming counts taken during phase 3 (CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves"; idle M1 Max), at different points of the work, so their baselines differ from row to row; Bytes/Benchmarks/RESULTS-ecc.md v2, v3 (M3 Ultra); LESSONS.md "Dedicated squares and fewer instructions can lose" -->

The comment counts were taken at different points of phase 3, so compare each row only with its own "against". The
pattern across them (LESSONS.md, **"Dedicated squares and fewer instructions can lose"**): carry chains and serial
shifts are latency, so fewer instructions can take more cycles; judge carry-chain changes by cycles. SHA-256's
`sha256h` meets the same limit from another side, a destructive instruction on a just-copied register
([§3.5](#35-sha-hardware-rounds-constants-and-the-register-assignment-limit)). And a field multiply measured alone does
not predict it inlined into the point formulas (`RESULTS-ecc.md`, the wide-integer row).

#### Result

| P-256, µs per operation (M1 Max, `cmp-phase3-curves`) | Before | Bytes | BoringSSL | CryptoKit | Bytes ÷ best other |
|---|---:|---:|---:|---:|---:|
| Key generation | 75 | 12 | 7.4 | 348 | 1.63 |
| Public key from private | 74 | 12 | 6.9 | 120 | 1.74 |
| Sign a digest | 83 | 21 | 16 | 122 | 1.31 |
| ECDH | 74 | 49 | 39 | 116 | 1.26 |
| Verify a digest | 69 | 50 | 41 | 112 | 1.22 |
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves (baseline cmp-phase3-curves)" (M1 Max), rows "P-256 key generation", "P-256 public key from private", "P-256 sign digest / message" (digest column), "P-256 ECDH", "P-256 verify digest / message" (digest column); swift-crypto and Security columns omitted -->

In the final run P-256 stands at 1.09–1.31× BoringSSL, and the record names the remaining gap: the field product, about
35 cycles in C against `ecp_nistz256`'s assembly. Key generation's move from 1.63 to 1.09 is not Bytes': it took 12 µs in
both runs, and BoringSSL's row went from 7.4 to 11 µs when the review fixed its harness. On the M3 Ultra, P-256 ECDH is 1.30 of
BoringSSL and signing 1.23 (BoringSSL's P-256 is assembly); the P-256 sign-digest row's instructions are 9.9% fewer across the whole 2026-12-05 pass, which includes RFC 6979's HMAC
specialized per hash (§3.10).
<!-- src: CryptoComparison/RESULTS.md "2026-12-05: the M3 Ultra benchmark pass" (M3 Ultra: instruction row "P-256 sign digest" −9.9%; "P-256 ECDH 1.30, signing 1.23 (BoringSSL's P-256 is assembly)"); the next comment's sources for the M1 Max figures -->
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: the final run (baseline cmp-final-optimized)" (M1 Max), "Behind" rows "P-256 sign" 1.31, "P-256 ECDH / verify" 1.17–1.26, "P-256 key generation, public key" 1.09 (12 µs against BoringSSL 11); "phase 3" paragraph ("about 35 cycles in C with clang's carry builtins"); the harness fixes: the same file, "2026-11-28: the final run" (its first paragraph) -->

Counted per operation, the same work looks like this; the figure lets you switch operations:

<!-- viz: co-ec-windows -->
P-256 per operation: field products from the formulas (doubling 3M + 5S = 8, addition 11M + 5S = 16, mixed addition
7M + 4S = 11, inversion by the chain 267), and `CryptoTiming` instructions per operation before and after phase 3 (idle
M1 Max).

| Operation | Scalar multiplication | Field products | Instructions before | Instructions after (cycles) |
|---|---|---:|---:|---:|
| Public key | comb: 37 mixed additions, no doublings between windows, 1 defensive doubling computed and selected in the last; affine (inversion + 4) | 686 | 817 K | 133 K (39.9 K) |
| Signing | comb as above, x only (inversion + 2), k⁻¹ mod n by the 4-bit window (252S + 69M), s (2M) | 1,007 | 890 K | 206 K (64.6 K) |
| ECDH | table 8 doublings + 7 additions; 255 doublings, 52 additions, 1 doubling computed and selected in the last window; x only (inversion + 2) | 3,325 | 816 K (237 K cycles) | 513 K (156 K) |
| Verification | Shamir on NAFs: about 256 doublings, about 29 mixed additions (width 7), about 43 additions (width 4), Q's table; s⁻¹ by binary Euclid | about 3,170 | 828 K | 572 K (169 K) |

Verification's additions depend on the scalars (the figure counts them for random ones). Signing's count leaves out
RFC 6979's HMAC nonce and the scalar conversions.
<!-- /viz -->
<!-- src: field-product counts computed by the figure co-ec-windows from the formulas in ECCurve.swift (`doubled`, `addingReportingDoubling`, `addingAffine`, `+`, `adding`), the loops of `multiply`, `combMultiply`, `ECVerification.linearCombination`, and P256Field.inverted / Residue.power (probes/co-c/check-math.mjs: NAF densities over 500 random scalars 28.9 and 43.1 nonzero digits); instructions and cycles from CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves", the CryptoTiming table (idle M1 Max) -->

| Technique | Problem it solved | Measured effect |
|---|---|---|
| `P256Field`: the product for p's shape (−p⁻¹ = 1) | a generic CIOS product, about 200 instructions | about 165 (source comment) |
| The product in C with carry builtins | flags saved between interleaved Swift carry chains | −12% cycles an ECDH (M1 Max) |
| Borrows by `subtractingReportingOverflow` | five instructions a limb through `UInt128`'s bit 127 | −13% of an ECDH's instructions (M1 Max) |
| Inversion by an addition chain | 298 field products in the window power | 267 (counted) |
| The generator's comb, literal tables | k·G by the variable-base ladder | public key 817 K → 133 K instructions, with the rest of phase 3 (M1 Max) |
| The comb's scan in NEON | limb-by-limb selection | half the instructions; 14 an entry |
| Signed 5-bit windows | 64 additions with unsigned 4-bit windows | 52: about 5% of an ECDH's products |
| Point operations out of line | 5,383 `_checkIndex` calls in the ladder | ECDH 1.94 M → 0.816 M instructions (M1 Max) |
<!-- src: the sources cited in each part of this section above; every measured row is M1 Max -->

The older choice of Jacobian coordinates with masked special cases (−28% of an ECDH's instructions) was measured on the
M3 Ultra, and stays out of this table.

**When not to.** The C product is the hardware build's only; the Swift builds keep the Swift product (the C target is
removed or not linked there: [§1.3](#13-three-builds-and-the-c-shim)). The comb pays where the base point is fixed and
known when the code is compiled; P-384 has none (§3.9). Signed windows pay where the table read costs less than the
additions saved; that was measured on P-256 only.

### 3.9 P-384 in Swift

*A result, not a technique: the same generic code at six limbs, with changes that paid only there or paid most there.*

P-384's field is `Residue<6, P384FieldModulus>`, the generic Montgomery arithmetic with CIOS rows. These changes made it
fast without a dedicated type:

- **The row loop written out.** LLVM kept Montgomery's row loop rolled even with a constant trip count, so the
  accumulator `t` lived in memory, loaded and stored in every row. Six explicit calls of an `@inline(__always)` row
  (`montgomeryProduct`'s `limbs == 6` branch) kept it in registers: −3 to −4% instructions per step, −13 to −15% time
  (M3 Ultra). Written-out rows did nothing for four limbs, where `P256Field` has since replaced the generic code.
  <!-- src: Bytes/Benchmarks/RESULTS-ecc.md "What worked, what didn't" ("Written-out Montgomery rows") and "Optimization log" v8 (P-256 0, P-384 −2% / −3%), M3 Ultra; LESSONS.md "Write out fixed-count loops of multi-limb arithmetic" -->
- **A dedicated square for six limbs only** (`montgomerySquare`: the cross products once, doubled, then the reduction
  written out). It saved P-384 3–4% of its instructions and cost P-256 3–5%, so `Residue.squared` uses it only above
  four limbs.
  <!-- src: Bytes/Sources/BytesCrypto/ECField.swift, `Residue.squared` doc comment; Bytes/Benchmarks/RESULTS-ecc.md "Optimization log" v5, v9, v10 (M3 Ultra) -->
- **The borrow chain in the `sbcs` form.** `subtractWithBorrow`, which the conditional subtraction after every product and
  the field's `-` run, is two `subtractingReportingOverflow` calls, which compile to one `sbcs` a limb in a chain
  ([§3.8](#38-p-256-a-field-in-c-a-comb-masked-selection-signed-windows) has the listing). The form that reads
  the borrow from bit 127 of a `UInt128` costs five instructions a limb; P-384's field and RSA's arithmetic use the `sbcs`
  form instead.
  Where only the borrow is kept, a comparison, the form is different on purpose
  ([§4.2](#42-masks-over-branches-in-the-instruction-stream)).
- **Zeros from copies, squares from a literal.** `InlineArray(repeating: 0)` at a generic length was a call: P-384's
  full point addition made 50 of them. The field's sums, differences, selections, and products now start from
  a copy of an array whose limbs the next loop overwrites (the product's accumulator, from a copy of `a` cleared limb by
  limb), and the square's double-width array is a literal of twelve zeros.
  <!-- src: Bytes/Sources/BytesCrypto/ECField.swift subtractWithBorrow, borrowOut, subtractModulusIfAbove ("which P-384's full point addition called out of line (50 calls per addition …)"), montgomeryProduct, montgomerySquare ("A literal: `InlineArray(repeating:)` here was a call to its specialized closure on every square"); CryptoComparison/RESULTS.md "2026-12-05: the M3 Ultra benchmark pass" ("P-384's borrow chain in the `sbcs` form and squares from copies, not zeroed arrays") -->

The last two together, the `sbcs` borrow chain and squares from copies, took 15 to 17% of the instructions of every P-384
operation (key generation, ECDH, signing, verification, and the X.509 G3 parse and check; M3 Ultra, instructions per
call); the row loop and the dedicated square are older.
<!-- src: CryptoComparison/RESULTS.md "2026-12-05: the M3 Ultra benchmark pass", instruction table row "Every P-384 operation (key generation, ECDH, sign, verify, X.509 G3)" −15 to −17% -->
P-384 has no comb (`P384Curve.generatorComb` is `[]`, so `multiplyGenerator` falls back to `multiply`), and neither has
BoringSSL. Its ladder is the same signed 5-bit ladder as P-256's, over 77 windows.

| P-384, µs per operation (M1 Max, `cmp-phase3-curves`) | Bytes | BoringSSL | CryptoKit | Security | Bytes ÷ best other |
|---|---:|---:|---:|---:|---:|
| ECDH | 249 | 336 | 317 | 320 | 0.79 |
| Key generation | 254 | 319 | 965 | 5,279 | 0.80 |
| Sign a digest | 277 | 363 | 328 | 336 | 0.84 |
| Verify a digest | 245 | 367 | 327 | 317 | 0.77 |
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves (baseline cmp-phase3-curves)" (M1 Max), rows "P-384 ECDH", "P-384 key generation", "P-384 sign digest / message" (digest column), "P-384 verify digest / message" (digest column); the best other in the ratio is the fastest of every column, including Security and swift-crypto -->

P-384 is ahead of every competitor on every operation; in the final run, 0.71–0.83× the best other.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: the final run (baseline cmp-final-optimized)" (M1 Max), "Ahead": "P-384 everything (0.71–0.83)" -->
On the M3 Ultra, after the changes above, P-384 is the fastest implementation measured on every operation: 0.64 to 0.75 of
the best other (CryptoKit or BoringSSL) for key generation, ECDH, signing, and verification, and 0.58 for the X.509 G3
parse and check (wall time, a loaded machine, so rough).
<!-- src: CryptoComparison/RESULTS.md "2026-12-05: the M3 Ultra benchmark pass", "Where Bytes stands" (`Tools/bench-table . --pivot Bytes … m3u-1205-after`, Bytes ÷ the best other; M3 Ultra) -->

### 3.10 ECDSA verification and signing

#### Verification is public, so it may branch

**The problem.** Verification computes u₁G + u₂Q for public u₁, u₂, Q, and checks x mod n = r. Constant-time
machinery (masked tables, fixed windows, Fermat inversions) would cost here and protect nothing: nothing in a
verification is secret.

**The technique.** `ECVerification.linearCombination` runs Shamir's trick: one chain of doublings, adding an odd
multiple of G where u₁'s NAF has a digit and one of Q where u₂'s does. u₁'s NAF has width 7 in the code's convention
(digits below 2⁷, BoringSSL's), over a literal table of 64 odd multiples of G in affine coordinates, so each of its
additions is mixed; u₂'s has width 4, over 8 odd multiples of Q made per call. The formulas (`+`, `adding`) branch on
their special cases. The x check compares r·Z² with X instead of inverting Z (`combinationMatches`). And s⁻¹ is the
binary extended Euclidean algorithm (`Residue.invertedVariableTime`): a few hundred shifts and subtractions whose
branches follow s's bits, in place of Fermat's 252 squarings and 69 products (`Residue.inverted`: the 4-bit window
over n − 2, whose 56 nonzero nibbles the figure `co-ec-windows` counts).

**Measured** (P-256 verification, instructions; `RESULTS-ecc.md` "Optimization log", M3 Ultra):

| Step | P-256 verify |
|---|---:|
| v1: complete projective formulas, Fermat inversions | 1,422 K |
| v4: Jacobian coordinates, NAF of u₁ (width 7, static table) and u₂ (width 4) | 890 K (−37%) |
| v7: s⁻¹ by binary extended Euclid | 825 K (−8%) |
| final (v9, after the written-out rows) | 812 K |
<!-- src: Bytes/Benchmarks/RESULTS-ecc.md "Optimization log" (P-256 verify column), Apple M3 Ultra -->

After the P-256 field work of §3.8, verification is 572 K instructions (169 K cycles) on the M1 Max.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves", CryptoTiming table, "P-256 verification" 828 K → 572 K (169 K cycles), CryptoTiming, idle M1 Max -->
The literal odd-multiples table matters here too: a lazily computed table was the one `swift_once` the first codegen
check found, in verification.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: the starting point", the harness paragraph ("verification's lazy generator table (`swift_once`) the one failure, for phase 3") -->

#### Signing: RFC 6979, hedged, under DIT

Signing (`ECPrivateKeyCore.signatureSteps`) computes r = x(k·G) mod n with the comb, k⁻¹ by Fermat over n
(`Residue.inverted`, branching only on the public exponent), and s = k⁻¹(e + r·d). The nonce k comes from RFC 6979's
HMAC_DRBG keyed by the private key and the digest (`DeterministicNonces`;
[RFC 6979 §3.2](https://www.rfc-editor.org/rfc/rfc6979#section-3.2)); the public `signature(for:)` adds 32 random bytes
as RFC 6979 §3.6's additional data, the hedged form. Those 32 bytes were first 32 single-byte draws from the system
generator, 1.27 µs, 7% of BoringSSL's whole signature; four 64-bit draws take 0.15 µs (`randomFill`).
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves" ("32 single-byte draws took 1.27 µs, 7% of BoringSSL's whole signature; four `UInt64` draws: 0.15 µs"), M1 Max -->
The whole loop, nonce generation and conversions included, runs inside `withDataIndependentTiming` (§4.3). The
algebra, and why the nonce is the secret that matters, is
[CRYPTO-FOUNDATIONS §6.7](CRYPTO-FOUNDATIONS.md#67-ecdsa-and-its-nonces).

#### The partial-specialization trap

**The problem.** The public generic entry, `signature<H: HashFunction>(digest:hashedWith:additionalData:)`, first cost
14.9 M instructions a P-256 signature against 2.04 M for the concrete forms.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-28, latest: ECDSA signing, RSA-PSS, SHA-224, and constant time checked (M1 Max)" ("first cost 14.9 M instructions a P-256 signature … 2.04 M") -->

**Why.** Called from another module with `H` generic, the function ran unspecialized, and so did everything it called,
the curve arithmetic included, although the curve itself was concrete. Swift does not specialize a callee partially:
one unbound generic parameter keeps the whole body generic, with every field product going through witness tables.

**The technique.** Split the function: the part that needs `H` alone (the nonce generator's HMAC) stays generic, and
the curve arithmetic is called from where every type is known.

```swift
// P256.PrivateKey.signature(digest:hashedWith:additionalData:) (Bytes/Sources/BytesCrypto/NISTCurves.swift)
public func signature<H: HashFunction>(digest: RawSpan, hashedWith hash: H.Type, additionalData: RawSpan = RawSpan()) -> Signature {
    // The curve arithmetic called from here, where the curve is concrete, so it's specialized however `H` is.
    let e = ECPublicKeyCore<P256Curve>.digestScalar(digest)
    var nonces = core.nonces(e: e, hash: hash, additionalData: additionalData)
    defer { nonces.wipe() }
    return Signature(core: core.signature(e: e) { nonces.next() })
}
```

`signature(e:nonces:)` takes the nonce generator as a closure, so it has no `H` and is specialized for `P256Curve`
wherever it is compiled. `Tools/calls --callee 'specialized|witness'` and an instruction count per operation find this
kind of gap (LESSONS.md, **"One generic parameter left unbound keeps everything below it unspecialized"**). The general
rule is [OPTIMIZATION.md Part II §5](OPTIMIZATION.md#a-public-generic-that-is-not-inlinable-runs-unspecialized).

**Specialized per hash.** The generic entry still ran the nonce's HMAC over `H` unspecialized when called from another
module: a generic body in a client can't be specialized for the client's `H`. `signature(digest:knownHash:additionalData:)`
is not generic (it matches the hash by its metatype) and calls the concrete form for each of this library's hashes
(SHA-1, SHA-224, SHA-256, SHA-384, SHA-512), so RFC 6979's HMAC is specialized whatever the caller's `H`; any other hash
takes the generic path above. The specialization alone saves a P-256 signature 16.5 K instructions (8%). The Bytes row for signing
from a SHA-256 digest, 233 K → 209 K (−10.3%, M3 Ultra), is the whole pass's total for that row. Inlining across the module boundary has the same split
elsewhere in the module: non-generic code that clients inline stays `@inlinable`, and generic code and the internal stored
properties of public types it reads (`AES.roundKeys`, `AESGCM.aes`) are `@export(implementation)`, which gives
clients the same code and stops the library emitting unspecialized generic copies
([OPTIMIZATION.md](OPTIMIZATION.md)). Members of `package` and internal types (`FieldElement.low`, `P256Field`'s limbs,
`HashBuffer`) keep `@usableFromInline` and `@inlinable`: a 6.5-dev compiler crashes on `@export(implementation)` there
in every debug build (swiftlang/swift#90225).<!-- src: Bytes/Sources/BytesCrypto/AES.swift, AESGCM.swift (`@export(implementation)` on `roundKeys`, `aes`; `@usableFromInline` on `FieldElement.low`); LESSONS.md "A benchmark pass on the M3 Ultra" ("Not inside an internal or `package` type"); AGENTS.md "Swift style"; LESSONS.md "A benchmark pass on the M3 Ultra" (`@export` and cross-module optimization);  Bytes/Sources/BytesCrypto/ECDSASigning.swift `signature(digest:knownHash:additionalData:)` doc comment; NISTCurves.swift (`signature(digest:hashedWith:additionalData:)`: "+16.5 K instructions, 8%, a signature"); Bytes/Benchmarks/RESULTS.md "2026-12-05, M3 Ultra" table, row "ECDSA sign P-256, RFC 6979 from a SHA-256 digest" 233 K → 209 K −10.3% -->

**When not to.** The binary inversion, the NAFs, and the branching formulas are for public values only. Signing and
ECDH never use them.

### 3.11 RSA verification

RSA in BytesCrypto is verification: s^e mod n for a public key, with e = 65537 in practice, 16 squarings and one
product in Montgomery form ([CRYPTO-FOUNDATIONS §7.3](CRYPTO-FOUNDATIONS.md#73-rsa-in-montgomery-form-and-entering-it-by-division)).
Everything is public, so everything may be variable time. At 2048 bits a verification is about 30,000 64-bit products
(60,000 `mul` and `umulh`) in 42,600 cycles, so the work is the product loop.
<!-- src: Bytes/Benchmarks/RESULTS-rsa.md "Optimization log", "v6 → v8" bullet ("about 30,000 products (60,000 `mul` and `umulh`) in 42,600 cycles"), Apple M3 Ultra -->

#### Montgomery products in blocks of four limbs (2026-12-21)

<!-- src: CryptoComparison/RESULTS.md "2026-12-21: RSA Montgomery products" (M3 Ultra, Xcode 27.3, Swift 6.4.4) -->

**The technique.** Back to operand scanning, in a form the first CIOS lacked. One block, `RSAModulus.row`, adds four
products x[k…k+3]·y plus the row's own carry limb into a window of four limbs held in registers: the row's five limbs
x·y + carry in one `adds`/`adcs` chain, then their sum into the window in a second, the top limb carried to the same
row's next window (it can't overflow). A row a limb higher reads x a limb lower, so four rows land in one window: 16
products, 84–85 instructions, 5.3 a product, no stack operands, all through `Builtin` carries.

- **`multiply`**: CIOS two limbs of b a pass (rows a·bᵢ, a·bᵢ₊₁, n·m₀, n·m₁), the multipliers chosen in a peeled first
  window, t shifted down two limbs as it's written back, the window loop walking pointers.
- **`square`**: the cross products aᵢaⱼ (i < j) four rows to a window, doubled with the diagonal added in one chain,
  then `reduceWide` (four rows of n a pass, m₀…m₃ from a peeled first window). `reduce` is `reduceWide` alone.
- Every product may write over its operand, so the exponentiation runs in place, and every limb count (16, 24, 32, 48,
  64) is a multiple of 4: no remainder loops.

Each product now takes 1.05–1.13 cycles, the bound of the two multipliers (a product is a `mul` and a `umulh`, two of
each a cycle): the product scanning below ran about 1.3. So cycles fell less than instructions:

| Function (2048 bits) | Instructions before → after | Cycles before → after |
|---|---:|---:|
| `multiply` | 17,702 → 11,687 | 2,694 → 2,160 |
| `square` | 14,788 → 9,073 | 2,140 → 1,747 |
| `reduce` | 9,327 → 5,859 | 1,454 → 1,173 |
| `toMontgomery` (four limbs a step) | 17,859 → 10,801 | 3,693 → 2,914 |

A verification: 2048 bits 293.4 K → 185.2 K instructions, 45.4 K → 37.4 K cycles; 4096 bits 1,019 K → 683 K and
156.1 K → 136.4 K. Beyond the multipliers' bound takes fewer multiplications (Karatsuba, or NEON `umull` for part of a
row), not explored.

#### Before 2026-12-21: Montgomery by product scanning

The code and listing in this subsection are of the product scanning the blocks above replaced; its measurements are
the history the blocks started from.

**The problem.** The first version used CIOS (operand scanning): a row a·bᵢ and its reduction in one pass. Its inner
loop was 20 instructions for two products, two carry chains each with `mul`, `umulh`, `adds`, `cset`/`cinc`, `adds`,
`adc`, plus loads, a store of t, and loop control.
<!-- src: Bytes/Benchmarks/RESULTS-rsa.md "v1 → v2, product scanning" (M3 Ultra) -->

**The technique.** Product scanning (`RSAModulus.multiply`; finely integrated product scanning in Koç, Acar, and
Kaliski's survey of Montgomery multiplication): one column of a·b + q·n at a time in a three-limb accumulator, the reduction multipliers q chosen column by column to clear the low limbs. Each
product is `mul`, `umulh`, `adds`, `adcs`, `cinc`, and each result limb is stored once. Then four refinements, each
measured:

- **Limbs through pointers into one stack workspace** (`RSAModulus.withWorkspace`). With `InlineArray` subscripts LLVM
  could not prove `i − j` in range and kept two compares and a branch on every product, a third of the inner loop.
  `InlineArray.subscript(unchecked:)` and `.span` on a `borrowing` parameter copied the whole 256–512-byte array first,
  so the code takes pointers and states each index's range at its `unsafe`.
- **Inner loops unrolled by four** (`addProducts`): loads pair into `ldp`, and the loop's own instructions are paid once
  per four products: 7.25 instructions a product against 9.
- **Two accumulators per column** (`Column.t` and `Column.u`, merged once a column). Each product's `adds`/`adcs`
  waited on the previous one's flags; alternating products between two chains took 3–5% fewer cycles at 2048 bits and
  8–10% at 4096, for 2–3% more instructions. At 6.2 instructions a cycle, fewer instructions had stopped paying.
- **A dedicated square** (`RSAModulus.square`: cross products once, doubled).
<!-- src: Bytes/Benchmarks/RESULTS-rsa.md "Optimization log" bullets "v4, bounds checks", "v5–v6, unrolling", "v6 → v8, two carry chains", and table rows v3–v8 (M3 Ultra) -->

```swift
// RSAModulus.Column.add and addProducts' unrolled body (Bytes/Sources/BytesCrypto/RSA.swift)
mutating func add(_ a: UInt64, _ b: UInt64) {
    let (high, low) = a.multipliedFullWidth(by: b)
    var carry: UInt64
    (t0, carry) = addWithCarry(t0, low, 0)
    (t1, carry) = addWithCarry(t1, high, carry)
    top &+= carry
}
…
column.add(unsafe x[k], unsafe y[0 &- k])
column.addOther(unsafe x[k &+ 1], unsafe y[-1 &- k])
column.add(unsafe x[k &+ 2], unsafe y[-2 &- k])
column.addOther(unsafe x[k &+ 3], unsafe y[-3 &- k])
```

Compiled, the unrolled loop is 28 instructions for four products, the two chains (x8/x9 and x20/x19) alternating with
a shared top limb in x7 (the release object of BytesCrypto, Xcode 27.3, Swift 6.4.4, `listings/rsa-multiply.txt`, the
first `RSAModulus.multiply` specialization, loop 2):

```asm
; Two of the four products in RSAModulus.multiply's unrolled loop. x24 and x22 point into the two operands (x's limbs
; ascend, y's descend); chain A = (x8, x9) and chain B = (x20, x19) are two 128-bit column sums;
; x7 = their shared top limb.
; umulh + mul are the two halves of a 64 × 64 -> 128-bit product; adds/adcs add it into a chain through the carry flag.
ldp	x25, x26, [x24, #-0x10] ; two limbs of x in one load (ldp: a pair; the address is x24 - 16)
ldp	x28, x27, [x22]         ; two limbs of y (note the order: y is read downward)
umulh	x30, x27, x25           ; product 1, high 64 bits
mul	x25, x27, x25           ; product 1, low 64 bits (overwrites the x limb, whose last use this is)
adds	x8, x25, x8             ; chain A's low word += the low half; sets the carry flag
adcs	x9, x30, x9             ; chain A's middle word += the high half + carry; sets the flag again
cset	w25, hs                 ; w25 = 1 if that addition carried out (carry set), else 0
umulh	x27, x28, x26           ; product 2, high 64 bits
mul	x26, x28, x26           ; product 2, low 64 bits
adds	x20, x26, x20           ; chain B's low word += the low half
adcs	x19, x27, x19           ; chain B's middle word += the high half + carry
adc	x7, x7, x25             ; top limb += chain B's carry + chain A's saved carry (x25)
```

The figure `cf-carry-chain` in
[CRYPTO-FOUNDATIONS §8.6](CRYPTO-FOUNDATIONS.md#86-integer-multiply-carries-and-flags) steps through the two chains.

**Measured** (one verification, `RESULTS-rsa.md` "Optimization log", M3 Ultra):

| Version | 2048-bit instructions | 2048-bit cycles | 4096-bit instructions |
|---|---:|---:|---:|
| v1: CIOS, `InlineArray` subscripts | 385 K | 66.8 K | 1,517 K |
| v2: product scanning | 366 K | 61.1 K | 1,423 K |
| v4: pointers into a workspace | 315 K | | 1,180 K |
| v6: unrolled ×4 | 275 K | 44.2 K | 969 K |
| v8: two accumulators per column | 283 K | 41.9 K | 984 K |
| v9 (the record's final) | 292 K | 42.6 K | 1,014 K |
| 2026-12-21: CIOS in blocks of four limbs (above), `toMontgomery` by division | 185 K | 37.4 K | 683 K |
<!-- src: Bytes/Benchmarks/RESULTS-rsa.md "Optimization log" table (2048 instr., 2048 cycles, 4096 instr.), Apple M3 Ultra; v9's change (R² precomputed) is superseded by the division below, so its row is the record's last measurement, not today's design -->

#### Entering Montgomery form by long division

**The problem.** The signature s must enter Montgomery form as s·R mod n. The textbook way is one Montgomery product
with R² mod n, and v9 precomputed R² when a key was made: about a third of a verification, paid at parse time. A
certificate chain or a `.xip` uses each key once, so parse time is verification time. BoringSSL computes R² at a key's
first verification and caches it in the key.
<!-- src: Bytes/Sources/BytesCrypto/RSA.swift, `RSA.PublicKey` doc comment and `RSAModulus.toMontgomery` doc comment; Bytes/Benchmarks/RESULTS-rsa.md "v9, R² instead of R^e" -->

**The technique.** `RSAModulus.toMontgomery` computes s·R mod n directly: s·2⁶⁴ mod n, once per limb, by long division.
It normalizes n (shifts it left until its top limb's top bit is set) and s with it; estimates each quotient digit from
the top two limbs by a 2-by-1 division with the reciprocal of n's top limb, computed once (Möller and Granlund,
"Improved division by invariant integers", IEEE Transactions on Computers, 2011, algorithm 4: arm64 has no
128-by-64 divide); refines it with the third limb (Knuth's step D3, which leaves it at most one too big); subtracts q·n′
in one pass; and adds n′ back in the rare case the subtraction went negative.

```swift
// RSAModulus.toMontgomery, the quotient digit (Bytes/Sources/BytesCrypto/RSA.swift)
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
case does every time (normalized top limbs 2⁶³ − 1 and 2⁶³ over a divisor of 2⁶³, 0, …, 1), and `RSATests` uses it: the
test fails when the add-back is removed (LESSONS.md, **"Constructed inputs reach "rare" branches"**). The figure runs
the algorithm on 16-bit limbs, where the same constructed case reaches the add-back in its first step.
<!-- src: LESSONS.md "Constructed inputs reach "rare" branches"; Bytes/Tests/BytesCryptoTests/RSATests.swift, `publicOperationMatchesSecurity` (the crafted value); the 16-bit case checked by probes/co-c/check-math.mjs (add-back in 1 of 4 steps; about 80,000 steps on random 33–64-bit moduli and values, none) -->

**Measured** (M1 Max, `cmp-phase4-rsa-division`, µs):

| Row | Before | Bytes | BoringSSL | Security | Bytes ÷ best other |
|---|---:|---:|---:|---:|---:|
| RSA-2048 / 3072 / 4096 key parse | 6.4 / 13 / 22 | 0.124 / 0.133 / 0.145 | 0.295 / 0.302 / 0.322 | 6.9 / 11 / 17 | 0.42 / 0.44 / 0.45 |
| RSA-2048 / 3072 / 4096 verify PKCS #1 v1.5 | 16 / 32 / 55 | 16 / 33 / 59 | 13 / 26 / 45 | 184 / 416 / 651 | 1.23 / 1.27 / 1.31 |
| RSA-2048 / 3072 / 4096 parse and verify | | 16 / 34 / 58 | 15 / 31 / 52 | 28 / 56 / 92 | 1.07 / 1.10 / 1.12 |
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 4, RSA (baseline cmp-phase4-rsa-division)" (M1 Max), rows "public key parse", "verify PKCS #1 v1.5", "parse and verify"; swift-crypto column omitted -->

Parsing a key now costs less than half of BoringSSL's, and parse-and-verify, the common case, is within 7–12%.
Verification itself stays 1.23–1.31× behind: BoringSSL's `armv8-mont` assembly spends 6.2 instructions a product
against 9.6 here, 7 in the inner loops and about 125 a column around them (the column state's register moves).
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 4, RSA" ("7 instructions a product in the inner loops, and about 125 a column around them … 9.6 a product in all against BoringSSL's 6.2"), M1 Max -->

**Measured and rejected** (same source): the square's cross products and the reduction's products in one loop (7.7
instructions a product, the columns' own work unchanged); CIOS in plain C (clang -O3: 5,474 cycles and 26 K instructions
a 2048-bit product, twice the Swift product scanning).
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 4, RSA", "Measured and rejected"; Bytes/Sources/BytesCrypto/RSA.swift, `addSquareColumn` doc comment (7.7 against 7) -->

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

| Technique | Problem it solved | Measured effect |
|---|---|---|
| Product scanning | CIOS's two carry chains, 20 instructions for two products | 385 K → 366 K instructions (2048, M3 Ultra) |
| Pointers into a stack workspace | two compares and a branch per product from `InlineArray` subscripts | 315 K at v4 (M3 Ultra) |
| Inner loops unrolled by four | loop overhead per product | 7.25 instructions a product against 9 (M3 Ultra) |
| Two accumulators per column | each product's `adcs` waiting on the previous | −3 to −5% cycles at 2048, −8 to −10% at 4096 (M3 Ultra) |
<!-- src: Bytes/Benchmarks/RESULTS-rsa.md "Optimization log" (M3 Ultra) -->

The entry by long division, measured on the M1 Max, is the table above it: key parse 6.4–22 µs → 0.12–0.15 µs.

**When not to.** Everything here is variable time and for public values; none of it may touch a private exponent. The
two accumulators were measured at 2048 and 4096 bits only.

### 3.12 The portable builds: bitsliced AES, GHASH by integer products, renamed rounds

Without `HardwareCrypto`, the C shim's instructions are gone and BytesCrypto's portable builds run Swift alone
([§1.3](#13-three-builds-and-the-c-shim)); for crypto both portable builds compile the same Swift. The curves,
ChaCha20, Poly1305, and RSA are the same code in every build. AES, GHASH, and SHA need replacements
([CRYPTO-FOUNDATIONS §8.7](CRYPTO-FOUNDATIONS.md#87-what-the-portable-builds-do-instead)), and the competitor for them
is BoringSSL's portable C (`NoAsm`).

#### Bitsliced AES

**The problem.** The previous portable cipher computed SubBytes by inversion in GF(2⁸) on 16 lanes, constant time and
slow: 85 ms a megabyte in counter mode, 14.5× behind BoringSSL's portable C.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 9, the portable builds" ("AES was 14.5× behind (field inversion per byte on 16 lanes, 85 ms a megabyte)"); CryptoComparison/RESULTS.md "phase 9" (M1 Max), row "AES-128-CTR 1 MB" Before 85 ms -->
A table S-box would be fast and would leak the key through the cache
([CRYPTO-FOUNDATIONS §9](CRYPTO-FOUNDATIONS.md#9-constant-time)).

**The technique.** `AESBitsliced`, a port of BearSSL's `aes_ct64` (after Käsper and Schwabe): four blocks are spread
and transposed (`interleaveIn`, `ortho`) into eight 64-bit planes, plane i holding bit i of all 64 bytes. SubBytes is
then Boyar and Peralta's circuit of AND and XOR gates applied to whole planes, 64 S-boxes for each instruction;
ShiftRows is a mask-and-shift per plane, MixColumns rotations and XORs. The round keys are bitsliced once, when the key
is set up (`AESBitsliced.roundKeys`), and counter mode runs four blocks at a time. As `AESBitsliced.substitute` writes
the circuit, it is 115 two-input gates: 32 AND, 79 XOR, 4 XNOR, each one 64-bit instruction for 64 S-boxes.
<!-- src: Bytes/Sources/BytesCrypto/AESBitsliced.swift (header comment, 2026-11-29: "115 two-input gates as written here (32 AND, 79 XOR, 4 XNOR)"); counted again by the figure co-bitsliced-aes and probes/co-c/check-math.mjs on the port of `substitute` -->

**The lesson in it.** The first version held the planes in an `InlineArray<8, UInt64>`, passed `inout` through the
round helpers, and ran at 22 ms a megabyte: the compiler copied the array with `memcpy`, 33 calls a batch. As a struct's
eight stored properties (`BitPlanes`), the planes stay in registers through every inlined helper: 4.3 ms, ahead of
BoringSSL's C at 5.7. The round keys, a large constant table, are read through a pointer taken once.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 9, the portable builds" ("The first version held the planes in an `InlineArray` and ran 22 ms: 33 `memcpy` calls a batch"); LESSONS.md "A struct's fields stay in registers; an `InlineArray` passed through helpers is copied"; CryptoComparison/RESULTS.md "phase 9" (M1 Max), row "AES-128-CTR 1 MB" 4.3 ms against BoringSSL NoAsm 5.7 ms -->

```swift
// Bytes/Sources/BytesCrypto/AESBitsliced.swift
/// The eight bit planes of four blocks.
struct BitPlanes {
    var q0: UInt64 = 0, q1: UInt64 = 0, q2: UInt64 = 0, q3: UInt64 = 0
    var q4: UInt64 = 0, q5: UInt64 = 0, q6: UInt64 = 0, q7: UInt64 = 0
}
```

The figure runs the port on four blocks you type, plane by plane, and checks every block against a byte-wise AES; with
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
schedule in sixteen words at constant indices: [§3.5](#35-sha-hardware-rounds-constants-and-the-register-assignment-limit).

#### Results

| Portable build, M1 Max (`cmp-portable-noasm*`) | Before | Bytes | BoringSSL `NoAsm` | Bytes ÷ BoringSSL |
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

The hashes are the remaining gap: Swift's code for the unrolled rounds against BoringSSL's C. The portable costs
against the optimized build are in [§8.3](#83-results-the-portable-builds).

**When not to.** Never choose a portable build on Apple silicon for speed: the optimized build encrypts AES-128-CTR's
megabyte in 88 µs against the portable 4.3 ms, about 49× (arithmetic on the final run and phase 9, both M1 Max).
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: the final run" (M1 Max), "Behind" row "AES-CTR 1 MB" 88 µs (AES-128), and "phase 9" row "AES-128-CTR 1 MB" 4.3 ms; 4,300 ÷ 88 = 48.9 -->

### 3.13 Parsing without allocating: ASN.1, DER, PEM, X.509

*A result, not a technique.*

An `ASN1Element` is a tag and two ranges, the whole element and its contents, as byte offsets into the span its reader
reads (`AlignedBytesReader.readASN1Element()`). Nothing is copied, so parsing allocates nothing. `X509Certificate` is
`~Escapable`: it borrows the DER, and every field is a view of it, found in one pass. The same strict DER reader parses
keys, signatures, and certificates, and strictness is part of the design: definite shortest-form lengths, minimal
integers, `00` or `FF` booleans, no field equal to its `DEFAULT` written out, nothing after any element
(`X509Certificate` doc comment).

The cost history (one certificate, M3 Ultra, `RESULTS-scrypt-x509.md` "Parsing, per certificate"): the first version
took 14 K instructions for Apple Root CA - G3 (583 bytes, P-384, 3 extensions) and 28 K for ACCVRAIZ1 (2,007 bytes, 9
extensions). It walked the whole certificate's structure before parsing it, and checked each extension for duplicates
by parsing every earlier extension again, which is quadratic. Walking only what the parse does not read, and keeping
the extensions' identifier ranges on the stack, gave 8.1 K and 12 K: −42% and −57%.
<!-- src: Bytes/Benchmarks/RESULTS-scrypt-x509.md "Parsing, per certificate" table and the paragraph after it ("x509-v1 took 14 K and 28 K … −42% and −57%"), Apple M3 Ultra; Bytes/Sources/BytesCrypto/X509Certificate.swift, `X509Layout.init(parsing:)` comment -->
A later review found the duplicate check still re-reading past 16 extensions: 16,000 extensions (a 192 KB certificate,
parsed before its signature is checked) took 2.6 s. A certificate may now have at most 64 extensions, more is
`invalidValue`, and all their identifiers' ranges are kept in an `InlineArray<64, Range<Int>>`.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-24: X.509 extensions capped at 64"; Bytes/Sources/BytesCrypto/X509Certificate.swift, `parseExtensions` -->

In the final run (M1 Max), X.509 parsing takes 0.12–0.25× the best other's time, P-256 key DER parsing 0.38×, and PEM
0.09×. PEM is the one Bytes row that allocates: 3 mallocs, against CryptoKit's 27; BoringSSL's X.509 parse makes 178–236.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: the final run (baseline cmp-final-optimized)" (M1 Max), "Allocations and system calls" and "Ahead" ("X.509 parse (0.12–0.25)", "P-256 DER 0.38, PEM 0.09") -->
The APIs are [§2.9](#29-encodings-and-certificates).

## 4. Constant time in practice

[CRYPTO-FOUNDATIONS §9](CRYPTO-FOUNDATIONS.md#9-constant-time) says what constant time means and why; this section is
the same subject from the code: the rules the sources follow, what the compiled code shows, the processor's DIT bit as
BytesCrypto sets it today, the two tools that check it, how secrets are wiped, and what is variable time on purpose.
Nothing here is an audit (the `ChaCha20Poly1305` doc comment says it plainly: "Not independently audited"), and the
claims go only as far as the listings and records named.

### 4.1 The rules in the sources

| Rule | Where it is in the code |
|---|---|
| No table indexed by a secret | AES by `aese` or bitslicing (`AESBitsliced`); the comb and the ladder scan every entry (`combSelect`, `JacobianPoint.multiply`) |
| Masks instead of branches | `zeroMask`, `Residue.select`, `P256Field.select`, `JacobianPoint.select` (`ECField.swift`, `P256Field.swift`, `ECCurve.swift`) |
| A fixed sequence of operations per scalar | `multiply`: five doublings in every window but the top one, one addition in every window; `combMultiply`: one mixed addition every window |
| Special cases computed and selected | `addingReportingDoubling` and `addingAffine` return a doubling mask; the caller selects among sum, doubling, entry, and accumulator |
| Carries and borrows as arithmetic | `adc`/`sbb` in `P256Field`, `addWithCarry`/`subtractWithBorrow` in `ECField.swift`, Poly1305's carries as 128-bit sums' top words (`Poly1305.absorb`, `tag`: since round 2, §4.2) |
| Conditional subtraction by a mask | `P256Field.reduceOnce`, `Residue.subtractModulusIfAbove`, the end of `P256Field`'s product |
| Exponents public | `power` and `inverted` branch only on the exponent's bits (p − 2, n − 2, (p + 1)/4) |
| Tags compared without an early exit | `constantTimeEquals`: `AESGCM.open`, `ChaCha20Poly1305.open` (since 2026-11-28), the `lanes:` forms |
| No lazy global or bounds-check call in a hot function | `Bytes/codegen-gates.tsv`'s `none` rows: no `swift_once`, `swift_allocObject`, or `_checkIndex` calls |
| Secrets wiped | `secureZero` (§4.6) |
| DIT around private-key and nonce work | `withDataIndependentTiming` (§4.3) |
<!-- src: the code named in each row; Bytes/Benchmarks/RESULTS.md "2026-11-28, later" ("ChaCha20-Poly1305 compares tags with `constantTimeEquals`"); Bytes/codegen-gates.tsv -->

`constantTimeEquals` is written without an early exit:

```swift
// Bytes/Sources/BytesCrypto/SHA.swift
public func constantTimeEquals(_ a: RawSpan, _ b: RawSpan) -> Bool {
    guard a.byteCount == b.byteCount else { return false }
    var difference: UInt8 = 0
    for offset in 0..<a.byteCount {
        difference |= a.byte(at: offset) ^ b.byte(at: offset)
    }
    return difference == 0
}
```

The compiler vectorized the loop (64 bytes a pass, then 8, then 1), and the standalone function has no data-dependent
branch: every conditional branch tests the length or a loop counter, and the result is `tst w9, #0xff; cset w0, eq`
(the release object, `listings/constant-time-equals.txt`). The function is `@inlinable`, and its inlined copies in the
`open` functions were not inspected one by one.

### 4.2 Masks over branches, in the instruction stream

A mask is all ones or zero, made from a value without a branch:

```swift
// Bytes/Sources/BytesCrypto/ECField.swift
/// All ones if `value` is zero, else zero, without a branch.
@inline(__always)
func zeroMask(_ value: UInt64) -> UInt64 {
    // `value | −value` has its top bit set exactly when value ≠ 0.
    ((value | (0 &- value)) &>> 63) &- 1
}
```

and a selection is `a & ~mask | b & mask` per limb (`P256Field.select`), which the compiler turns into `csel` or `bit`.
The ladder's 16-entry table read compiles to `cmp`/`csel`/`bit` over all 16 entries, and the comb's scan to the
14-instruction NEON loop of §3.8 (the `ECKeys.swift` header records the first, checked in the compiled code on
2026-11-28; `listings/p256-comb-select.txt` shows the second).

The source can be right and the compiler can still add a branch. The check is the list of conditional branches in the
compiled functions: `Tools/calls FILE PATTERN --branches` prints each one's count, mnemonic, and direction (`back` is a
loop's), and every forward branch must test a public value: a loop counter, a bounds trap, the stack guard, a public
exponent's bit. `listings/branches.tsv` has the list for the release object:

| Function | Conditional branches (count, mnemonic, direction) |
|---|---|
| `JacobianPoint.multiply` (specialized) | 4 `b.ne` fwd, 4 `cbz` fwd, 2 `b.eq` fwd, 2 `b.ls` fwd, 1 `b.hi` fwd; 2 `b.ne`, 2 `cbnz`, 2 `tbz` back |
| `JacobianPoint.multiplyGenerator` (specialized) | 1 `b.ne` fwd |
| `JacobianPoint.combSelect` (specialized) | 1 `b.ne` fwd; 1 `b.ne` back |
| `constantTimeEquals` | 3 `b.eq` fwd, 2 `b.hs` fwd, 1 `b.ne` fwd, 1 `cbz` fwd; 3 `b.ne` back |
<!-- src: listings/branches.tsv (Tools/calls BytesCrypto.o PATTERN --branches on the release object of BytesCrypto, Xcode 27.3, Swift 6.4.4) -->

The record traced each forward branch of the P-256 and P-384 `multiply`, the scalar inversion, and the signing step
to its compare: they test loop counters, the first window, bounds traps, the stack guard, the public exponent's bits,
and the outcomes a signature makes public anyway (x(kG) ≥ n, r = 0, s = 0). That trace was of the code before phase 3,
when signing still multiplied G with `multiply`; the comb that signing and key derivation use now
(`combMultiply`, `combSelect`) was checked in the compiled code on 2026-11-28 as the `ECKeys.swift` header records
(`combMultiply` branches only on its window counter and position, `combSelect` is `cmeq`/`and`/`orr` over a fixed 64
entries), with no record of a branch-by-branch trace.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-28, latest" ("Statically (`Tools/calls --branches`, each forward branch traced to its compare) …"), M1 Max, before phase 3; Bytes/Sources/BytesCrypto/ECKeys.swift header -->
`listings/branches.tsv` lists the branches of the 2026-11-28 release object; it does not trace them.

**A defect the branch list found, after the fact.** Round 2's code review found the release object branching on
carries of the Poly1305 accumulator, which depends on the secret key r: an `adds` followed by `b.lo`. The whole-block
loop had done so since before the round, and the round's inlining of `lengths` and `tag` into `seal` and `open` added
three more such branches. The source wrote each carry as a `Bool` turned into a number, `(c ? 1 : 0)`, and the same
function compiled to `adds; b.lo` in some inlined copies and to `cset` in others: whether a carry stays arithmetic
depended on where the code was inlined, not on the source. `Poly1305.absorb` and `tag` now take every carry as a 128-bit
sum's top word:
<!-- src: CryptoComparison/RESULTS.md "2026-11-29: round 2", paragraph "Poly1305's carries without branches" (M1 Max); CryptoComparison/RESULTS.md "Round 2 in detail", "The code review's fixes"; LESSONS.md "A carry written as a `Bool` can become a branch, depending on where it's inlined" -->

```swift
// Poly1305.absorb (Bytes/Sources/BytesCrypto/ChaCha20Poly1305.swift)
let sum0 = UInt128(h0) &+ UInt128(t0)
let sum1 = UInt128(h1) &+ UInt128(t1) &+ (sum0 &>> 64)
let a0 = UInt64(truncatingIfNeeded: sum0), b1 = UInt64(truncatingIfNeeded: sum1)
h2 &+= 1 &+ UInt64(truncatingIfNeeded: sum1 &>> 64)
```

After the fix, `Tools/calls --branches` on `ChaCha20Poly1305.seal` and `open` and on `ChaCha20.seal` and `open` shows no
branch fed by an accumulator's `adds`: each remaining `b.lo`/`b.hs` follows a compare of a length or an offset. (This
is the rebuilt object; `listings/branches.tsv` predates the fix.) The lesson (LESSONS.md, **"A carry written as a
`Bool` can become a branch, depending on where it's inlined"**): write carries on secret data as arithmetic that has no
`Bool` in it, and run `Tools/calls --branches` on every function the code is inlined into, since each inlined copy is
compiled on its own, checking that every `b.lo`/`b.hs` follows a compare of a public length or offset and none follows
an `adds` on secret data.

Constant time had a price here. The empty ChaCha20-Poly1305 seal lost 20 ns: 378 → 448 cycles a seal in CryptoTiming,
because a serial carry chain replaced branches the core had predicted and run ahead of. The 64- and 1,350-byte seals got
faster (894 and 4,273 cycles), and the empty seal is still ahead of BoringSSL (0.75×, M1 Max, baseline
`cmp-round2-chacha`).
<!-- src: CryptoComparison/RESULTS.md "2026-11-29: round 2", "Poly1305's carries without branches" ("The empty seal lost 20 ns (CryptoTiming: 378 → 448 cycles …)", seal 0 B 0.75); CryptoComparison/RESULTS.md "Round 2 in detail" ("the empty seal +70 cycles, 378 → 448, and 64 and 1,350 bytes faster, 894 and 4,273 cycles"), CryptoTiming, M1 Max -->

**A borrow kept alone becomes a comparison.** The same lesson holds in the field's borrow chain. Written with two
`subtractingReportingOverflow`s, `subtractWithBorrow` is one `sbcs` a limb wherever the differences are used (§3.8, §3.9).
In `Residue.init(canonicalWords:)`, which checks a scalar against the curve's order, only the borrow out of the chain is
kept, and LLVM turns that form into a limb-by-limb comparison with an early `b.lo`: a branch on the value compared, which
here is a secret (RFC 6979's nonce candidates, imported private keys). The comparison uses `borrowOut`, the borrow
through bit 64 of a `UInt128` (`(a − b − borrow) >> 64 & 1`). Bit 127, the same value, still leaves a branch on P-384's
order, whose top three limbs are all ones; bit 64 leaves one test of the final borrow and no `b.lo` or `b.hs`.
A `nobranch` row of `Bytes/codegen-gates.tsv` holds it (§4.5).
<!-- src: Bytes/Sources/BytesCrypto/ECField.swift `borrowOut` doc comment, `Residue.init(canonicalWords:)`; LESSONS.md "A benchmark pass on the M3 Ultra" ("**Constant time**: `subtractWithBorrow` rewritten with two `subtractingReportingOverflow`s … A borrow through a UInt128's bit 127 still left one on P-384's order (top three limbs all ones); bit 64 (`>> 64 & 1`) left none"); CryptoComparison/RESULTS.md "2026-12-05" ("A review found the borrow rewrite had put a secret-dependent `b.lo` into the scalar range check") -->

One trap when tracing by hand: disassembler operands are not positional by kind. In `tbz w0, #0x3, 0x38` the branch target is the last operand (LESSONS.md,
**"Disassembler operands aren't positional by kind"**). The general technique is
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
it) enables DIT internally. [CRYPTO-FOUNDATIONS §9.3](CRYPTO-FOUNDATIONS.md#93-data-independent-timing) has the same in
full.

**What BytesCrypto does.** `withDataIndependentTiming` (internal, `@inline(__always)`) follows Apple's preferred
route: it calls `timingsafe_enable_if_supported()` before the body and `timingsafe_restore_if_supported(_:)` with its
token after, so the CPU check, the speculation barrier after the write, and per-thread nesting are Apple's. Swift's
`Darwin` module doesn't export the two functions, so `CBytesCrypto.h` includes `<timingsafe.h>` and wraps them
(Bytes targets macOS 27 and iOS 27, where the API always exists):

```swift
// Bytes/Sources/BytesCrypto/DataIndependentTiming.swift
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
// Bytes/Sources/CBytesCrypto/include/CBytesCrypto.h
BYTES_CRYPTO_INLINE uint64_t bytes_timingsafe_enable(void) {
    return timingsafe_enable_if_supported();
}

BYTES_CRYPTO_INLINE void bytes_timingsafe_restore(uint64_t token) {
    timingsafe_restore_if_supported(token);
}
```

It wraps key derivation from a private scalar (`ECPrivateKeyCore.init(scalar:)`), ECDH (`sharedSecret(with:)`, which
HPKE uses), and ECDSA signing, the nonce generator included (`nonces(e:hash:additionalData:)`, `signature(e:nonces:)`).
The API is not for async code, and every caller is synchronous (the function's doc comment). The bare register
accessors (`bytes_dit_read` and `bytes_dit_write`, an `mrs` and an `msr` by the register's generic name `S3_3_C4_C2_5`;
`DataIndependentTiming.setRegister()` and `restoreRegister(_:)` compose them) remain for reading the state in tests and
for `CryptoTiming --dit`.

**What it costs.** An enable and restore pair takes about 38 ns on the M1 Max (37.7), against 20.2 ns for the bare
`msr` pair it replaced and 29.3 with an `sb` added to that. On a P-256 signature that is noise: 61,638–61,659 cycles
before the change and 61,602–61,846 after (`CryptoTiming p256-sign`, two runs each, alternated with the binary built
before).
<!-- src: CryptoComparison/RESULTS.md "Round 2 in detail", step 4 ("An enable/restore pair costs 37.7 ns, against 20.2 ns for the old inline `msr` pair and 29.3 with `sb`") and the CryptoTiming table, row "p256-sign (DIT by `timingsafe`, 5,000 iterations, two runs each)", CryptoTiming, M1 Max, idle -->
The older measurement of the bare `msr` form, +0.08% cycles a P-256 signature and +0.2% a P-384 ECDH, came from the
run of §4.4's counts, on the curve code before phase 3.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-28, latest", M1 Max -->

**What is still open.** DIT is not set around the AEADs, the hashes, or HMAC (`DataIndependentTiming.swift`: "not the
symmetric ciphers"). At about 38 ns a call it would be 30–37% of a 0-byte AEAD message, and whether to pay that is the
user's decision, recorded as such in the round 2 plan; CryptoKit, by Apple's account, enables DIT internally.
<!-- src: CryptoComparison/RESULTS.md "Round 2 in detail", step 4 ("30–37% of a 0-byte AEAD, so the symmetric ciphers stay without DIT (the user's decision)") -->
DIT is also per thread: every operation that sets it runs on the caller's thread, and the multi-core entry points,
all of them symmetric ciphers, set none in their workers.

**The test.** `ECDSASigningTests.dataIndependentTimingIsSetAndNests` checks, through
`DataIndependentTiming.statesInScopes()`, that DIT is set inside a `withDataIndependentTiming` scope, still set
after a nested scope's restore, and back to its earlier state after the outer scope. It runs where the CPU has
FEAT_DIT and the build has `HardwareCrypto` (`.enabled(if: DataIndependentTiming.isAvailable, …)`), and is skipped
visibly elsewhere; the test it replaced checked only the restore.

Two rules from setting it (LESSONS.md, **"DIT set around the computation, not part of it"**): wrap the whole loop that
touches secrets, nonce generation and conversions included, and check the compiled code for arithmetic after the
restore. The lesson was learned with the inline `msr`, which, being a volatile write, orders memory and not registers.

### 4.4 `Tools/ct-check`: constant time by counts

**The harness.** `Bytes/Benchmarks/CryptoTiming` runs one operation many times with a chosen secret and prints the
instructions and cycles the measured loop retired, from `proc_pid_rusage`, after an unmeasured warm-up pass. Its
operations: `p256-sign` and `p384-sign` (the nonce k the secret, the key fixed), `p256-sign-key` and `p384-sign-key`
(RFC 6979's nonce, the key the secret), `p256-ecdh`, `p384-ecdh`, `p256-public-key`, `p384-public-key`, the positive
control `p256-verify-control`, and rows that only count (`rsa2048-public`, `rsa4096-public`, `rsa2048-key`, the 1 MB
hashes, and 0- and 64-byte AES-GCM and ChaCha20-Poly1305 seals). Secrets: `1`, `2`, `n-1`, `n-2`, `low-ones`
(2^(bits−1) − 1), `top` (2^(bits−1)), `random:SEED`, or hex.

**The method.** `Tools/ct-check --repeats R --per N --variant V… -- PROGRAM ARGS` runs PROGRAM once per secret and
repeat. Kernel work billed to the process only adds instructions, so each secret's count is its minimum over the
repeats. The noise is the largest gap between a secret's two smallest runs. The verdict is `same` when the spread
between the secrets' minima is within max(T, 3 × noise), and the tool exits 1 on `differs`. The noise was first the
widest spread of any secret's runs, and one interrupted run then widened the limit past a real 500-instruction
difference (LESSONS.md, **"Noise as the widest spread lets one outlier hide the signal"**). Identical runs differ by
about 170 instructions an operation from the kernel's work, 1,400 before a warm-up pass took the page faults
(LESSONS.md, **"Instruction counts from `proc_pid_rusage` include the kernel's work for the process"**).
<!-- src: Tools/README.md, `Tools/ct-check` entry; Tools/ct-check (defaults: 5 repeats, tolerance 0); Bytes/Benchmarks/CryptoTiming/CryptoTiming.swift; LESSONS.md "Signing, constant time by counts, and partial specialization" (the two bullets named) -->

**The evidence** (M1 Max, `RESULTS.md` "2026-11-28, latest"; 5 repeats, 8 secrets: 1, 2, n − 1, n − 2, 2^(bits−1) − 1,
2^(bits−1), two random): instructions per operation the same across secrets for P-256 and P-384 ECDH, signing with a
given nonce, signing with RFC 6979's nonce per key, and key derivation, with spreads of 92–221 instructions against
noise of 55–315, on operations of 1.9–8.3 M instructions. The positive control, ECDSA verification over different
digests (variable time by design), differs by 3,459 against noise 63, so the check can see a difference of that size.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-28, latest: ECDSA signing, RSA-PSS, SHA-224, and constant time checked (M1 Max)", constant-time paragraph -->

**These numbers are for older code.** That run measured the curves before the work of §3.8: before phase 0's fix and
phase 3, so with no comb, no `P256Field`, no C product, and no signed windows; its operations of 1.9–8.3 M instructions
are the regressed counts (P-256 signing then 2.04 M, today 0.206 M). After phase 3, `ct-check` reported `same` again
for the public key, signing per key and per nonce, and ECDH on both curves, and the record keeps that verdict only,
with no counts.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves" ("`ct-check`: public key, signing per key and per nonce, ECDH on both curves, the same for every secret"); Bytes/Benchmarks/RESULTS.md "2026-11-28, latest" (2.04 M) -->
The record keeps the aggregate ranges, not per-secret counts. The AEAD rows count instructions only: their "secret" is
the message's fill byte, so a `ct-check` over them says nothing about keys (`CryptoTiming.swift`).

The figure explains the method on an invented dataset, then shows the two real rows.

<!-- viz: co-ct-check -->
`Tools/ct-check`'s verdict: each secret's minimum over the repeats; noise = the largest gap between a secret's two
smallest runs; `same` when the spread of the minima is within max(T, 3 × noise). The record (M1 Max, `RESULTS.md`
"2026-11-28, latest", measured on the curve code before phase 3; the re-check after phase 3 recorded `same` with no
counts):

| Rows | Spread | Noise | Verdict |
|---|---:|---:|---|
| P-256 and P-384 ECDH, signing per nonce and per key, key derivation (8 secrets, 5 repeats) | 92–221 | 55–315 | same |
| Positive control: ECDSA verification over different digests | 3,459 | 63 (limit 189) | differs |
<!-- /viz -->

**What counts cannot see.** A secret-dependent branch whose two sides run the same number of instructions (the
static list of §4.2 catches those), and anything about addresses: two runs that touch different cache lines retire the
same instructions. Counts catch a secret-dependent loop or a path of different length.

### 4.5 `calls --branches`, `loops --require/--forbid`, and the codegen list

The third check is that the hot loops still compile to what they were designed to be. `Bytes/codegen-gates.tsv` lists
them (`CryptoComparison/codegen.txt` and its `codegen-check` until 2026-12-21, when its rows moved there), and
`Tools/codegen-gates Bytes` runs `Tools/loops` (every matching function needs an innermost loop that has every required
instruction and none of the forbidden ones) and, for its `none` and `nobranch` rows, `Tools/calls` (no call to a
forbidden callee, no conditional branch of the listed kinds) over the optimized build. The table is the list as it
stood after the phases; the file has more since (Poly1305's absorb and final reduction, scrypt, BLAKE2s, the portable
AES and SHA, `constantTimeEquals`, the P-256 selects), and `Bytes/ct-gates.tsv` is the count check's list (§4.4).

| Pattern | Requires | Forbids |
|---|---|---|
| `AES.counterModeBatches12` | `aese`, `aesmc`, `eor3` | `bl`, `blr` |
| `AES.counterModeBatches(` | `aese`, `aesmc` | `bl`, `blr` |
| `AESGCM.sealBatches`, `openBatches` | `aese`, `aesmc`, `pmull`, `pmull2` | `bl`, `blr` |
| `AESGCM.absorbBatches` | `pmull`, `pmull2` | `bl`, `blr` |
| `static ChaCha20.xor` | `add.4s`, `eor.16b`, `usra.4s`, `rev32.8h` | `bl`, `blr` |
| `static ChaCha20.seal`, `open` | `add.4s`, `eor.16b`, `usra.4s` | `bl`, `blr` |
| `SHA1.compressWithInstructions` | `sha1c`, `sha1p`, `sha1m`, `sha1su0`, `sha1su1` | `bl`, `blr` |
| `SHA256.compressWithInstructions` | `sha256h`, `sha256h2`, `sha256su0`, `sha256su1` | `bl`, `blr` |
| `SHA512Core.compressWithInstructions` | `sha512h`, `sha512h2`, `sha512su0`, `sha512su1` | `bl`, `blr` |
| `RSAModulus.multiply`, `square`, `reduce` | `umulh`, `adcs`, `cinc` (the four-limb window; `cinc` keeps `square`'s doubling loop from meeting it) | `bl`, `brk`, stack operands in the window loop |
| `RSAModulus.toMontgomery` | `umulh`, `adcs`, `sbcs` | `bl`, `brk`, stack operands |
| `JacobianPoint.combSelect` | `cmeq.2d`, `and.16b`, `orr.16b` | `bl`, `blr` |
| the curve, field, AEAD, hash, HMAC, PBKDF2, scrypt, and RSA functions | | calls to `_checkIndex` |
| the curve and field functions, `AESGCM` seal and open, ChaCha20, the SHA compressions, and RSA | | calls to `swift_allocObject`, `swift_once` |
| `Residue.init(canonicalWords:)` | | a conditional branch of the kinds `b.lo`, `b.hs`, `b.hi`, `b.ls`, `b.lt`, `b.ge`, `b.gt`, `b.le` (`nobranch`) |
<!-- src: CryptoComparison/codegen.txt as of 2026-12-20 (retired 2026-12-21; its rows are in Bytes/codegen-gates.tsv) -->

The last row is a different kind of line: `nobranch PATTERN KINDS` runs `Tools/calls --branches` and fails if a matching
function has a conditional branch of those kinds. It holds the range check of §4.2's borrow: one test of the final
borrow, no comparison limb by limb.

The `_checkIndex` row is what would have caught §3.8's regression the day it happened. None of these lines is a constant-time
check by itself; together with `ct-check` and the branch list they cover different failures: a changed path length, a
secret-dependent branch, and a loop that quietly stopped being the loop that was measured. DIT has a test of its own,
`dataIndependentTimingIsSetAndNests` (§4.3).

### 4.6 Wiping secrets

Clearing a buffer that is about to be freed or leave scope is a dead store, and the optimizer may delete it.
BytesCrypto clears secrets in one place, `secureZero`, which calls `memset_s` (C11, K.3.7.4.1) on Darwin and
`explicit_bzero` with glibc (`Secrets.swift`). It is used for scrypt's scratch, `SecretBytes`' storage in its `deinit`,
`withRawRepresentation`'s stack buffer, HMAC's padded key (`HMAC.init(key:)`) and its keyed states (`HMAC.wipe()`),
RFC 6979's K and V (`DeterministicNonces.wipe()`) and its candidate T, the private-key candidates in
`ECPrivateKeyCore.init(using:)`, and the decoded DER of a PEM private key. Clearing HMAC's padded key costs about 60
instructions a MAC made: +4.8% on HMAC-SHA256 over 64-byte messages, +5.2% on HKDF (M1 Max), kept.
<!-- src: Bytes/Sources/BytesCrypto/Secrets.swift (`secureZero`), call sites in KeyDerivation.swift, ECDSASigning.swift, ECKeys.swift, Scrypt.swift; Bytes/Benchmarks/RESULTS.md "2026-11-28, latest" ("HMAC clears its padded key"), M1 Max -->

Wiping one copy is only as good as the copies on the way (LESSONS.md, **"Wiping one copy is only as good as the
copies on the way"**): the review found a key still in the file's bytes and in PEM's decoded DER after `SecretBytes`
took its copy. BytesCrypto clears the DER it decodes from a PEM private key (`ECPrivateKeyCore.init(pem:)`), and a
caller should clear its own buffers the same way (`secureZero(_:)` is public). A `String` cannot be cleared: a private key read
as PEM text leaves that text to the allocator (the `SecretBytes` doc comment says so). Why `SecretBytes` is a class and
not a `~Copyable` value is [§2.10](#210-secrets).

### 4.7 What is variable time, deliberately

[CRYPTO-FOUNDATIONS §9.4](CRYPTO-FOUNDATIONS.md#94-what-is-deliberately-variable-time) lists the cases; here is why
each is safe as the code uses it.

**Verification.** ECDSA and RSA verification handle only public values: the key, the message, the signature. The NAFs,
the branching formulas, the binary inversion of s (§3.10), and RSA's long division and public exponent (§3.11) leak
nothing an attacker does not already have. The rule is in the code's comments at each site: for public values only.

**scrypt.** ROMix's second loop reads V[j] at an index computed from the data, which depends on the password: its
memory accesses are password-dependent by design, the price of being memory-hard
([§3.7](#37-scrypt-memory-and-a-chain-that-stays-scalar), [CRYPTO-FOUNDATIONS §5.6](CRYPTO-FOUNDATIONS.md#56-scrypt)).
Where an attacker can watch the cache of the machine deriving the key, a data-independent design is the answer:
Argon2id computes its first pass's first two slices with Argon2i's data-independent indexing
([RFC 9106 §3.4.1.3](https://www.rfc-editor.org/rfc/rfc9106#section-3.4.1.3)). BytesCrypto does not implement Argon2.

**Parsing.** Reading a private key checks its range with ordinary comparisons, and compares an embedded public key
with the derived one without masks (the `ECKeys.swift` header). Both answer only whether the key is well formed. The
key derivation itself, d·G, runs in constant time under DIT.

## 5. Allocation-free, syscall-free, and typed errors

Every single-threaded operation BytesCrypto measures runs without a heap allocation and without a system call: a seal,
an open, a hash, a signature, a key derivation, a certificate parse. The one exception is PEM decoding (3 mallocs, for
the decoded DER array). The multi-core forms are unmeasured, not zero: Dispatch's threads may allocate and make system
calls, and the final run has no allocation rows for them (at the starting point, scrypt on 4 lanes made 7 mallocs and
6 system calls). This section shows how that is checked (5.1), which constructs
produce the zeros (5.2), the traps that broke them along the way (5.3), and how errors travel without allocating (5.4).
The general techniques are in [OPTIMIZATION.md §6](OPTIMIZATION.md#6-allocation-free-code); what a gate measures is in
[FOUNDATIONS.md §5.3](FOUNDATIONS.md#53-allocation-gates).

### 5.1 The gates, and the two baselines

A **zero-malloc gate** is a package-benchmark threshold file in a package's `Thresholds/` directory holding
`"mallocCountTotal" : 0` for one `Allocations:` benchmark: `swift package benchmark thresholds check` fails (nonzero
exit) if that row's p90 malloc count rises above zero; a plain benchmark run doesn't consult the thresholds. BytesCrypto has nineteen, all at zero:

| Gate (`Thresholds/…p90.json`) | What it covers |
|---|---|
| `CompressionBenchmarks.Allocations:AES_GCM_seal_open_16KB`, `…ChaCha20_Poly1305_seal_open_16KB` | both AEADs, sealing and opening |
| `…Hashes_HMAC_HKDF`, `…PBKDF2_SHA1`, `…Scrypt_N1024_r8_p2_scratch` | the hashes, HMAC, HKDF, PBKDF2, scrypt with the caller's scratch |
| `…ECDH_P256`, `…ECDH_P384`, `…ECDSA_verify_P256`, `…ECDSA_verify_P384`, `…HPKE_open_P256` | the curves and HPKE |
| `…RSA_verify_2048`, `…RSA_public_key_2048_parse` | RSA PKCS #1 v1.5 verification and key parsing |
| `…TLS_seal_open`, `…Pipeline_deflate_TLS_send`, `…Pipeline_TLS_inflate_receive` | TLS record protection, alone and in compression pipelines |
| `…X509_parse_and_read_ACCVRAIZ1`, `…X509_parse_and_read_G3` | X.509 parsing and reading every field |
| `BytesBenchmarks.Allocations:ECDSA_sign_P256_and_P384`, `…RSA-PSS_verify_2048` | ECDSA signing, RSA-PSS verification |
<!-- src: the threshold files in BytesCompression/Thresholds/ and Bytes/Thresholds/ (read 2026-11-28; every crypto file holds "mallocCountTotal" : 0); Bytes/Benchmarks/RESULTS.md "Crypto cleanup (2026-11-19)" (the AEAD, TLS, hash, HMAC, HKDF, PBKDF2, ECDSA/ECDH P-384, HPKE, and pipeline gates "all still 0", M3 Ultra) and "2026-11-28, latest" ("Signing and PSS verification allocate nothing (two new zero gates)", M1 Max) -->

The gates live in the packages that use the API: BytesCompression's `CompressionBenchmarks` measures the public API from
another package, as a client calls it. A malloc count doesn't depend on the clock, but the records name their machines
anyway: the older gates were last recorded at zero on the M3 Ultra (2026-11-19), and the signing and PSS gates were added
on the M1 Max (2026-11-28).
<!-- src: Bytes/Benchmarks/RESULTS.md "Allocation checks" ("Fails (nonzero exit) … `benchmark thresholds check --filter 'Allocations:.*'`"), "Crypto cleanup (2026-11-19)" ("all still 0") and "2026-11-28, latest" -->


CryptoComparison (§8) counts allocations and system calls for every implementation, in rows of their own. Each timing
row `ROW: IMPLEMENTATION` has a twin `Allocations: ROW: IMPLEMENTATION` that measures only `mallocCountTotal` and
`syscalls`, single-threaded, apart from the timing. The split matters twice: package-benchmark's malloc interposer
costs about 10% and shifts instruction counts, so a row that counts mallocs can't also be timed; and `syscalls` is
process-wide on Darwin, so Dispatch's thread wake-ups count against whatever row is running. Rows that run on several
threads have no allocation row at all.
<!-- src: CryptoComparison/Benchmarks/CryptoComparisonBenchmarks/CryptoComparisonBenchmarks.swift, `register(_:_:_:isSmall:checks:threaded:_:)` and the `counting` configuration; CryptoComparison/RESULTS.md "Method" ("the malloc interposer costs ~10% and shifts instructions, and `syscalls` is process-wide on Darwin (GCD wakeups count)") -->

The two complete runs of the comparison, side by side (M1 Max; mallocs per operation):

| Implementation | Starting point (`cmp-before-optimized`) | Final run (`cmp-final-optimized`) |
|---|---|---|
| Bytes | none on every row but PEM parsing (3) and scrypt on 4 lanes (7 mallocs, 6 system calls) | none on every row that has an allocation row but PEM parsing (3) |
| CryptoKit | AEADs 26–32 a message | AEADs 26–32; HPKE 151; PEM parsing 27 |
| swift-crypto | AEADs 4–9 | AEADs 4–9; HPKE 137–138 |
| BoringSSL | X.509 parse 178–208 | X.509 178–236; RSA 5–27; HPKE 43–53 |
| Security | key generation 24,000–36,000 and 45 system calls | key generation 24,000–36,000 and 45 system calls |
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: the starting point" and "2026-11-28: the final run", the allocation paragraphs (M1 Max); the cells the record doesn't spell out read from the baselines with `Tools/bench-table CryptoComparison --pivot Bytes --metric 'Malloc \(total\)' --filter '^Allocations' cmp-final-optimized` and `--metric '(?i)sys'` on both baselines (CryptoKit HPKE 151, swift-crypto HPKE 137–138, CryptoKit PEM 27; Security's P-256 and P-384 key generation 24,000 and 36,000 mallocs and 45 system calls in both runs) -->

Security's key generation makes 45 system calls in both runs; no Bytes row makes one. The scrypt row on four lanes lost its allocation row between the runs
(threaded rows have none), which is why it leaves the Bytes cell: the multi-core rows are unmeasured in the final run,
not zero.

### 5.2 Where the zeros come from

No single trick produces the zeros. Each operation's state has a fixed size known when the code is compiled, so it can
live on the stack or in the caller's memory, and the API is shaped so that the caller provides whatever has a size known
only at run time.

- **Results as `InlineArray` values.** A tag is `InlineArray<16, UInt8>` (`AESGCM.seal(_:nonce:authenticating:)`), a
  digest `InlineArray<32, UInt8>` (`SHA256.finalize()`, `SHA256.hash(_:)`), a public key's X9.63 form
  `InlineArray<65, UInt8>` (`P256.PublicKey.x963Bytes`). Returned values go in registers or the caller's stack frame.
- **State as stored values.** `HMAC` holds its keyed hash state by value (`HMAC.inner`), so a MAC per message is a copy
  of a struct. In the hardware build, `AESGCM` computes its hash key's powers once, in `init(key:)`, into `powers` and `powerSums`, two
  `InlineArray<9, SIMD2<UInt64>>` (H¹…H⁹ and each power's halves XORed for Karatsuba): 288 bytes inside the value. (A portable `AESGCM` holds only the cipher and H.)
- **Spans in, spans out.** Messages are `inout MutableRawSpan`, inputs `RawSpan`, outputs `inout MutableRawSpan`: the
  caller owns every buffer, and sealing and opening work in place.
- **Stack workspaces.** RSA's Montgomery arithmetic runs on pointers into one stack `InlineArray`
  (`RSAModulus.withWorkspace`), sized by the modulus' limb count, a generic value parameter (`RSAModulus<limbs>`).
- **Scratch from the caller.** scrypt's table, 16 MiB at N = 2¹⁴ and r = 8, comes from the caller:
  `Scrypt.scratchByteCount(cost:blockSize:parallelism:lanes:)` sizes it and
  `Scrypt.deriveKey(password:salt:cost:blockSize:parallelism:lanes:scratch:into:)` uses it.
- **Contexts as values, dispatch without existentials.** TLS and HPKE pick their cipher at run time through `KeyedAEAD`,
  an internal struct of two optionals (`AESGCM`, `ChaCha20Poly1305`) whose `mutating` methods are `@inline(__always)`: no
  protocol existential, no box, and the cipher reached in place instead of copied out of a record protection's storage.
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

PEM parsing is the one measured Bytes row that allocates (3 mallocs, against CryptoKit's 27): its decoded DER is an array.

### 5.3 The traps met

Each of these broke a zero, or added a hidden runtime call to a hot path, at some point in BytesCrypto's history. Each
has a symptom you can measure and a tool that finds it.

| Trap | Symptom | What finds it | Fix | Source and machine |
|---|---|---|---|---|
| A function past the inliner's budget keeps `InlineArray`'s index checks as calls, even for constant indices | P-256 ECDH at 1.94 M instructions, back to 0.816 M after the fix; 5,383 call sites of `specialized InlineArray<>._checkIndex` in the ladder | `Tools/calls --callee _checkIndex`; `codegen.txt`'s `none … '_checkIndex'` line | `JacobianPoint.doubled` and `addingDistinct(_:)` `@inline(never)`, each small enough to fold its own checks | plan, review finding 1 and Progress phase 0 (`CryptoTiming`, M1 Max) |
| An `InlineArray` passed through helpers is copied | bitsliced AES: 33 `memcpy` calls a batch, 22 ms a megabyte | `Tools/calls --callee memcpy` | the eight planes as a struct's eight stored properties (`BitPlanes`): 4.3 ms | plan Progress phase 9 (M1 Max) |
| One generic parameter left unbound keeps everything below it unspecialized | a P-256 signature at 14.9 M instructions against 2.04 M | `Tools/calls --callee 'specialized\|witness'`, instructions per operation | the part generic in the hash alone (the nonce's HMAC) split from the curve arithmetic, which is called where every type is known | `Bytes/Benchmarks/RESULTS.md` "2026-11-28, latest" (M1 Max) |
| State captured by nested functions lives in memory behind access checks | SHA-512's first version: 12 `swift_beginAccess` calls a block, 638 instructions a block against 519 without them | `Tools/loops` instruction count, `Tools/calls` | structs with `mutating` methods (`SHA512Pairs`, `SHA512Window`) | `Bytes/Benchmarks/RESULTS.md` "Crypto cleanup (2026-11-19)" (M3 Ultra) |
| `InlineArray.subscript(unchecked:)` and `.span` on a `borrowing` parameter copy the array first | RSA: 256–512 bytes copied per call | the instruction count, then the disassembly | pointers into one stack workspace (`RSAModulus.withWorkspace`), each index's range stated at its `unsafe` | `RESULTS-rsa.md` "v4" (M3 Ultra) |
| A lazily computed global is a `swift_once` check on every read | verification's generator table, the one failure of the first codegen check | `codegen.txt`'s `none … 'swift_allocObject\|swift_once'` line | literal tables written by `CryptoTables` (`ECGeneratorTables.swift`), static data in `__DATA,__const` | plan Progress phases 1–3, review finding 8 |
| Strict memory safety on a class with pointer storage | the compiler flags `SecretBytes` ("has storage involving unsafe types") | the compiler | `@safe` on the class; every read of the stored pointer, even its count, marked `unsafe` | LESSONS.md "Strict memory safety on a class with pointer storage" |
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 0, the curves' 2.4× regression", "the starting point" (the harness paragraph), "phase 3, the curves", "phase 9, the portable builds"; Bytes/Benchmarks/RESULTS.md "2026-11-28, latest" and "Crypto cleanup (2026-11-19)"; Bytes/Benchmarks/RESULTS-rsa.md "Optimization log", v4; CryptoComparison/codegen.txt; Bytes/Sources/BytesCrypto/Secrets.swift (`@safe public final class SecretBytes`); LESSONS.md "A function past the inliner's budget keeps `InlineArray`'s index checks as calls", "A struct's fields stay in registers; an `InlineArray` passed through helpers is copied", "One generic parameter left unbound keeps everything below it unspecialized", "Strict memory safety on a class with pointer storage" -->

Two of these deserve a sentence more. The 2.4× regression in the curves came from a change to access levels alone
(`internal` to `package`), which moved the inliner's decisions; no line of the ladder changed. And the partial
specialization trap is invisible in the source: `signature<H: HashFunction>(digest:hashedWith:)`, called from another
module with `H` still generic, ran its whole body generic, curve arithmetic included, although the curve was concrete.
Swift does not specialize a function for some of its generic parameters and not others. [CO §3.10](#310-ecdsa-verification-and-signing)
has the signing side of that story; [OPTIMIZATION.md §5](OPTIMIZATION.md#5-inlining-and-specialization) has the
mechanism.

The other hidden allocations the repository's rules list apply here too: a `var` pointer assigned in branches and
borrowed by a span is heap-boxed, and nested functions that capture state are boxed. `Tools/calls … --callee
swift_allocObject` on new hot code finds both.
<!-- src: AGENTS.md "Hidden allocations" -->

### 5.4 Typed throws and the error model

Every throwing API names its error type, so a failure costs no allocation and the caller switches on cases.

- **`throws(BytesError)`** on the AEADs' `open`, on parsing (keys, signatures, DER, PEM, X.509), on RSA key
  construction, on `Scrypt`, and on `HPKE`.
- **`throws(TLSAlert)`** on record protection (`TLSRecordProtection.seal` and `open`,
  `TLSRecordSealer.updateKeys(requestingPeerUpdate:)`): the alert to send is the error.
- **`BytesError` on the `ByteTransform` stages.** `TLSRecordSealer` and `TLSRecordOpener` conform to Bytes'
  pipeline protocol, whose failure type is `BytesError`. `TLSRecordSealer` throws `.invalidValue`. `TLSRecordOpener`
  throws `.mismatch` for a record that fails authentication, `.insufficientData` for a stream that ends inside a record,
  and `.invalidValue` otherwise. Both keep the TLS reason in `alert`.

`BytesError` has nine cases. BytesCrypto throws five:

| Case | When |
|---|---|
| `.mismatch` | a tag didn't match (an AEAD's or HPKE's `open`, a TLS record); a DER element of an unexpected type |
| `.invalidValue` | a parameter out of range (scrypt's N, r, p), malformed DER or PEM, a tag that isn't 16 bytes, a message over the limit on `open`, more than 64 X.509 extensions |
| `.insufficientCapacity` | scrypt's scratch smaller than `scratchByteCount` says |
| `.insufficientData` | an element, key, or TLS record cut short; PEM text with no block; a sealed HPKE message shorter than its tag |
| `.trailingData` | bytes after a complete DER element where the format allows none |

`.limitExceeded`, `.unsupported`, `.checksumMismatch`, and `.misaligned` appear in no BytesCrypto source; `.limitExceeded` is
thrown nowhere in Bytes.
<!-- src: Bytes/Sources/Bytes/BytesReader.swift (`public enum BytesError`, nine cases); `rg 'throw \.' Bytes/Sources/BytesCrypto` (mismatch, invalidValue, insufficientCapacity, insufficientData, trailingData, and TLSAlert cases) and `rg limitExceeded Bytes/Sources` (only its declaration), 2026-11-28; TLSRecord.swift (`TLSRecordOpener.transform`: `throw error == .badRecordMAC ? .mismatch : .invalidValue`, `.insufficientData` with `decodeError`); ASN1DER.swift and X509Certificate.swift (`.mismatch` for an unexpected tag); DER.swift (`PEM.decode`); HPKE.swift (`open(_:authenticating:)`); X509Certificate.swift and Bytes/Benchmarks/RESULTS.md "2026-11-24: X.509 extensions capped at 64" -->

**Why `do throws(E)`.** A plain `do { } catch` around a call that throws a typed error catches `any Error`, and
converting the error to an existential boxes it: a heap allocation on the failure path, and lost type information on
every path. `do throws(E)` keeps the clause typed ([FOUNDATIONS.md §4.8](FOUNDATIONS.md#48-typed-throws-and-error-boxing),
[OPTIMIZATION.md, technique 4](OPTIMIZATION.md#technique-4-typed-throws-without-boxing)). BytesCrypto uses the form where
it translates errors. `PEM.decodeBase64` runs Bytes' Base64 decoder inside `do throws(LocatedBytesError)` and maps any
failure to `.invalidValue`; `TLSRecordSealer.transform` runs its loop inside `do throws(TLSAlert)` and, on failure,
stores the alert and throws `.invalidValue`. A caller does the same:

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

One M3 Ultra core seals TLS records at 6.4 GB/s with AES-128-GCM and 2.3 GB/s with ChaCha20-Poly1305. A long message
can go further on several cores, but an AEAD's tag covers the whole message, so the cores have to cooperate without a
second pass over the data. This section shows how BytesCrypto splits a message (6.1), how each lane finds its counter
(6.2), the algebra that joins the lanes' MACs (6.3, 6.4), how a failed open stays safe (6.5), the two older forms of
parallelism, TLS records and scrypt (6.6), and the measurements (6.7). The counter layouts are
[CRYPTO-FOUNDATIONS §3.4](CRYPTO-FOUNDATIONS.md#34-counter-mode-and-its-three-layouts); GHASH and Poly1305 are §4.2 and §4.5 of
[CF §4](CRYPTO-FOUNDATIONS.md#4-authenticated-encryption-gcm-chacha20-poly1305). This
section replaces [OPTIMIZATION.md's "TLS records sealed in parallel"](OPTIMIZATION.md#tls-records-sealed-in-parallel).
<!-- src: OPTIMIZATION.md "TLS records sealed in parallel", whose source comment names Bytes/Benchmarks/RESULTS.md and baseline m3-final (M3 Ultra): 1-lane AES-128-GCM 6.4 GB/s and ChaCha20-Poly1305 2.3 GB/s sealing 4 MB records -->

### 6.1 Chunks, lanes, and the thresholds

A **lane** is one iteration of `DispatchQueue.concurrentPerform`, which Dispatch runs on its worker threads; a **chunk** is the part of the message one lane handles.
`parallelChunks(_:lanes:unit:minimum:)` decides both from lengths alone:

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
  the caller's thread. The 64 KiB threshold wasn't tuned: `minimumChunk`'s doc comment estimates a few microseconds for
  a lane's wake-up and the combining, and no record measures it. What is measured says the cost per call is larger: in
  the final run AES-128-CTR over 1 MB takes 61 µs on 8 lanes against 88 µs serially, where a linear split would take
  about 11 µs, so tens of microseconds a call don't scale (arithmetic on the final run's two rows, M1 Max).
- **Unit:** every chunk but the last is a whole number of the serial code's batches, so each lane runs the serial
  stitched loop from its first byte: **192 bytes** for AES-CTR (the twelve-block kernel), **128** for AES-GCM (the
  eight-block stitched loop), **512** for ChaCha20-Poly1305 (the eight-block loop, 64 bytes a block).
- **Default:** `ParallelCiphers.defaultLanes` is the performance cores (`sysctlbyname("hw.perflevel0.logicalcpu")`), or
  every online core where the system doesn't say.
- **Blocking:** the calls block their thread until every lane is done. From Swift concurrency that holds a
  cooperative-pool thread for the message's time; the source comment says to call them from a dedicated thread or to
  offload them with BytesAsync's `offloaded(to:)` ([OPTIMIZATION.md, BytesAsync's offload](OPTIMIZATION.md#42-bytesasync-offloading-synchronous-work)).
<!-- src: Bytes/Sources/BytesCrypto/ParallelCiphers.swift: the header comment, `ParallelCiphers.maximumLanes` (32), `minimumChunk` (64 × 1024, and its doc comment), `defaultLanes`, the `unit:` arguments 192, 128, 512 in `AES.counterMode(_:counter:lanes:)`, `AESGCM.seal(…, lanes:)`, `ChaCha20Poly1305.seal(…, lanes:)`; `Tools/bench-table CryptoComparison --pivot Bytes --metric 'wall clock' cmp-final-optimized`, AES-128-CTR 1 MB: 88 µs serial, 61 µs on 8 lanes (88 / 8 = 11), M1 Max -->

The API is the serial API plus `lanes:` ([CO §2.11](#211-multi-core-entry-points)), and its result is byte for byte the
serial result:

```swift
let aead = AESGCM(key: key.span.bytes)
var span = message.mutableSpan
var bytes = MutableRawSpan(mutating: &span)
let tag = aead.seal(&bytes, nonce: nonce.span.bytes, authenticating: aad.span.bytes, lanes: ParallelCiphers.defaultLanes)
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
([CF §4.1](CRYPTO-FOUNDATIONS.md#41-authenticating-with-a-polynomial-universal-hashing)):

```text
y₀ = 0,  yᵢ = (yᵢ₋₁ ⊕ Xᵢ)·H                     so   y_m = X₁·Hᵐ ⊕ X₂·Hᵐ⁻¹ ⊕ … ⊕ X_m·H

Cut after block k; chunk B, the blocks after the cut, has L = m − k blocks.
GHASH of chunk A from zero:  g_A = X₁·Hᵏ ⊕ … ⊕ X_k·H
GHASH of chunk B from zero:  g_B = X_(k+1)·Hᴸ ⊕ … ⊕ X_m·H

g_A·Hᴸ = X₁·Hᵏ⁺ᴸ ⊕ … ⊕ X_k·H¹⁺ᴸ = the first k terms of y_m
y_m    = g_A·Hᴸ ⊕ g_B
```

With more chunks the same step repeats in order: start from the GHASH of the associated data, then for each chunk
y ← y·Hᴸ ⊕ g, where L is that chunk's block count and g its GHASH from zero. No byte of the message is read twice. In
the code, each lane returns its chunk's g (`AESGCM.sealChunk`, `openChunk`), and `AESGCM.combine` folds them:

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
The figure computes GHASH in GF(2¹²⁸) and Poly1305 mod 2¹³⁰ − 5 with live big-integer arithmetic. It animates the data
flow first: the message's blocks are cut into chunks (the first six are drawn), each chunk goes to its own lane and is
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

**Poly1305, RFC 8439 §2.5.2** (r = `806d5400e52447c036d555408bed685` clamped; "Cryptographic Forum Research Group" as three
blocks m₁, m₂, m₃, each with its 2^(8·length) bit), cut 2 + 1:

| Chunk | Blocks | Factor | g (from zero) | h after the chunk |
|---|---|---|---|---|
| 1 | m₁, m₂ | (none: the first chunk starts from 0) | `2d8adaf23b0337fa7cccfb4ea344b30de` | `2d8adaf23b0337fa7cccfb4ea344b30de` |
| 2 | m₃ | r¹ | `17dab8adcce0b919abba0cbfa53974938` | `28d31b7caff946c77c8844335369d03a7` |

h + s mod 2¹²⁸, as 16 little-endian bytes, is `a8061dc1305136c6c22b8baf0c0127a9`, the tag RFC 8439 prints. The figure's
second tab shows the measured rows of §6.7 as bars, one lane against eight.
<!-- /viz -->
<!-- src: the values computed by probes/co-d/check-combine.mjs (node, BigInt), which also checks GHASH against node:crypto's AES-GCM tag (tag ⊕ E(K, J₀)) and Poly1305 against node's ChaCha20-Poly1305 tags; published values: McGrew and Viega, "The Galois/Counter Mode of Operation (GCM)" (2005 revision), Appendix B, test case 3 (GHASH 7f1b32b81b820d02614f8895ac1d4eac); RFC 8439 §2.5.2, https://www.rfc-editor.org/rfc/rfc8439#section-2.5.2 (clamped r 806d5400e52447c036d555408bed685, tag a8:06:1d:c1:30:51:36:c6:c2:2b:8b:af:0c:01:27:a9) -->

### 6.4 Combining Poly1305: h ← h·rᴸ + g mod 2¹³⁰ − 5

Poly1305's accumulator follows the same recurrence with integer arithmetic mod p = 2¹³⁰ − 5: h ← (h + mᵢ)·r. The
derivation of 6.3 carries over with ⊕ replaced by + mod p, so a chunk's accumulator from zero, g, joins as
h ← h·rᴸ + g (§4.5 of [CF §4](CRYPTO-FOUNDATIONS.md#4-authenticated-encryption-gcm-chacha20-poly1305) builds the field). One detail changes the
arithmetic:

- **rᴸ isn't clamped.** The serial `Poly1305.absorb` multiplies by r in radix 2⁶⁴ and relies on the clamp: RFC 8439
  clears r's top four bits of every 32-bit word and the low two bits of its upper three words, so the products' sums
  stay small enough to fold with `s1 = r1 + r1 >> 2` ([CO §3.4](#34-poly1305-limbs-and-stitching-with-chacha20)). A
  power of r has no such shape. The combination therefore uses a general product, `Poly1305.multiply`: it takes three
  64-bit words (each value below 2¹³²), splits each into **five 26-bit limbs** (poly1305-donna-32's product, every column
  sum below 2⁶¹), and returns three words **partially reduced, below 2¹³¹**. rᴸ comes from `Poly1305.power`,
  square-and-multiply on the public L.
- **Padding and lengths as in one pass.** The associated data is absorbed first with its padding (`mac.blocks(aad)`),
  the lanes MAC the ciphertext from zero (every chunk but the last a multiple of 512 bytes, so whole 16-byte blocks), the
  last chunk's partial block counts as one, and the lengths block follows the combination (`mac.lengths`).
<!-- src: Bytes/Sources/BytesCrypto/ParallelCiphers.swift, `Poly1305.combine`, `add`, `power`, `multiply` (doc comment: "five 26-bit limbs each (poly1305-donna-32's product), which, unlike absorb(_:_:)'s, needs no clamped factor. Every column sum stays below 2⁶¹"), and `ChaCha20Poly1305.seal(…, lanes:)`; RFC 8439 §2.5 (the clamp), https://www.rfc-editor.org/rfc/rfc8439#section-2.5 -->

The general product had a defect that every whole-message test missed: a rare final carry. The differential tests
compared whole messages, sealed on lanes and serially, and passed; the carry needed operands near the limbs' extremes,
which random messages don't produce. `ParallelCiphersTests.poly1305ProductMatchesReference` tests the product directly,
against schoolbook multiplication and repeated folding, on inputs up to 2¹³²: each of 12 constructed values (limbs at
their extremes) and 400 random ones multiplied by the first 40 of them, and it caught the carry. The lesson generalizes: test arithmetic directly, not only through the protocol
built on it.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 8, multi-core" ("the whole-message tests missed a dropped carry that this caught"); LESSONS.md "Parallel MACs combine by powers"; Bytes/Tests/BytesCryptoTests/ParallelCiphersTests.swift, `poly1305ProductMatchesReference` (its value list and 400 random values) -->

### 6.5 Open on lanes: restore on a bad tag

`open(…, lanes:)` keeps the serial contract: when it throws `.mismatch`, the buffer holds the ciphertext it was called
with. Each lane hashes (or authenticates) its chunk and decrypts it in the same pass, reading each block before
overwriting it, so the lanes finish with the plaintext in place and the partial MACs in hand. The tag is computed from
the combination and compared with `constantTimeEquals`. On a mismatch the whole message is encrypted back with the same
keystream, on the lanes: AES-GCM calls `AES.counterMode(_:counter:lanes:)` from the first counter block, ChaCha20-Poly1305
calls its `restore`, which XORs every chunk's keystream again. Nothing returns before the check.
<!-- src: Bytes/Sources/BytesCrypto/ParallelCiphers.swift, `AESGCM.open(…, lanes:)` ("The same keystream again: the ciphertext, as it was"), `ChaCha20Poly1305.open(…, lanes:)` and `restore(_:chunks:chunkSize:nonce:)` -->

During the call the buffer briefly holds a forged message's decryption, so no other thread may read it while `open`
runs; the doc comments say so. The tests forge the tag of every parallel case (every key size, every length around the
split, every lane count) and require the buffer to come back byte for byte, then open the genuine tag. Data
Independent Timing, which is per thread, isn't set in the AEADs at all today ([CO §4.3](#43-data-independent-timing)), so
the lanes inherit nothing to set.
<!-- src: Bytes/Sources/BytesCrypto/ParallelCiphers.swift (doc comments of the `open(…, lanes:)` forms); Bytes/Tests/BytesCryptoTests/ParallelCiphersTests.swift, `aesGCM(lengths:lanes:)` and `chaCha(lengths:lanes:)` (forged tag byte, `#expect(opened == serial, "…: restored")`); `rg withDataIndependentTiming Bytes/Sources/BytesCrypto` (ECDSASigning.swift and ECKeys.swift only) -->

### 6.6 TLS records and scrypt

**TLS records** were BytesCrypto's first parallel code, and they need no MAC combination at all. A TLS 1.3 record's nonce
is the IV XORed with its 64-bit sequence number, and nothing else ties records together, so once each record's sequence
number is fixed, records can be sealed in any order. Full records (16 KB of content less padding) have a known size, so
each one's place in the output is known before any is sealed. With `TLSRecordSealer.sealingLanes` above 1,
`transform` seals a batch of full records straight into the output:

- the batch is as many full records as the input holds and the output has room for, never past the key's record limit
  (the sealer then sends a KeyUpdate in the serial path), and at least `minimumParallelRecords` (4) of them;
- `TLSRecordProtection.sealInParallel` gives lane ℓ the records ℓ, ℓ + lanes, ℓ + 2·lanes, …, each with
  `protection.sequence &+= UInt64(record)` on a copy of the protection, sealed from `input + record · content` into
  `output + record · size`;
- the stream is the same bytes as with one lane, in the same order.
<!-- src: Bytes/Sources/BytesCrypto/TLSRecord.swift: `TLSRecord.nonce` ("the IV XOR the 64-bit sequence number"), `TLSRecordSealer.sealingLanes` and `minimumParallelRecords` (4), `transform(_:into:flush:)` (the batch's `min` of input, output room, and the record limit), `TLSRecordProtection.sealInParallel(_:count:padding:lanes:into:)` -->

Opening in parallel is harder: a record's plaintext length, and so its place in the output, is known only after it is
decrypted, because the inner content type and the padding sit at its end.

Measured in memory, sealing 4 MB a call (M3 Ultra, baseline `m3-final`, p50):

| Sealing 4 MB | 1 lane | 4 lanes | 8 lanes |
|---|---|---|---|
| AES-128-GCM | 6.4 GB/s | 20.8 GB/s (3.2×) | 35.9 GB/s (5.6×) |
| ChaCha20-Poly1305 | 2.3 GB/s | 7.8 GB/s (3.4×) | 14.6 GB/s (6.4×) |
<!-- src: OPTIMIZATION.md "TLS records sealed in parallel", table and its source comment: Bytes/Benchmarks/RESULTS.md "2026-11-20, M3 Ultra" (baseline m3-final), CompressionBenchmarks rows "TLS seal 4 MB AES-128-GCM (1 / 4 / 8 lanes): Bytes" 652,799 / 201,471 / 116,799 ns and "TLS seal 4 MB ChaCha20-Poly1305 (1 / 4 / 8 lanes): Bytes" 1,831,935 / 536,575 / 287,743 ns -->

Over a real connection the gain is smaller. SocketStream over loopback (one connection, 16 KB payloads, M3 Ultra): four
sealing lanes took ChaCha20-Poly1305 from 1.35–1.54 to 1.77–1.87 GB/s (+25%) and AES-128-GCM from 2.79–3.16 to 3.63–3.80
GB/s (+22%). Eight lanes added nothing for ChaCha20-Poly1305 (1.57–1.85 GB/s; AES-128-GCM wasn't run on eight). The receiver opens records one after another, at about 2 GB/s for
ChaCha20-Poly1305 on one core, and once the sender is faster, the receiver is the limit. Parallelism helps only the
stage that is the bottleneck.
<!-- src: SocketStream/RESULTS.md "2026-11-18: TLS records sealed in parallel; AES-128-GCM records" (the file's machine: M3 Ultra, header line 3), loopback table and the paragraph after it -->

**scrypt** parallelizes by its own definition: p independent ROMix runs, each with its own table. With `lanes` above 1,
`Scrypt.deriveKey` runs them on `concurrentPerform` lanes, lane ℓ taking the blocks i ≡ ℓ (mod lanes) and its own table
region of (N + 2) · 128 · r bytes in the scratch memory. p = 4, N = 2¹⁴: 70 ms on one lane, 17 ms on four (4.1×), with the
same 775 M instructions (M3 Ultra). The per-lane tables are why `scratchByteCount` takes `lanes`.
[CO §3.7](#37-scrypt-memory-and-a-chain-that-stays-scalar) has the single-lane kernel.
<!-- src: Bytes/Sources/BytesCrypto/Scrypt.swift, `deriveKey(…scratch:into:)` (the lanes' comment and loop) and `scratchByteCount`; Bytes/Benchmarks/RESULTS-scrypt-x509.md "Against OpenSSL" ("p = 4, N = 2^14: 70 ms on one lane, 17 ms on four (4.1x; same 775 M instructions)", M3 Ultra) -->

### 6.7 Results (M1 Max, 8 performance-core lanes)

The heading keeps the outline's baseline name; the numbers below are the final run's (`cmp-final-optimized`), the
baseline every table of §8 uses. Phase 8's own run (`cmp-phase8-lanes`) is history: its 1 MB rows were 75, 82, 162, and
60 µs on eight lanes.

| Row | Serial | 8 lanes | Speed-up |
|---|---:|---:|---:|
| AES-128-GCM seal 1 MB / 16 MB | 177 µs / ~2,832 | 79 / 421 | 2.2 / 6.7 |
| AES-256-GCM seal 1 MB / 16 MB | 198 / ~3,168 | 81 / 595 | 2.4 / 5.3 |
| ChaCha20-Poly1305 seal 1 MB / 16 MB | 540 / ~8,640 | 159 / 1,208 | 3.4 / 7.2 |
| AES-128-CTR 1 MB / 16 MB | 88 / ~1,408 | 61 / 249 | 1.4 / 5.7 |
<!-- src: `Tools/bench-table CryptoComparison --pivot Bytes --metric 'wall clock' --filter '^(?!Allocations)' cmp-final-optimized` (M1 Max): the serial 1 MB rows and the "… 8 lanes" rows; the final run has no serial 16 MB rows, so the 16 MB serial times are 16 × the 1 MB rows, as CryptoComparison/RESULTS.md phase 8 estimates them, and the speed-ups are arithmetic on those values; phase 8's 8-lane 1 MB rows from its table -->

The 16 MB serial times are estimates, 16 times the 1 MB rows, as the phase 8 record makes them. The 16 MB 8-lane rows
swing up to 2× between runs (AES-128-GCM open 16 MB 738 µs in phase 8, 1,412 µs in the final run), which the record puts
down to scheduling across cores and memory bandwidth, so read their speed-ups as rough. No other library has a
multi-core form, and every competitor's serial 1 MB time is above Bytes' 8-lane time, by 1.3× (CommonCrypto's AES-128-CTR,
78 µs against 61) to about 10× (CryptoKit's ChaCha20-Poly1305, 1,632 µs against 159). The figure in [6.3](#63-combining-ghash-y--yhᴸ--g) shows
these rows as bars.
<!-- src: the final run's rows (`Tools/bench-table … cmp-final-optimized`: AES-128-CTR 1 MB CommonCrypto 78, Bytes 8 lanes 61; ChaCha20-Poly1305 seal 1 MB CryptoKit 1,632, Bytes 8 lanes 159), the claim as CryptoComparison/RESULTS.md, phase 8 as corrected 2026-11-29 ("every one's serial 1 MB time is above Bytes' 8-lane one, by 1.3× (CommonCrypto's AES-128-CTR, 78 µs against 60) to about 10× (CryptoKit's ChaCha20-Poly1305)") and the final run's last paragraph (M1 Max) -->

One megabyte gains only 1.4–3.4× on eight lanes, 16 MB about 5–7×. Each lane of a 1 MB message gets a 128 KB chunk, and
some cost per call doesn't scale: AES-128-CTR would take about 11 µs on eight lanes if it split linearly and takes 61,
so tens of microseconds a call don't scale (arithmetic on the rows above; the record doesn't say how they divide
between waking the lanes, combining, and memory bandwidth). A longer message spreads that cost further. The order of the gains follows the serial
times: ChaCha20-Poly1305, the slowest serially (540 µs a megabyte), gains the most, and AES-128-CTR, the fastest (88 µs),
the least.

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
never do (7.4). The test rules of the repository are in `AGENTS.md`, "Tests"; measurement in
[FOUNDATIONS.md §5](FOUNDATIONS.md#5-measuring).

The nineteen files of `Bytes/Tests/BytesCryptoTests` run in two sets. `swift test` is the fast set; `BULK_TESTS=1 swift
test -c release` adds the `.bulk` suites (`ECCWycheproofBulkTests`, `RSABulkTests`, `ParallelCiphersBulkTests`, …),
which hold the large inputs, every remaining vector, and the long sweeps.

### 7.1 Known-answer vectors

A **known-answer test** runs a primitive on a standard's published input and compares the output byte for byte:

| Standard | What is checked | Test |
|---|---|---|
| FIPS 197, Appendix C | AES-128, -192, -256 on one block: the hardware cipher, the arithmetic one (`encryptPortably`), and the bitsliced one with the block in each of its four positions | `PrimitiveTests.swift`, `AESTests.publishedVectors` |
| McGrew and Viega, the GCM specification | test cases 1 (empty), 2, 3, 4 (with AAD), and 16 (AES-256) | `AESGCMTests.swift`, `specificationVectors`, `emptyPlaintextAndAAD` |
| FIPS 180's examples, and the common empty-string digests | SHA-1 of "abc", the empty string, and a million "a"s; SHA-256 of "abc" and a million "a"s; SHA-224 of those, the empty string, and the 448-bit message; SHA-384 and SHA-512 of the empty string, "abc", the 896-bit message, and a million "a"s (the empty-string digests are the commonly published values, not FIPS 180's) | `HashTests.publishedVectors`, `SHA512Tests.publishedVectors`, `SHA224Tests.publishedVectors` |
| RFC 4231 | HMAC-SHA-224, test cases 1 and 2 | `SHA224Tests.hmacVectors` |
| RFC 6070 | PBKDF2-HMAC-SHA1: 1 and 4,096 iterations, a 25-byte key | `KeyDerivationTests.pbkdf2` |
| RFC 5869 | HKDF test case 1: extract, expand, and the expander reused | `KeyDerivationTests.hkdf`, `HKDFExpanderTests.rfc5869` |
| RFC 7914 | scrypt's vectors; the N = 2²⁰ one (a 1 GiB table) in optimized builds only | `ScryptTests.rfc7914Vectors`, `rfc7914LargeVector` |
| RFC 6979, A.2.5 and A.2.6 | deterministic ECDSA on P-256 and P-384, every hash, both messages: nonce and signature | `ECDSASigningTests.swift` |
| RFC 9180 | HPKE DHKEM(P-256, HKDF-SHA256) base mode with each AEAD: DeriveKeyPair, enc, the key schedule, every encryption, the exports | `HPKETests.rfc9180Vectors` |
| RFC 8448, §3 | the simple 1-RTT handshake trace: every secret of the key schedule, the traffic keys, every protected record sealed to its bytes and opened back | `TLSTests.rfc8448KeySchedule`, `rfc8448Records` |
<!-- src: Bytes/Tests/BytesCryptoTests: PrimitiveTests.swift ("FIPS 197, appendix C"; HashTests.publishedVectors; "RFC 6070's PBKDF2-HMAC-SHA1 vectors"; "RFC 5869's first test case"), AESGCMTests.swift ("The GCM specification's test cases 2, 3, 4, and 16"; "the specification's test case 1"), SHA512Tests.swift, SHA224Tests.swift ("FIPS 180-4's examples, RFC 4231's HMAC vectors"), HKDFExpanderTests.swift, ScryptTests.swift, ECDSASigningTests.swift header, HPKETests.swift header, TLSTests.swift header; Bytes/Benchmarks/RESULTS-ecc.md "Correctness" ("all 257 encryptions") -->

RFC 8439's own examples are not among the tests: ChaCha20-Poly1305 is pinned by Wycheproof's vectors (7.2) and by
CryptoKit at every length from 0 to 600 bytes (7.3). The vector files come from `Tools/test-data` (sets `wycheproof`,
`rfc8448`, `rfc9180`), pinned and not checked in.

### 7.2 Project Wycheproof

[Project Wycheproof](https://github.com/C2SP/wycheproof) collects test vectors for known attacks and edge cases:
modified tags, counters at their wrapping points, DER that isn't strict, points not on the curve, signatures with r or s
out of range, RSA paddings with a byte moved. Each vector is "valid", "invalid", or "acceptable" (legal but weak or
unusual: the implementation decides, and the test states its policy).

| Sets | Vectors | How they're checked | Test |
|---|---|---|---|
| AES-GCM, ChaCha20-Poly1305 (96-bit nonces, 128-bit tags) | every vector of those groups | valid ones open to the message and seal to the same ciphertext and tag; invalid ones throw and leave the buffer as it was; every valid AES-GCM vector also opened with its tag's last bit flipped, which must restore the buffer, long ones through the stitched path | `WycheproofTests.aesGCM`, `chaCha20Poly1305`; `AESGCMOpenTests.wycheproofForgeriesRestoreTheBuffer` |
| HMAC-SHA-1, -224, -256; HKDF-SHA-256, -384 | every vector | tags (truncated to the group's size) and outputs; outputs longer than 255 digests are invalid and refused | `WycheproofTests`, `HKDFExpanderTests` |
| ECDSA P-256/SHA-256 | DER 484 (174 valid, 310 invalid), P1363 262 (173, 89) | valid verify, the rest don't; every BER form rejected | `ECCTests.swift` |
| ECDSA P-384/SHA-384 | DER 504 (194, 310), P1363 280 (193, 87) | the same | `ECCTests.swift` |
| ECDH P-256 | SubjectPublicKeyInfo 612 (330 valid, 52 invalid, 230 acceptable), X9.63 points 355 (330, 24, 1) | the right secret or a throw; of the acceptable ones, compressed points are accepted with the right secret, BER and explicit curve parameters rejected | `ECCTests.swift` |
| ECDH P-384 | SubjectPublicKeyInfo 1,047 (771, 46, 230) | the same | `ECCTests.swift` |
| RSA PKCS #1 v1.5: 9 verification sets (2048/3072/4096 × SHA-256/384/512) and 5 signature-generation sets (1024–4096 bits, several hashes; they add SHA-1, SHA-224, and e = 3) | 2,488: 148 valid, 2,253 invalid, 87 acceptable; none skipped | acceptable ones verify except DigestInfo without its NULL (the encoding is compared exactly); the digest and message forms agree on every vector; every key from DER, PKCS #1, and PEM, written back | `RSATests.wycheproofCounts`, `wycheproof` |
| RSA-PSS: 16 sets, the `misc`, `mgf1_0`, and `_params` sets included | valid and invalid only | keys with `id-RSASSA-PSS` parameters carry them, and refuse PKCS #1 v1.5 and any other parameters | `RSAPSSTests.swift` |
<!-- src: Bytes/Tests/BytesCryptoTests/WycheproofTests.swift (header and `check`, `checkMAC`, `checkHKDF`), AESGCMOpenTests.swift (`wycheproofForgeriesRestoreTheBuffer`), RSATests.swift (`RSAFile`, `wycheproofCounts`: `["valid": 148, "invalid": 2253, "acceptable": 87]`, skipped 0; `check(_:)`'s acceptable policy), RSAPSSTests.swift (`PSSFile`, 16 cases); ECC counts from Bytes/Benchmarks/RESULTS-ecc.md "Correctness" (the counts are of the vector files, not of a machine) -->

The RSA counts changed when SHA-224 arrived: the record of 2026-11-19 counted 2,464 vectors with 24 SHA-224 vectors
skipped; with SHA-224 supported the test now requires all 2,488 and none skipped.
<!-- src: Bytes/Benchmarks/RESULTS-rsa.md "Tests" (2,464, 24 skipped, 2026-11-19); RSATests.swift `wycheproofCounts` doc comment ("2,488 vectors, the signature-generation sets' SHA-224 groups included (skipped before SHA-224, 2026-11-28)") -->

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
- **BoringSSL**, in CryptoComparison: twelve differential tests in four suites (`ContestantsTests`), every library on
  every primitive and size the benchmarks run. Each contest's output buffer is **poisoned** (filled with `0xA5`) before
  each implementation runs, so an implementation that writes nothing can't pass on the bytes the last one left.
- **The previous code, after a rewrite:** the bitsliced AES against the arithmetic one (150 random keys, 600 random
  blocks); the integer-product GHASH against the bit-serial product, random and every single-bit input; the hardware
  SHA block functions against the portable ones; the vector GHASH reduction against the scalar reference.
- **The multi-core forms against the serial ones:** lengths just over two minimum chunks with odd tails, lane counts
  that divide them unevenly (and 0, 33, 1000, which the API clamps), every counter layout from just below its wrap, and
  the counter state left behind; the bulk suite to 4 MiB and 32 lanes; AES-GCM against CryptoKit as well, so a defect
  the two Bytes forms share can't pass.
<!-- src: Bytes/Tests/BytesCryptoTests: AESGCMTests.swift header, ChaCha20Poly1305Tests.swift (`matchesCryptoKit`: `Array(0...600) + [1023, 1024, 1025, 4096, 65_537, 1 << 20]`), PrimitiveTests.swift (`HashTests.matchesCryptoKit` arguments and splits, `KeyDerivationTests`, `AESTests.referenceKeystream`, `bitslicedMatchesPortable`: 3 key sizes × 50 keys × 4 blocks, `portableBlockFunctionsMatch`), SHA224Tests.swift, ECCTests.swift (`ECCCryptoKitTests`, `ECCFormatTests`), HPKETests.swift, RSATests.swift (Security, OpenSSL, `publicOperationMatchesSecurity`), X509Tests.swift header, ScryptTests.swift (`matchesOpenSSL`, 40 cases), AESGCMTests.swift (`vectorReductionMatchesTheScalarOne`, `multiplicationMatchesTheBitSerialForm`), ParallelCiphersTests.swift (`lengths`, `laneCounts`, bulk `lengths` to 4 << 20 and `laneCounts` [4, 10, 32], the CryptoKit check); CryptoComparison/Tests/ContestantsTests (CipherTests, CurveTests, PublicKeyTests, HashTests: 12 `@Test` functions) and Sources/Contestants/Support.swift (`poison()`); CryptoComparison/RESULTS.md "2026-11-28: phase 9, the portable builds" (integer-product GHASH "random and every single-bit input") -->

### 7.4 What the tests were taught

Several defects passed every test that existed when they were written. Each one taught a kind of test:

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

Three habits follow from the table. **Break a fix once** to see its test fail before trusting the test, as the RSA
add-back test was checked (`AGENTS.md`, "Tests that catch what others missed"). **Prove before claiming** a branch is
reachable: the ladder's last-window doubling case, believed reachable at k = n − 2, needs m ≡ n (mod 32) for a digit of
1 to 16, which neither curve's order allows; it is unreachable, and no test can reach it. **Bind spans to arrays before
`#expect`**: the macro can't take a `RawSpan` argument, so the curve and RSA tests go through array-taking helpers.
<!-- src: AGENTS.md "Rules the lessons keep teaching" ("Break a fix once to see its test fail"); LESSONS.md "Constructed inputs reach "rare" branches" ("the ladder's last-window doubling case … impossible for both curves' orders") and "`#expect` can't take a `RawSpan` argument, and a `#require` on an optional parameter's value is a no-op"; ECCTests.swift ("`#expect` can't take spans as arguments of the call it checks: these take arrays") -->

**Every build, every configuration.** The default build tests the hardware paths; the hardware and portable block
functions are also compared directly in it, so a `Portable` build isn't the only check of the portable code. Both
portable builds run the whole crypto suite too (142 tests in each, `swift test --traits Portable --scratch-path
.build-portable` and `--disable-default-traits --scratch-path .build-portable-no-c`). Debug and release behave alike but
cost differently: elliptic-curve arithmetic in a debug build is several hundred times slower (Wycheproof's ECC files:
0.6 s in release, 260 s in debug, M3 Ultra), which is why the curve vectors are split between the fast and bulk sets.
<!-- src: Bytes/Tests/BytesCryptoTests/PrimitiveTests.swift header ("The hardware and portable block functions are also compared with each other directly, so a Portable build isn't the only check of the portable code"); CryptoComparison/RESULTS.md "2026-11-28: phase 9, the portable builds" ("both portable builds' full crypto suites (142)"); AGENTS.md "Tests" (the portable builds' commands); Bytes/Benchmarks/RESULTS-ecc.md "Lessons" ("Wycheproof's ECC files: 0.6 s against 260 s", the file's machine: M3 Ultra) -->

---

## 8. Measuring, and the results

"Faster than BoringSSL" means nothing without the harness behind it: which call was timed, with which key setup, on
which machine, against which build of the other library, and how large a difference counts. This section describes the
comparison (8.1), gives the results of the optimized build (8.2) and the portable builds (8.3), and states the rules
for reading them (8.4). The general method is [OPTIMIZATION.md §13](OPTIMIZATION.md#13-measuring-honestly) and
[FOUNDATIONS.md §5](FOUNDATIONS.md#5-measuring). Every number in this section is from the M1 Max (8 performance cores,
macOS 27.2, Xcode 27.3, Swift 6.4.4, an idle machine).
<!-- src: CryptoComparison/RESULTS.md, header line ("M1 Max, macOS 27.2, Xcode 27.3 (Swift 6.4.4), idle machine") -->

### 8.1 The harness

`CryptoComparison` is a benchmark-only package at the repository's root, so no library package takes a third-party
dependency. It compares six implementations:

- **Bytes:** BytesCrypto in one of its three builds.
- **CryptoKit**, **Security**, **CommonCrypto:** Apple's, always with their own hardware code.
- **BoringSSL called directly:** the `CCryptoBoringSSL` module swift-crypto 5.2.0 ships, with its assembly, or built
  with `OPENSSL_NO_ASM` (**NoAsm**: BoringSSL's portable C).
- **swift-crypto on BoringSSL:** on Darwin, swift-crypto 5.x re-exports CryptoKit, with no switch. The comparison
  patches a copy so its `canImport(CryptoKit)` and `canImport(CommonCrypto)` gates are forced off and BoringSSL is
  linked; `Tools/test-data fetch swift-crypto-boring` makes it, and `bench check-references` confirms that none of its
  172 objects calls CryptoKit, CommonCrypto, or Security.
<!-- src: CryptoComparison/RESULTS.md "Method" ("172 swift-crypto objects, no Apple crypto"); LESSONS.md "swift-crypto on Darwin is CryptoKit"; CryptoComparison/bench (`check-references`); CryptoComparison/RESULTS.md header -->

**Contestants.** Each primitive is a contest class (`Sources/Contestants/`) that holds its inputs, its keys set up
beforehand, and an output buffer, with one method per implementation; a method does one operation. The benchmark rows
are named `<primitive> <size>: <implementation>`. Rows come in two kinds: a **core row** keeps keys outside the timed
call, writes into the caller's buffer, and passes digests where the API allows; an **API row** times the library's
natural one-shot call, allocations included. Each row's operation runs once in `setup:` first, and rows that return a
verdict (opens, verifications, parses) must succeed there, so no row can time a failure path. The AEAD open rows restore
the ciphertext before every open, and every implementation pays that copy.
<!-- src: CryptoComparison/Sources/Contestants/Support.swift (header comment, `Buffer`), Ciphers.swift ("ciphertext restored before each open (every implementation pays the same copy)"), Benchmarks/CryptoComparisonBenchmarks/CryptoComparisonBenchmarks.swift (`register`: the `setup:` precondition for `checks`); CryptoComparison/MATRIX.md (core and API) -->

**Who competes in which row** (condensed from `MATRIX.md`; "—" is no competitor):

| Primitive | Kind | CryptoKit | Security / CommonCrypto | BoringSSL | swift-crypto |
|---|---|:-:|:-:|:-:|:-:|
| SHA-1/256/384/512 and their HMACs (64 B, 1 MB) | API | ✓ | CommonCrypto | ✓ | ✓ |
| SHA-224 and its HMAC | API | — | CommonCrypto | ✓ | — |
| HKDF-SHA-256; PBKDF2 ×1000 | API | ✓; — | —; CommonCrypto | ✓ | ✓ |
| scrypt N = 2¹⁴, r = 8, p = 1 and 4 | core | — | — | ✓ | ✓ |
| AES-128/256-CTR (1 KB, 1 MB) | core / API | — | CommonCrypto | ✓ | ✓ |
| AES-GCM, ChaCha20-Poly1305 seal and open (0 B to 1 MB) | core / API | ✓ | — | ✓ | ✓ |
| The multi-core forms; scrypt on 4 lanes | core | — | — | — | — |
| P-256, P-384: key generation, ECDH, sign, verify | core / API | ✓ | Security | ✓ | ✓ |
| P-256, P-384: public key from private | API | ✓ | — | ✓ | ✓ |
| RSA-2048/3072/4096: key parse, verify PKCS #1 v1.5 and PSS, parse and verify | API | — | Security | ✓ | ✓ |
| HPKE P-256 / AES-256-GCM seal and open | API | ✓ | — | ✓ | ✓ |
| X.509 parse; parse and check the self-signature | API | — | Security; — | ✓ | — |
| P-256 public key DER; PEM | API | ✓ | — | ✓; — | ✓ |
<!-- src: CryptoComparison/MATRIX.md (the table, condensed); Bytes has every row -->

TLS 1.3's key schedule and record protection have no competitor API and aren't compared here; BytesCompression's
`CompressionBenchmarks` measures them. **A row without a competitor isn't counted as won.**

**What a win is.** For a row with a competitor: Bytes' p50 wall time below every competitor's beyond the run's noise,
and its mallocs and system calls (in their own rows) no more than any competitor's. Within 5% is a **tie**, and a tie is
not a win. Instructions are a target only against Bytes' own earlier builds; across libraries with different
strategies they are a diagnostic (SHA-224 runs fewer instructions than the others and is slower). Where a hardware unit
bounds every implementation, as the AES pipes bound AES-GCM, equal is the ceiling, shown with `Tools/counters` (the
unit saturated) rather than assumed. The **ratio** in the tables below is Bytes' time divided by the best other
implementation's: below 1 is a win.
<!-- src: CryptoComparison/RESULTS.md "Method" ("What "beat" means"; "SHA-224: fewer instructions, slower"); CryptoComparison/MATRIX.md ("A row without a competitor isn't counted as won"); CryptoComparison/RESULTS.md header ("the last column is Bytes ÷ the best other: below 1 is a win") -->

**The builds.** `CryptoComparison/bench [optimized|portable|portable-no-c] [--reference asm|noasm]` runs one of Bytes'
three builds against one of BoringSSL's two, each combination in its own build directory. Every build of Bytes runs
against BoringSSL's assembly; the portable builds also run against `NoAsm`, the competitor they are judged against.
CryptoKit, Security, and CommonCrypto run their own hardware code in every row. `OPENSSL_NO_ASM` makes a large
difference: BoringSSL seals 1 MB of AES-128-GCM in 8,024 µs as portable C (`cmp-portable-noasm`) and in 149 µs with its
assembly (`cmp-before-optimized`).
<!-- src: CryptoComparison/bench (usage comment); CryptoComparison/MATRIX.md (last paragraph); `Tools/bench-table CryptoComparison --pivot Bytes --metric 'wall clock' cmp-portable-noasm` (AES-128-GCM seal 1 MB: BoringSSL 8024) and `… cmp-before-optimized` (BoringSSL 149), M1 Max -->

**The tools around it.** `Bytes/codegen-gates.tsv`, run by `Tools/codegen-gates`, requires each hot loop's instructions and
forbids calls, `_checkIndex`, `swift_allocObject`, and `swift_once` in the hot functions
([CO §4.5](#45-calls---branches-loops---require--forbid-and-the-codegen-list)). `CryptoTiming` counts instructions and
cycles per operation for the constant-time checks ([CO §4.4](#44-toolsct-check-constant-time-by-counts)) and for
diagnosis. `Tools/counters` says where cycles go (bottlenecks, SIMD instructions retired), `Tools/cpu-probe insn sha`
measures an instruction's latency and throughput, and `Tools/bench-table CryptoComparison --pivot Bytes` reads a
baseline as one line per row with the ratio last.

**Method lessons from building it.**

- **Ask the old baselines first.** `Tools/bench-table` across the history found the curves' 2.4× regression in seconds,
  where a plan built on that day's numbers alone had blamed the whole gap to BoringSSL on missing tables.
- **Remove the competitor's overhead too.** The final review found mallocs in the harness around BoringSSL's AES-CTR and
  HPKE rows; removing them made BoringSSL's AES-CTR 1 KB row 263 → 97 ns and uncovered a gap that had been hidden (8.2), which round 2 closed (8.5).
- **Review the plan adversarially.** The plan was revised after a 13-finding review, which found the regression, the
  measurement conflicts, the rows that weren't like for like, and the misconfigured swift-crypto before any of them cost
  a run.
<!-- src: LESSONS.md "Ask the old baselines first"; CryptoComparison/RESULTS.md "Method" and "2026-11-28: the final run" ("BoringSSL's harness mallocs out of its CTR and HPKE rows"); CryptoComparison/RESULTS.md, the final run's AES-CTR 1 KB row ("BoringSSL's row lost its harness mallocs (was 263 ns)"; 97 ns), M1 Max -->

### 8.2 Results: the optimized build (M1 Max)

The final run, baseline `cmp-final-optimized`: optimized Bytes against BoringSSL with its assembly, after the review's
fixes. From the record, verbatim:

> **Allocations and system calls**: none on every Bytes row but PEM parsing (3; CryptoKit 27) and the threaded rows (no
> allocation rows). Every competitor allocates somewhere Bytes doesn't: BoringSSL's X.509 178–236, RSA 5–27, HPKE 43–53;
> CryptoKit's AEADs 26–32 a message and swift-crypto's 4–9; CryptoKit's and swift-crypto's HPKE 137–151. No Bytes row
> makes a system call; Security's key generation makes 45 (P-256 and P-384).
>
> **Ahead** (below 1): P-384 everything (0.71–0.83), PBKDF2 (0.73–0.76), scrypt (0.77–0.78), HKDF (0.65), HMAC at 64 B
> (0.64–0.78), SHA-1/224/256 at 64 B (0.90–0.98), ChaCha20-Poly1305 at 0 B, 16 KB, and 1 MB (0.67–0.90), AES-128-GCM
> open at 16 KB and 1 MB (0.91–0.94), X.509 parse (0.12–0.25) and its checks (0.67–0.89), key parsing (RSA 0.41–0.45,
> P-256 DER 0.38, PEM 0.09), SHA-384/512 and their HMACs at 1 MB (0.99–1.00).
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: the final run (baseline cmp-final-optimized …)", the allocation and Ahead paragraphs, verbatim (M1 Max) -->

**Behind**, the record's table with its "Where it comes from" column, verbatim, and the starting point's ratio added in the
last column:

| Row | Bytes | Best other | Ratio | Where it comes from | Starting point |
|---|---:|---:|---:|---|---:|
| P-256 sign | 21 µs | BoringSSL 16 | 1.31 | the field product: assembly against C (`bytes_p256_multiply`, the C product of the time, Swift since 2026-12-12) | 5.2 |
| P-256 ECDH / verify | 49 µs | BoringSSL 39 / 42 | 1.17–1.26 | the same | 1.9 / 1.7 |
| P-256 key generation, public key | 12 µs | BoringSSL 11 | 1.09 | the same | 10.3 / 10.7 |
| HPKE seal / open | 65 / 53 µs | BoringSSL 56 / 44 | 1.16 / 1.20 | P-256 | 2.8 / 1.4 |
| RSA verify | 16 / 33 / 58 µs | BoringSSL 12 / 26 / 45 | 1.26–1.33 | Montgomery products (C against assembly); with parse 1.07–1.12 | 1.22–1.33 |
| AES-GCM 0–64 B | 102–169 ns | BoringSSL 45–68 | 1.8–2.6 | mispredicted loop exits, fixed setup | 2.13–5.81 |
| AES-GCM 1,350 B | 369–481 ns | BoringSSL 271–320 | 1.27–1.69 | seal more than open | 1.98–2.51 |
| AES-GCM seal 16 KB, 1 MB | | BoringSSL | 1.10–1.20 | AES-256 open 1.03–1.07 | 1.13–1.19 |
| ChaCha20-Poly1305 16–1,373 B | 313–1,436 ns | BoringSSL 228–1,232 | 1.03–1.38 | the vector passes' latency | 1.08–1.56 |
| AES-CTR 1 KB | 252 / 349 ns | BoringSSL 97 / 132 | 2.6 | new: BoringSSL's row lost its harness mallocs (was 263 ns). 1.24× the instructions, 2.6× the time: about 170 ns fixed a call, front-end bound (37% delivery, 13.5% discarded) | 0.97 / 1.14 |
| AES-CTR 1 MB | 88 / 129 µs | CommonCrypto 78 / 107 | 1.13 / 1.21 | 4.4 cycles a block against 3.8 | 1.15 / 1.22 |
| SHA-1/224/256 1 MB (and HMACs) | 455–476 µs | 423–436 | 1.07–1.13 | `sha256h`'s register assignment (inline asm) | 1.08–1.12 |
| SHA-384/512 64 B | 103–105 ns | BoringSSL 99–102 | 1.03–1.04 | | 1.01 / 1.04 |
<!-- src: CryptoComparison/RESULTS.md "the final run", Behind table, verbatim (M1 Max); the Starting point column: CryptoComparison/RESULTS.md "the starting point" Behind table (P-256 rows, HPKE, RSA verify, ChaCha20-Poly1305, AES-CTR 1 MB, SHA rows) and its Ahead paragraph (AES-CTR 1 KB 0.97), and for the cells that table doesn't split, `Tools/bench-table CryptoComparison --pivot Bytes --metric 'wall clock' cmp-before-optimized`'s ratio column: AES-GCM 0–64 B 2.13–5.81, 1,350 B 1.98–2.51, seal 16 KB and 1 MB 1.13–1.19, AES-256-CTR 1 KB 1.14, SHA-384/512 64 B 1.01 / 1.04 (M1 Max) -->

Round 2 (8.5) changed several of these rows the next day: AES-CTR 1 KB is now level with BoringSSL (1.00 and 1.03),
short AES-GCM open is close (1.07–1.30 at 0–64 B, 1.00–1.03 at 1,350 B) and seal 1.27–1.46×, ChaCha20-Poly1305 at 64 B
1.18–1.23× (after the round's Poly1305 carry change, `cmp-round2-chacha`). Most of the AES-CTR 1 KB row's "about 170 ns
fixed a call" went with round 2's constant-index keys and one-pass tail (252 → 99 ns).
<!-- src: CryptoComparison/RESULTS.md "2026-11-29: round 2", table and the paragraph "Poly1305's carries without branches" (M1 Max) -->

Two of these ratios moved because BoringSSL's row moved, not Bytes': P-256 key generation was 1.63 in phase 3 and is
1.09 here because BoringSSL's time went from 7.4 to 11 µs after the review's harness changes (Bytes 12 µs in both), and
HPKE open was 0.96 in phase 3 and is 1.20 here because BoringSSL's went from 54 to 44 µs when its harness mallocs were
removed (Bytes 52 and 53 µs).
<!-- src: `Tools/bench-table CryptoComparison --pivot Bytes --metric 'wall clock'` on cmp-phase3-curves (P-256 key generation BoringSSL 7.361, Bytes 12, 1.63; HPKE open BoringSSL 54, Bytes 52, 0.96) and cmp-final-optimized (11, 12, 1.09; 44, 53, 1.20), M1 Max; CryptoComparison/RESULTS.md "2026-11-28: the final run" (its first paragraph) -->

Split by key size and direction, AES-GCM's long rows are not one result (final run, Bytes ÷ BoringSSL):

| | 16 KB | 1 MB |
|---|---:|---:|
| AES-128-GCM seal | 1.20 | 1.17 |
| AES-128-GCM open | 0.94 | 0.91 |
| AES-256-GCM seal | 1.11 | 1.10 |
| AES-256-GCM open | 1.07 | 1.03 |
<!-- src: `Tools/bench-table CryptoComparison --pivot Bytes --metric 'wall clock' cmp-final-optimized`, the AES-128/256-GCM seal and open 16 KB and 1 MB rows (M1 Max) -->

AES-128-GCM's open is ahead and its seal behind; AES-256-GCM's open is behind by 3–7%. The open path hashes each group
from memory while making its keystream, and its 1 MB row is the fastest of the four relative to BoringSSL;
[CO §3.2](#32-aes-gcm-stitching-aggregated-ghash-and-the-short-path) has the stitched loops, and the counters' verdict that
they are bound by throughput rather than by a chain.

The phases between the two runs each had a baseline of their own: the curves (phase 3), RSA (phase 4), the AEADs' short
messages (phase 6), and the multi-core forms (phase 8; [§6.7](#67-results-m1-max-8-performance-core-lanes)
gives the final run's multi-core rows). The figure shows each primitive's rows at the starting point, after its phase
where it had one, and in the final run; its text version holds the same numbers.

<!-- viz: co-bench-bars -->
Time per operation in µs (p50, M1 Max); in each cell Bytes' time, then Bytes ÷ the best other implementation. Each
column is one CryptoComparison baseline: `cmp-before-optimized` (start), the phase's own (`cmp-phase3-curves`,
`cmp-phase4-rsa-division`), `cmp-final-optimized` (final), and, for the two cipher tables, round 2 (§8.5):
`cmp-round2-optimized` for AES, `cmp-round2-chacha` for ChaCha20-Poly1305.

**Curves** (P-256 key generation's 1.63 → 1.09 is BoringSSL's row moving from 7.4 to 11 µs; Bytes stayed at 12 µs)

| Row | Start | Phase 3 | Final |
|---|---|---|---|
| P-256 key generation | 75 (10.28) | 12 (1.63) | 12 (1.09) |
| P-256 sign digest | 83 (5.19) | 21 (1.31) | 21 (1.31) |
| P-256 ECDH | 74 (1.90) | 49 (1.26) | 49 (1.26) |
| P-256 verify digest | 69 (1.68) | 50 (1.22) | 49 (1.17) |
| P-384 ECDH | 258 (0.81) | 249 (0.79) | 245 (0.77) |
| P-384 sign digest | 291 (0.88) | 277 (0.84) | 272 (0.81) |
| P-384 verify digest | 248 (0.79) | 245 (0.77) | 248 (0.78) |

**RSA** (best other: BoringSSL, or swift-crypto on it)

| Row | Start | Phase 4 | Final |
|---|---|---|---|
| RSA-2048 public key parse | 6.423 (21.55) | 0.124 (0.42) | 0.124 (0.41) |
| RSA-2048 verify PKCS #1 v1.5 | 16 (1.33) | 16 (1.23) | 16 (1.33) |
| RSA-2048 verify PSS | 17 (1.31) | 17 (1.31) | 17 (1.31) |
| RSA-2048 parse and verify | (no row) | 16 (1.07) | 16 (1.07) |
| RSA-4096 verify PKCS #1 v1.5 | 55 (1.22) | 59 (1.31) | 59 (1.31) |
| RSA-4096 parse and verify | (no row) | 58 (1.12) | 57 (1.12) |

**AEADs, short messages** (best other: BoringSSL)

| Row | Start | Final | Round 2 |
|---|---|---|---|
| AES-128-GCM seal 0 B | 0.108 (2.30) | 0.102 (2.27) | 0.067 (1.46) |
| AES-128-GCM seal 64 B | 0.318 (5.13) | 0.154 (2.48) | 0.082 (1.32) |
| AES-128-GCM open 64 B | 0.328 (5.05) | 0.153 (2.43) | 0.071 (1.09) |
| AES-128-GCM seal 1,350 B | 0.609 (2.35) | 0.445 (1.64) | 0.354 (1.37) |
| ChaCha20-Poly1305 seal 0 B | 0.183 (0.87) | 0.146 (0.70) | 0.157 (0.75) |
| ChaCha20-Poly1305 seal 64 B | 0.376 (1.50) | 0.339 (1.33) | 0.305 (1.18) |
| ChaCha20-Poly1305 seal 1,350 B | 1.49 (1.44) | 1.415 (1.37) | 1.358 (1.31) |

(Round 2's ChaCha20-Poly1305 rows are from `cmp-round2-chacha`, after the round's Poly1305 carry change; its AES rows from
`cmp-round2-optimized`.)

**AEADs and CTR, long messages** (serial rows; best other: BoringSSL, CommonCrypto for AES-128-CTR 1 MB)

| Row | Start | Final | Round 2 |
|---|---|---|---|
| AES-128-GCM seal 16 KB | 2.695 (1.13) | 2.82 (1.20) | 2.767 (1.16) |
| AES-128-GCM seal 1 MB | 168 (1.13) | 177 (1.17) | 176 (1.17) |
| AES-128-GCM open 1 MB | 157 (0.90) | 160 (0.91) | 158 (0.91) |
| AES-256-GCM seal 1 MB | 211 (1.17) | 198 (1.10) | 198 (1.10) |
| ChaCha20-Poly1305 seal 1 MB | 549 (0.86) | 540 (0.82) | (no row after the carry change) |
| AES-128-CTR 1 KB | 0.254 (0.97) | 0.252 (2.60) | 0.099 (1.00) |
| AES-128-CTR 1 MB | 90 (1.15) | 88 (1.13) | 90 (1.15) |

**Hashes and key derivation**

| Row | Start | Final |
|---|---|---|
| SHA-256 64 B | 0.052 (0.90) | 0.054 (0.90) |
| SHA-256 1 MB | 471 (1.11) | 476 (1.13) |
| SHA-512 1 MB | 717 (1.00) | 717 (1.00) |
| HMAC-SHA-256 64 B | 0.144 (0.71) | 0.148 (0.71) |
| HKDF-SHA-256 32 B | 0.266 (0.67) | 0.259 (0.65) |
| PBKDF2-HMAC-SHA-1 ×1000, 20 B | 69 (0.73) | 69 (0.73) |
| scrypt N = 2¹⁴, r = 8, p = 1 | 24,000 (0.80) | 24,000 (0.77) |

**Multi-core** (1 MB; Bytes serial and on 8 lanes against the others' serial times; final run)

| Row | Bytes, 8 lanes | Bytes, serial | BoringSSL | swift-crypto | CryptoKit | CommonCrypto |
|---|---:|---:|---:|---:|---:|---:|
| AES-128-GCM seal | 79 | 177 | 151 | 195 | 170 | — |
| AES-256-GCM seal | 81 | 198 | 180 | 223 | 200 | — |
| ChaCha20-Poly1305 seal | 159 | 540 | 656 | 676 | 1,632 | — |
| AES-128-CTR | 61 | 88 | 87 | 126 | — | 78 |

**HPKE and X.509** (HPKE open's ratio rose from 0.96 to 1.20 because BoringSSL's row fell from 54 to 44 µs when the
review removed its harness mallocs; Bytes' moved 52 → 53 µs)

| Row | Start | Phase 3 | Final |
|---|---|---|---|
| HPKE P-256 AES-256-GCM seal 32 B | 153 (2.78) | 65 (1.18) | 65 (1.16) |
| HPKE P-256 AES-256-GCM open 32 B | 77 (1.43) | 52 (0.96) | 53 (1.20) |
| X.509 parse G3 (P-384) | 0.5 (0.24) | (no row) | 0.502 (0.25) |
| X.509 parse ACCVRAIZ1 (RSA-4096) | 0.695 (0.12) | (no row) | 0.703 (0.12) |
| X.509 parse and check ACCVRAIZ1 | 78 (1.32) | (no row) | 58 (0.89) |

The portable build's rows are the table in [8.3](#83-results-the-portable-builds).
<!-- /viz -->
<!-- src: `Tools/bench-table CryptoComparison --pivot Bytes --metric 'wall clock' --filter '^(?!Allocations)' BASELINE` for cmp-before-optimized, cmp-phase3-curves, cmp-phase4-rsa-division, cmp-final-optimized (M1 Max), run 2026-11-28, and `--metric 'Time \(wall clock\)' --filter '^AES' cmp-round2-optimized` and `--filter '^ChaCha' cmp-round2-chacha` (M1 Max), run 2026-11-29 (HPKE open: BoringSSL 54 µs in cmp-phase3-curves, 44 in cmp-final-optimized; CryptoComparison/RESULTS.md "2026-11-28: the final run", "BoringSSL's harness mallocs out of its CTR and HPKE rows"); the phase tables of CryptoComparison/RESULTS.md agree where they give the same rows -->

Three things stand out across the phases. The curves moved most: P-256 key generation went from 10.28× to 1.63×
BoringSSL's time in phase 3 (75 → 12 µs), from the comb tables and the field work of
[CO §3.8](#38-p-256-a-field-in-c-a-comb-masked-selection-signed-windows). The final run's 1.09 is BoringSSL's row moving
from 7.4 to 11 µs after the review's harness changes, while Bytes stayed at 12 µs: read it as no change on Bytes' side.
RSA key parsing went from 21.55× to 0.41× by not computing R² mod n at parse time
([CO §3.11](#311-rsa-verification)). And short AES-GCM messages halved their time without catching up: 64 bytes from 5.13×
to 2.48× in the final run, which the record put down to mispredicted loop exits and fixed setup. Round 2 found a larger
part of that fixed setup, the round keys and powers copied to the stack, and took the 64-byte seal to 1.32× (8.5).

The phase 6 record has its own table for the AEADs' short messages (baseline `cmp-phase6-aead`):

| Row | Before | Bytes | BoringSSL | Ratio |
|---|---:|---:|---:|---:|
| AES-128-GCM seal 0 / 16 / 64 B | 0.108–0.29 | 0.104 / 0.114 / 0.155 | 0.046 / 0.057 / 0.063 | 2.0–2.5 |
| AES-128-GCM seal 1,350 / 1,373 B | 0.82 | 0.416 / 0.432 | 0.262 / 0.269 | 1.59 / 1.61 |
| AES-128-GCM open 1,350 / 1,373 B | | 0.365 / 0.392 | 0.287 / 0.297 | 1.27 / 1.32 |
| ChaCha20-Poly1305 seal 0 B | 0.183 | 0.12 (`CryptoTiming`) | 0.209 | 0.57 |
| ChaCha20-Poly1305 seal 64 B | 0.376 | 0.31 | 0.25 | 1.24 |
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 6, the AEADs (baseline cmp-phase6-aead)", table rows, verbatim (times in µs, M1 Max) -->

Its ChaCha20-Poly1305 0 B figure, 0.12 µs, is a `CryptoTiming` measurement, not the benchmark row; the final run's row
is 0.146 µs against BoringSSL's 0.209 (0.70).
<!-- src: CryptoComparison/RESULTS.md phase 6 table ("0.12 (`CryptoTiming`)"); `Tools/bench-table … cmp-final-optimized`, ChaCha20-Poly1305 seal 0 B: Bytes 0.146, BoringSSL 0.209, ratio 0.70 (M1 Max) -->

### 8.3 Results: the portable builds

The portable builds run no ARM crypto instruction: AES is bitsliced, GHASH multiplies with integer products, the SHA
rounds are Swift ([CO §3.12](#312-the-portable-builds-bitsliced-aes-ghash-by-integer-products-renamed-rounds)). For
BytesCrypto, `Portable` and the no-C build compile the same Swift ([CO §1.3](#13-three-builds-and-the-c-shim)); no
`portable-no-c` crypto times are recorded. The competitor is BoringSSL's portable C (`NoAsm`):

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
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 9, the portable builds", table, verbatim (baselines cmp-portable-noasm before, cmp-portable-noasm-aes2 and -sha after; M1 Max) -->

Everything but the hashes is ahead of BoringSSL's C. ChaCha20-Poly1305, the curves, and RSA were ahead before phase 9
began. ChaCha20-Poly1305, P-384, and RSA are the same Swift in every build; P-256 differed then only in its field product, C
in the optimized build and Swift (`P256Field.swiftProduct`) in the portable ones; since 2026-12-12 every build runs the
Swift (`P256Field.*`). The hashes are the remaining gap:
Swift's code for the unrolled rounds against BoringSSL's C.
<!-- src: CryptoComparison/RESULTS.md phase 9 ("Portable AES is BearSSL's aes_ct64 … the hashes are the remaining gap"); the same file's "phase 3, the curves" ("the product in C for the optimized build … the portable builds keep the Swift product") and "phase 9" ("The curves, RSA, ChaCha20-Poly1305 and HKDF were already ahead") -->

**What portability costs.** CryptoKit and CommonCrypto keep their assembly in every row, so the portable build's real
price is against the hardware build: AES-128-CTR over 1 MB takes 88 µs optimized (the final run) and 4.3 ms portable
(phase 9), about 49× (arithmetic on those two records). The portable build is for platforms without ARM's crypto
instructions, never for speed on Apple silicon. The figure's portable tab shows each of these rows with every
implementation in its baseline.
<!-- src: CryptoComparison/RESULTS.md, the final run (AES-128-CTR 1 MB, Bytes 88 µs) and phase 9 (4.3 ms), M1 Max; 4,300 / 88 = 48.9 -->

### 8.4 Reading a result honestly

Four rules, each with the example from this module that taught it:

1. **Compare times only within one interleaved run.** Times drift 5–10% between runs, and parallel rows more: the final
   run's 16 MB 8-lane rows swung up to 2× (AES-128-GCM open 16 MB 738 → 1,412 µs). The twelve-chain AES-CTR kernel's p50
   swung between 69 and 79 µs for AES-128 while its p25 agreed between runs, which is why that record uses p25 and never
   mixes it with p50.
2. **Instructions are not cycles.** SHA-256 over 1 MB runs 100 instructions a block against BoringSSL's 116 and takes
   92.8 cycles a block against the libraries' ~82–83 (M1 Max): the limit is `sha256h`'s latency and a register
   assignment, not instruction count. In the other direction, stitching Poly1305 into ChaCha20's loop barely changed the
   instructions for 1 MB (8.77 → 8.64 M) and cut the time by 40% (M3 Ultra): counted alone, it would have looked like a
   failure.
3. **A microbenchmark of a part doesn't predict the whole.** Rows built from LLVM's wide integers cut a standalone
   P-384 field multiply from 284 to 185 instructions and made the curve operations 10–16% slower once inlined (register
   pressure, M3 Ultra). A dedicated P-256 square ran fewer instructions and more cycles an ECDH. Measure the operation
   the caller runs.
4. **Old baselines are controls.** The 2.4× regression in P-256 ECDH was visible only against the history: today's
   numbers alone looked like a gap to BoringSSL. Keep the baselines, and compare instruction counts against them after any
   sweeping change, an access-level change included.
<!-- src: AGENTS.md "Benchmarks" ("times drift 5–10% between runs"); CryptoComparison/RESULTS.md, the final run's last paragraph (M1 Max); Bytes/Benchmarks/RESULTS.md "2026-11-27: AES-CTR with 12 blocks in flight" ("The new kernel's p50 swung between runs (AES-128 79 and 69 µs …) while the old one's didn't; p25 agreed", M1 Max); CryptoComparison/RESULTS.md "2026-11-28: phase 5, the hashes" (92.8 cycles, 100 against 116 instructions, ~82–83, M1 Max); Bytes/Benchmarks/RESULTS.md "2026-11-17 … ChaCha20-Poly1305, stitched" (8.77 → 8.64 M, −40%; M3 Ultra per the file's header); Bytes/Benchmarks/RESULTS-ecc.md "What worked, what didn't" (284 → 185, +10–16%, M3 Ultra); CBytesCrypto.h comment after `bytes_p256_multiply` (520 K against 537 K instructions, 170 K against 164 K cycles); LESSONS.md "Ask the old baselines first" -->

### 8.5 Round 2 (2026-11-29)

Writing and reviewing this document was itself a performance review. Explaining each short path from its object file
found leads that two optimization phases had passed over, and a second round acted on them the next day. The tables
above are the final run's; this subsection gives what round 2 changed and its run, baseline `cmp-round2-optimized`
(optimized Bytes against BoringSSL with its assembly, M1 Max).
<!-- src: CryptoComparison/RESULTS.md "2026-11-29: round 2 (baseline cmp-round2-optimized: …)" ("The leads came from writing and reviewing Bytes/CRYPTO-OPTIMIZATION.md"); LESSONS.md "Writing the documentation was a performance review" -->

**What changed:**

1. **Round keys and GHASH powers read at constant indices.** `AES.encryptBlocks` (the keystream pass of every short GCM
   message) indexed the stored round keys with the round number, and `AESGCM.absorbAggregated` indexed the stored powers
   of H with the block number. A stored `InlineArray` indexed by a variable was copied to the stack for the access, so
   the release object moved the whole table through memory around every round, or every block hashed. Now
   `encryptBlocks` reads the fifteen round keys once at constant indices and switches on the round count (`AES.round`,
   `AES.lastRound`), `AES.encrypt(_:)` is a one-block pass of it, and `absorbAggregated` switches on the block count
   into one specialization per count (`aggregate(_:hash:of:)`). A local copy of the array doesn't help (LLVM merges it
   back), and neither does going through its `span`. [CO §3.2](#32-aes-gcm-stitching-aggregated-ghash-and-the-short-path)
   has the technique.
2. **Counter mode's tail in one pass.** After the twelve- and eight-block batches, `counterModeTail` makes the rest in
   one pass of 1, 2, 4, or 8 blocks (`counterModePass`), advances the counter once per block used, and keeps a partial
   block's rest pending.
3. **ChaCha20-Poly1305's fixed calls inlined.** `Poly1305.blocks` is `@inline(always)` (the `@inline(__always)` hint
   was ignored three times in one function) without its capturing nested function, `lengths` and `tag` are inlined, and
   `blocks4`'s `place` is a static function: `seal` and `open` call no Poly1305 function and no `swift_beginAccess`.
4. **DIT through Apple's API.** `withDataIndependentTiming` now calls `timingsafe_enable_if_supported()` and
   `timingsafe_restore_if_supported(_:)` through C wrappers in `CBytesCrypto` (`bytes_timingsafe_enable`/`restore`;
   Swift's `Darwin` doesn't export them), so the CPU check, the speculation barrier after the write, and per-thread
   nesting are Apple's ([CO §4.3](#43-data-independent-timing)). A new test, `dataIndependentTimingIsSetAndNests`,
   checks DIT set inside a scope, kept set after a nested scope's restore, and cleared after the outer one, where the CPU
   has FEAT_DIT; the older `dataIndependentTimingIsRestored` checked only that it was left as found. The symmetric
   ciphers still run without DIT (about 38 ns an enable and restore, against 20 for the old bare `msr` pair): the
   user's decision.
5. **Poly1305's carries without branches** (a defect the round's code review found and fixed). The release object
   branched on carries of the Poly1305 accumulator (`adds` then `b.lo`), and the accumulator depends on the secret r: in
   the whole-block loop since before round 2, and in three more places once round 2 inlined `lengths` and `tag`.
   `Poly1305.absorb` and `tag` now take every carry as a 128-bit sum's top word, and `Tools/calls --branches` on
   `ChaCha20Poly1305.seal`/`open` and `ChaCha20.seal`/`open` shows every remaining `b.lo`/`b.hs` testing a length or an
   offset. The fix has a cost at the smallest size: the empty seal went from 378 to 448 cycles (`CryptoTiming`), about
   20 ns, because the carry chains are serial where predicted branches had let the core run ahead; 64 and 1,350 bytes got
   faster (894 and 4,273 cycles).
<!-- src: CryptoComparison/RESULTS.md "Round 2 in detail" (steps 1–4 and the review's findings); CryptoComparison/RESULTS.md round 2, "Poly1305's carries without branches"; ROUND2-BRIEF.md "Addendum: Poly1305's carries" item 6 (CryptoTiming 378 → 448 cycles empty seal; 894 and 4,273 cycles at 64 and 1,350 B, M1 Max); Bytes/Sources/BytesCrypto/AES.swift (`encryptBlocks`, `round`, `lastRound`, `encrypt(_:)`, `counterModeTail`, `counterModePass`), AESGCM.swift (`absorbAggregated`, `aggregate(_:hash:of:)`), ChaCha20Poly1305.swift (`Poly1305.blocks`, `lengths`, `tag`, `ChaCha20.place`), DataIndependentTiming.swift, CBytesCrypto.h (`bytes_timingsafe_enable`, `bytes_timingsafe_restore`); Bytes/Tests/BytesCryptoTests/ECDSASigningTests.swift (`dataIndependentTimingIsSetAndNests`, `dataIndependentTimingIsRestored`); LESSONS.md "A stored `InlineArray` indexed by a variable is copied to the stack for the access", "DIT on Apple platforms" (38 against 20 ns, M1 Max), "`@inline(__always)` on a function a caller grew past was ignored three times in one function" -->

Per operation, from `CryptoTiming` (M1 Max, idle, the binary from before round 2 and the one after, run alternately):

| Operation | Instructions before → after | Cycles before → after |
|---|---:|---:|
| AES-128-CTR, 1 KiB | 2,801 → 1,827 | 786–795 → 299 |
| AES-128-GCM seal, 0 B | 850 → 546 | 255 → 100 |
| AES-128-GCM seal, 64 B | 1,238 → 769 | 411 → 141 |
| AES-128-GCM seal, 1,350 B | 5,316 → 4,802 | 1,245 → 983 |
| ChaCha20-Poly1305 seal, 0 B | 1,520 → 1,441 | 376 → 364 |
| ChaCha20-Poly1305 seal, 64 B | 2,356 → 2,097 | 980 → 912 |
| ChaCha20-Poly1305 seal, 1,350 B | 13,957 → 13,707 | 4,432 → 4,354 |
| P-256 signing (DIT through `timingsafe`) | 204,719 → 204,705 | 61,638–61,659 → 61,602–61,846 |
<!-- src: CryptoComparison/RESULTS.md "Round 2 in detail", the CryptoTiming table (M1 Max, idle, 20,000 iterations; P-256 signing 5,000, two runs each) -->

The 64-byte seal's instructions fell 38% and its cycles 66%: the copies' loads waited on their own stores
(store-to-load forwarding) every round, so the cycles they cost were far more than their instructions. Signing's
cycles didn't move with Apple's DIT calls. The ChaCha20-Poly1305 rows are from before the carry change (item 5), which
moved them to 448, 894, and 4,273 cycles.

The comparison's run, Bytes against BoringSSL, from the record (its AES rows; the record's two ChaCha20-Poly1305 rows,
from before the carry change, are replaced by the table after it):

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
<!-- src: CryptoComparison/RESULTS.md "2026-11-29: round 2 (baseline cmp-round2-optimized …)", table, verbatim but for its two ChaCha20-Poly1305 rows (M1 Max; the "Final run" column is cmp-final-optimized) -->

The record on the carry fix, verbatim:

> **Poly1305's carries without branches** (the round's code review): the release object branched on carries of the
> Poly1305 accumulator, which depends on the secret r. The whole-block loop had done so since before this round; the
> round's inlining of `lengths` and `tag` added three more branches. `Poly1305.absorb` and `tag` now take every carry as a
> 128-bit sum's top word, and `Tools/calls --branches` on `ChaCha20Poly1305.seal`/`open` and `ChaCha20.seal`/`open`
> shows no branch fed by an accumulator's `adds`: each remaining `b.lo`/`b.hs` tests a length or an offset. ChaCha rows
> after it (baseline `cmp-round2-chacha`, this run; Bytes ÷ BoringSSL): seal 0 / 16 / 64 / 1,350 B 0.75 / 1.26 / 1.18 /
> 1.31 (157 / 278 / 305 / 1,358 ns), open 0.61 / 1.20 / 1.23 / 1.01. The empty seal lost 20 ns (CryptoTiming: 378 → 448
> cycles; the carry chains are serial where predicted branches let the core run ahead), and is still ahead.
<!-- src: CryptoComparison/RESULTS.md "2026-11-29: round 2", the paragraph "Poly1305's carries without branches", verbatim (M1 Max) -->

ChaCha20-Poly1305 after the carry change, baseline `cmp-round2-chacha` (time per operation, Bytes ÷ BoringSSL):

| Size | Seal | Open |
|---|---:|---:|
| 0 B | 157 ns (0.75) | 136 ns (0.61) |
| 16 B | 278 ns (1.26) | 284 ns (1.20) |
| 64 B | 305 ns (1.18) | 311 ns (1.23) |
| 1,350 B | 1,358 ns (1.31) | 1,200 ns (1.01) |
| 1,373 B | 1,371 ns (1.32) | 1,214 ns (1.01) |
| 16 KB | 8.585 µs (0.86) | 8.585 µs (0.78) |
<!-- src: `Tools/bench-table CryptoComparison --pivot Bytes --metric 'Time \(wall clock\)' --filter '^ChaCha' cmp-round2-chacha` (M1 Max), 2026-11-29; it has no 1 MB rows -->

A constant-time defect cost speed to fix only at the empty message, and the empty seal is still ahead of BoringSSL. The
lesson is the old one, found again: what decides whether code branches on a secret is the release object, and inlining
can add such branches to a function that had none, so only the static branch list
(`Tools/calls --branches`, [CO §4.5](#45-calls---branches-loops---require--forbid-and-the-codegen-list)) on the shipped
object catches it, and it must be rerun after every change that inlines more into a secret-handling function.

Every other row moved within the 5–10% that separates runs: the curves, RSA, the hashes and KDFs, the 1 MB ciphers, and
the lanes. For those, the final run's values in 8.2 stand.
<!-- src: CryptoComparison/RESULTS.md, round 2 ("Every other row is within the 5–10% that separates runs") -->

**What moved in the Ahead and Behind lists of 8.2:** AES-CTR at 1 KB is no longer behind (1.00 and 1.03). Short AES-GCM
open is level or close (1.07–1.30 at 0–64 B, 1.00–1.03 at 1,350 B), while seal still trails (1.27–1.46×).
ChaCha20-Poly1305, after the carry change, is ahead at 0 B (0.61–0.75) and closer at 64 B (1.18–1.23); open at 1,350 B is
level (1.01). The other Behind rows are as the final run gives them.

**What's left after round 2, with what is known of its cause** (the record's list):

- **AES-GCM seal at 0–1,373 B (1.27–1.46×).** Open is level or near it at the same sizes, so the gap is seal's own fixed
  cost; the cause hasn't been found. Messages of 7–9 blocks still copy the powers table
  (`listings/r2-gcm-absorb-tail.txt`), a remaining lead.
- **ChaCha20-Poly1305 seal at 16–1,373 B (1.18–1.32× after the carry change), and open at 16 and 64 B (1.20,
  1.23).** Open at 1,350–1,373 B is level (1.01). The four-block vector pass's latency.
- **AES-CTR at 1 MB (1.15–1.25× CommonCrypto).** About 12.5–12.9 vector µops a block.
- **The P-256 and RSA products against assembly**, and SHA's register assignment, as before (9.1).
<!-- src: CryptoComparison/RESULTS.md, round 2, "What's left, with the cause known" (M1 Max); ROUND2-BRIEF.md "What changed" item 1 and listings/README.md "Round 2" (`r2-gcm-absorb-tail.txt`: cases of 7–9 blocks still copy the tables) -->

### 8.6 Results on the M3 Ultra

The standings above are the M1 Max's. The M3 Ultra's, with every package at its latest version and BoringSSL with its
assembly, are separate: the two machines never share a table. The wall times were measured on a loaded machine (other
sessions kept the load at 12–27), so instructions carry the claims and the times are rough.

Instructions per call (`Bytes` rows, before and after the changes of §3.2.4, §3.2.6, §3.7, §3.9, and §3.10; nothing rose
but multi-lane rows, which a rerun put back within 0.5%):

| Rows | Change |
|---|---:|
| Every P-384 operation (key generation, ECDH, sign, verify, X.509 G3) | −15 to −17% |
| P-256 sign digest | −9.9% |
| AES-GCM 16–64 B, and 1,373 B (a tail) | −4 to −10% |
| AES-GCM 0 B and 1,350 B | −2 to −4% |
| CTR, ChaCha20-Poly1305, scrypt, RSA, hashes | within ±0.3% |

Where Bytes stands (wall time, Bytes ÷ the best other): P-384 is the fastest everywhere, 0.64 to 0.75 of the best other
(CryptoKit or BoringSSL) for key generation, ECDH, signing, and verification; X.509 G3 parse and check 0.58; scrypt 0.67 to
0.73. AES-GCM open from 64 B to 1,373 B matches BoringSSL (1.00 to 1.05), and seal from 16 B to 1,373 B is 1.18 to 1.34
of it. P-256 ECDH is 1.30 and signing 1.23 (BoringSSL's P-256 is assembly).
<!-- src: CryptoComparison/RESULTS.md "2026-12-05: the M3 Ultra benchmark pass (baselines `m3u-1205-before` → `m3u-1205-crypto` → `m3u-1205-after`)": the instruction table and "Where Bytes stands" paragraph (M3 Ultra, load 12–27) -->

---

## 9. What Swift cannot reach yet

BytesCrypto beats every competitor on most rows and trails BoringSSL's hand-written assembly on some. This section lists
where, says what the machine code shows is the cause, names the levers that exist but are not pulled, and collects every
experiment that was measured and rejected, so the next attempt starts from the record. Swift's compilation pipeline is
[FOUNDATIONS.md §4](FOUNDATIONS.md#4-how-swift-becomes-machine-code); what the code needs from the language is
[OPTIMIZATION.md Part IV](OPTIMIZATION.md#part-iv-swift-features-for-performance-and-safety).

### 9.1 Where the gap is, and what it is

The rows that are behind (M1 Max), grouped by cause. The short cipher rows are round 2's (`cmp-round2-optimized` for
AES-GCM, `cmp-round2-chacha` for ChaCha20-Poly1305, 8.5); every other row is the final run's (`cmp-final-optimized`), which round 2 left within run-to-run drift:

| Rows | Ratio | Run | Cause |
|---|---:|---|---|
| SHA-1/224/256 at 1 MB, and their HMACs | 1.07–1.13 | final | the register assignment of the destructive `sha256h` (`sha1c` likewise): only inline assembly fixes it |
| P-256 sign; ECDH and verify; key generation | 1.31; 1.17–1.26; 1.09 | final | the field product: C with clang's carry builtins, about 35 cycles a product, against `ecp_nistz256`'s hand-scheduled assembly |
| HPKE seal / open | 1.16 / 1.20 | final | P-256 |
| RSA verify 2048–4096 | 1.26–1.33 (with parse 1.07–1.12) | final | Montgomery products: 9.6 instructions a product against 6.2 in BoringSSL's `armv8-mont` assembly |
| AES-GCM seal 0–1,373 B | 1.27–1.46 | round 2 | seal's own fixed cost: open is level or near it at the same sizes; cause not found |
| ChaCha20-Poly1305 seal 16–1,373 B; open 16 and 64 B | 1.18–1.32; 1.20, 1.23 | round 2, after the carry change (`cmp-round2-chacha`) | the four-block vector pass's latency (open at 1,350–1,373 B is level, 1.01) |
| AES-CTR 1 MB | 1.13 / 1.21 | final | 4.4 cycles a block against CommonCrypto's 3.8; about 12.5–12.9 vector µops a block |
| AES-GCM seal 16 KB and 1 MB; AES-256 open | 1.10–1.20; 1.03–1.07 | final | the stitched loop at 67% of slots retiring useful work, bound by vector throughput (CO §3.2) |
<!-- src: CryptoComparison/RESULTS.md, the final run's Behind table, "phase 3, the curves" ("about 35 cycles in C with clang's carry builtins … against ecp_nistz256's hand-scheduled assembly"), and "2026-11-29: round 2" ("What's left": AES-GCM seal 1.27–1.46×, ChaCha20-Poly1305 seal 1.18–1.32× after the carry change and open 1.20 / 1.23 at 16 / 64 B, open level at 1,350–1,373 B (1.01), baseline cmp-round2-chacha; AES-CTR 1 MB "about 12.5–12.9 vector µops a block"); the same file's "phase 4, RSA" (9.6 against 6.2 instructions a product), "phase 5, the hashes" (SHA-1 likewise); Bytes/Benchmarks/RESULTS.md "2026-11-27" (67% of slots, M1 Max) -->

Two gaps of the final run are closed: AES-CTR at 1 KB (2.6× → 1.00) and most of short AES-GCM open (to 1.07–1.30 at
0–64 B, 1.00–1.03 at 1,350 B). Both were fixed costs the listings showed once someone read them: the round keys and the
powers of H copied to the stack around every round, and a counter-mode tail made one block at a time (8.5).
<!-- src: CryptoComparison/RESULTS.md "2026-11-29: round 2" (M1 Max) and "Round 2 in detail", steps 1–2 -->

Four causes account for the rest, except short AES-GCM seal's gap, whose cause isn't known yet.

**1. Register assignment of destructive instructions.** `sha256h` overwrites its first operand, so the hash state it
consumes must be copied first for `sha256h2`. LLVM ties `sha256h` to a fresh copy of the state on every quad of rounds, so
each quad starts on a just-copied register; BoringSSL copies the state for `sha256h2`'s source and runs both in place.
The listing of Bytes' loop shows the copies (`mov.16b`) before each pair:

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
<!-- src: listings/sha-instructions.txt, `SHA256.compressWithInstructions`, addresses b9bf0–b9c14 (the release object of BytesCrypto, Xcode 27.3, Swift 6.4.4, `Tools/loops BytesCrypto.o '(SHA1|SHA256|SHA512Core)\.compressWithInstructions' --body`): 100 instructions a block, 17 `mov.16b` -->

`sha256h` has 4 cycles of latency and issues every 2 cycles. Bytes' loop takes 92.8 cycles a block against the libraries'
~82–83, with fewer instructions (100 against 116). A C probe that pins BoringSSL's assignment with inline assembly ran at
85.1 cycles a block, against 93.4 for the same C without it. No source order changed LLVM's choice: BoringSSL's
instruction order exactly, or `sha256h2` first, gave the same code (M1 Max). The figure in
[CO §3.5](#35-sha-hardware-rounds-constants-and-the-register-assignment-limit) steps through both assignments.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 5, the hashes" (`Tools/cpu-probe insn sha`: latency 4, one every 2 cycles; 92.8 against ~82–83; 100 against 116; 85.1 against 93.4; "Reordering in Swift … changed nothing"; M1 Max per that file's header); LESSONS.md "A destructive instruction run on a just-copied register costs latency" -->

**2. Carry chains.** Multi-limb arithmetic is chains of `adds`/`adcs` through the carry flag. Swift reaches them
through `UInt128` and `addingReportingOverflow`, and LLVM compiles some forms badly: a borrow through `UInt128`'s bit 127
became five instructions a limb where one `sbcs` does (−13% of ECDH's instructions once fixed), and interleaving two
chains made LLVM save and restore the flags (`mrs`/`msr NZCV`) between them. Clang's `__builtin_addcll` and
`__builtin_subcll` in an `always_inline` C function did better than any Swift form, −12% of an ECDH's cycles; that is why
P-256's product was C in the hardware build until 2026-12-12, and is now Swift with the same carries through
`Builtin`'s overflow intrinsics ([CO §3.8](#38-p-256-a-field-in-c-a-comb-masked-selection-signed-windows)).
For RSA the opposite held: a plain C CIOS Montgomery product (clang -O3) was twice as slow as Swift's product scanning.
That was the C's form, not CIOS: in 2026-12-21's Swift, CIOS rows carrying their own top limb into a shared four-limb
window run at the multipliers' bound, 5.3 instructions a product against product scanning's 7.9–9.5 ([§3.11](#311-rsa-verification)).
<!-- src: LESSONS.md "Borrows through UInt128's bit 127 compile badly", "Interleaved carry chains make LLVM save the flags" (−12% cycles an ECDH; the C CIOS "twice as slow as the Swift product scanning"); CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves" and "phase 4, RSA" (M1 Max) -->

Where it ran, the C product was inlined and fully unrolled (what follows is that C, until 2026-12-12). The header declared `bytes_p256_multiply` `static
inline __attribute__((always_inline))` with constant loop bounds, and every specialized P-256 function inlined it:
`JacobianPoint.doubled` for P-256 was about 1,240 straight-line instructions, with no loop and no call. The only calls to
it (`bl _bytes_p256_multiply`) came from `P256Field`'s generic protocol witnesses for `*` and `squared`, the
unspecialized path. That standalone copy is rolled, with its limbs in stack arrays, because the Release build compiles
the header's code with `optsize` (its LLVM attributes: `alwaysinline … optsize`), and LLVM doesn't fully unroll under
`optsize`; the inlined copies take their callers' attributes and unroll. The row loop of the standalone copy, which is
what the hot path does not run:

```asm
; The row loop of the standalone bytes_p256_multiply: one word of b times each of a's four limbs.
; x12 = a's limbs (an array on the stack), x17 = the word of b for this row, x13 = the low-half array, x14 = the
; high-half array, x16 = the byte offset (0, 8, 16, 24). <L1> is the loop's label; the b.ne jumps back to it.
; The limbs live in memory (ldr, str) because the loop is rolled; the inlined, unrolled copies keep them in registers.
<L1>:
ldr    x0, [x12, x16]         ; load a's limb at byte offset x16 (base register + offset register)
umulh  x1, x17, x0            ; high 64 bits of limb × b's word
mul    x0, x17, x0            ; low 64 bits of the same product
str    x0, [x13, x16]         ; store the low half into the low-halves array
str    x1, [x14, x16]         ; store the high half into the high-halves array
add    x16, x16, #0x8         ; next limb: offset += 8 bytes
cmp    x16, #0x20             ; compare with 32 (four limbs): sets the flags
b.ne   <L1>                   ; loop while not equal, reading the flags cmp set
```
<!-- src: listings/p256-multiply-c.txt (`xcrun objdump --disassemble-symbols=_bytes_p256_multiply` on the release object of BytesCrypto, Xcode 27.3, Swift 6.4.4), loop L1; listings/README.md, corrected 2026-11-29 ("Every specialized P-256 function inlines it fully unrolled: `JacobianPoint.doubled` for P-256 is about 1,240 straight-line instructions, no loop, no call"; the standalone copy rolled under `optsize`); `Tools/calls listings/BytesCrypto.o '.' --callee '_bytes_p256_multiply'` (only the protocol witnesses for `squared` and `*` call it, one call each); Bytes/Sources/CBytesCrypto/include/CBytesCrypto.h, `bytes_p256_multiply` and the comment before it -->

The −12% of an ECDH's cycles that the C product measured is the inlined, unrolled code.
<!-- src: listings/README.md, corrected ("The −12% the C product measured is the inlined, unrolled code"); CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves" (M1 Max) -->

**3. C in a module header is compiled by Swift's LLVM, with its limits.** The C shim is header-only and compiled as part
of the Swift module, by Swift's copy of LLVM rather than clang's pipeline. Two of its measured limits: a helper with loops
over computed bounds stayed rolled with the limbs in stack arrays (twice the instructions), and a helper taking
`uint64_t z[9]` by pointer cost 8% more cycles than the same code in one function. The header's response was constant
bounds and one function, and the inlined copies unroll. A third limit is the build's optimization attributes: the header's
code is compiled with `optsize` in Release, which is why the standalone copy above stays rolled.
<!-- src: LESSONS.md "C in a module header is compiled by Swift's LLVM, with its limits"; the comment before `bytes_p256_multiply` in `CBytesCrypto.h` until 2026-12-12 ("LLVM left a row helper's loops over computed bounds rolled with the limbs in stack arrays (twice the instructions), and the reduction as a function of its own, taking the limbs by pointer, cost 8% more cycles"); listings/README.md, corrected (`alwaysinline … optsize`) -->

**4. Short-size latency.** Below about a kilobyte, what limits an operation is its longest dependency chain and its
branches, not its throughput. ChaCha20's key block runs faster as four scalar quarter rounds than as a vector pass for
an empty message, because 1-cycle scalar steps make a shorter chain than 2–3-cycle vector ones, and ChaCha20-Poly1305's
remaining gap (seal at 16–1,373 B, open at 16 and 64 B) is its four-block vector pass's latency. In the final run AES-GCM's short path lost 12.8% of
its cycles to mispredicted loop exits, the loops over the associated data and over the tail running different trip
counts from one call to the next; round 2 then found most of its fixed cost elsewhere, in tables copied through memory
(8.5). What remains, seal at 1.27–1.46× with open level or near it, has no cause found yet.
<!-- src: LESSONS.md "At short sizes, the shortest chain wins, not the fewest instructions" (0.12 against 0.30 µs for an empty message; 12.8% discarded); CryptoComparison/RESULTS.md phase 6 and "2026-11-29: round 2" (M1 Max) -->

**A fifth lesson, from round 2: a stored `InlineArray` indexed by a variable is copied to the stack for the access.**
Nothing in the source shows it, and instruction counts understate it: the 64-byte seal lost 38% of its instructions and
66% of its cycles when the copies went, because each copy's loads wait on its stores. Read such tables at constant
indices (all the keys into `let`s and a `switch` on the count, or one specialization per count), and look for `ldp`/`stp`
pairs of q-registers around each round in the disassembly. A local copy of the array and its `span` don't help.
<!-- src: LESSONS.md "A stored `InlineArray` indexed by a variable is copied to the stack for the access"; CryptoComparison/RESULTS.md "Round 2 in detail", CryptoTiming table, gcm-seal-64 (1,238 → 769 instructions, 411 → 141 cycles, M1 Max) -->

**A sixth, from round 2's code review: constant time can cost speed, and inlining can break it.** The release object
branched on carries of the Poly1305 accumulator, which depends on the secret r, in the whole-block loop since before
round 2, and in three more places once round 2 inlined `lengths` and `tag`. Taking every carry as a 128-bit sum's top
word removed the branches and cost the empty seal 20 ns (378 → 448 cycles), because serial carry chains replaced
branches the core had predicted; 64 and 1,350 bytes got faster. Rerun `Tools/calls --branches` on every
secret-handling function after any change that inlines more into it (8.5).
<!-- src: CryptoComparison/RESULTS.md "2026-11-29: round 2", "Poly1305's carries without branches"; ROUND2-BRIEF.md "Addendum: Poly1305's carries" item 6 (CryptoTiming, M1 Max) -->

### 9.2 The levers that exist, and are not pulled

- **Inline assembly.** A three-instruction helper in `CBytesCrypto` pinning SHA-256's register assignment would close
  the 1 MB hashing gap: the C probe ran 85.1 against 93.4 cycles a block. This repository does not write assembly; the
  decision is the user's.
- **`Builtin` intrinsics.** Swift's `Builtin` module reaches `aese`, `aesmc`, `sha256h`, and `pmull`, not overloaded
  intrinsics such as `tbl1`. The C shims are `always_inline` already, so moving to builtins changes which module holds
  the wrappers, not the machine code, and the `sha512h` and `eor3` builtins crash the compiler for iOS-family targets.
  The plan keeps them last and optional.
- **Multi-buffer hashing and parallel PBKDF2.** Interleaving two to four independent messages on one core would hide
  the SHA instructions' latency, which a single message's chain can't; PBKDF2's output blocks in parallel would help
  multi-block outputs. Neither is implemented, and neither helps a single message's row in the comparison.
- **The 7–9-block cases of `absorbAggregated`.** After round 2, the cases for seven to nine blocks still copy the
  nine-entry tables to the stack (`stp q…` in `listings/r2-gcm-absorb-tail.txt`); the smaller cases don't. A lead for the
  short GCM seal's remaining gap, not yet taken.
- **DIT for the symmetric ciphers.** Apple's `timingsafe` calls cost about 38 ns an enable and restore on the M1 Max:
  nothing on a signature, a third of a short AEAD message. Whether the AEADs run under DIT is the user's decision; today
  they don't.
<!-- src: listings/README.md "Round 2" (`r2-gcm-absorb-tail.txt`); LESSONS.md "DIT on Apple platforms" (38 ns, M1 Max); CryptoComparison/RESULTS.md "Round 2 in detail", step 4 ("the symmetric ciphers stay without DIT (the user's decision)") and "Left open after the 2026-11-28 and 2026-11-29 rounds" -->
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 5, the hashes" ("a three-instruction inline-assembly helper in CBytesCrypto, which this repository doesn't write: left for the user"), "Method" ("The C shims stay": builtins; the iOS-family crash), "phase 8, multi-core" ("Not done"), and "Left open after the 2026-11-28 and 2026-11-29 rounds" (multi-buffer, PBKDF2, `Builtin`); LESSONS.md "Swift's `Builtin` reaches `aese`, `aesmc`, `sha256h`, and `pmull`"; Writeups/Codecs-Crypto-Plan-2026-11-28.md decision 12 -->

### 9.3 The rejected and superseded experiments, in one table

Each was measured and lost, or was not pursued for a stated reason. The names match the technique sections of §3.

| Experiment | Measured effect | Source | Machine |
|---|---|---|---|
| NEON Poly1305 | not pursued: it would compete with eight-block ChaCha20 for the vector pipes in the stitched loop | `Bytes/Benchmarks/RESULTS.md` 2026-11-17, "Reverted or not done" | (not measured) |
| ChaCha20's rotate by 8 as `tbl` | double round 264 → 323 instructions: the table's register forced spills | `RESULTS.md` 2026-11-18, "Tried and reverted" | M3 Ultra |
| SIMD4 Salsa20/8 | 3× slower: 49.2 against 16.5 ms for ROMix at N = 2¹⁴, r = 8 | `RESULTS-scrypt-x509.md`, "Salsa20/8: scalar beats vector here" | M3 Ultra |
| GHASH's recurrence shortened (`y·H⁸` added last, the reduction kept in vector registers) | 6–8% fewer instructions, no change in time (seal 1 MB 168–172 µs either way) | `RESULTS.md` 2026-11-27 | M1 Max |
| Karatsuba's middle term in vectors (the lane picks moved into vectors with `ext`) | open 18% slower (158 → 188 µs for 64 opens of 16 KB) | `RESULTS.md` 2026-11-27 | M1 Max |
| Schoolbook's fourth `pmull` | lost the same way (no number recorded) | LESSONS.md "The compiler's scalarization can be the better code" | M1 Max |
| A dedicated square in Swift; a dedicated square in C | 520 K against 537 K instructions an ECDH, but 170 K against 164 K cycles: the doubling's shifts are one serial chain | `P256Field.swift`, comment on `squared` (in `CBytesCrypto.h` after `bytes_p256_multiply` until 2026-12-12); `CryptoComparison/RESULTS.md` phase 3 | M1 Max (the plan's) |
| The reduction's carries folded into one chain | −10% instructions, +3.5% cycles | LESSONS.md "Interleaved carry chains make LLVM save the flags" | M1 Max |
| m·p₃ by shifts; the reduction's carries deferred to the end | measured and rejected (no numbers recorded) | `CryptoComparison/RESULTS.md` phase 3 | M1 Max |
| CIOS in C | 721 K instructions and 215 K cycles an ECDH, against 537 K and 164 K | `P256Field.swift`, comment on `squared` (in `CBytesCrypto.h` after `bytes_p256_multiply` until 2026-12-12) | M1 Max (the plan's) |
| A C row helper with loops over computed bounds | twice the instructions; the reduction as its own function, taking the limbs by pointer, 8% more cycles | `CBytesCrypto.h`, comment before `bytes_p256_multiply` (until 2026-12-12); LESSONS.md "C in a module header is compiled by Swift's LLVM, with its limits" | M1 Max (the plan's) |
| P-256's special reduction inside the generic `Residue` | +5% instructions a verification, +7% an ECDH | `RESULTS-ecc.md`, v2 | M3 Ultra |
| Rows as LLVM wide integers (`Builtin.Int384`) | a standalone multiply 284 → 185 instructions, +10–16% inlined | `RESULTS-ecc.md`, v3 and "What worked, what didn't" | M3 Ultra |
| P-256's dedicated square in the generic field | +3% verification, +5% ECDH instructions (kept for P-384 only) | `RESULTS-ecc.md`, v10 | M3 Ultra |
| The square's cross products and the reduction's products in one loop (RSA) | 7.7 instructions a product, the columns' work unchanged | `CryptoComparison/RESULTS.md` phase 4 | M1 Max |
| CIOS in plain C (RSA) | clang -O3: 5,474 cycles and 26 K instructions a 2048-bit product, twice Swift's | `CryptoComparison/RESULTS.md` phase 4 | M1 Max |
| RSA: `InlineArray` subscripts in the product loops | two compares and a branch a product kept; limbs through pointers took 377 K → 315 K instructions a verification | `RESULTS-rsa.md`, v4 | M3 Ultra |
| RSA: checked `-` for the indices | 394 K instructions: the bounds checks stayed and overflow checks joined them | `RESULTS-rsa.md`, "What didn't work or wasn't tried" | M3 Ultra |
| RSA: Karatsuba for squares | not tried (about 8% of a 2048-bit verification's products) | `RESULTS-rsa.md`, "What didn't work or wasn't tried" | — |
| `InlineArray` planes (bitsliced AES) | 22 ms a megabyte (33 `memcpy` calls a batch), against 4.3 ms as struct fields | `CryptoComparison/RESULTS.md` phase 9 | M1 Max |
| SHA-512's state in captured variables | 638 instructions a block against 519; 12 `swift_beginAccess` calls a block | `RESULTS.md` "Crypto cleanup (2026-11-19)" | M3 Ultra |
| SHA-256 rounds reordered in Swift | BoringSSL's order exactly, or `sha256h2` first: no change | `CryptoComparison/RESULTS.md` phase 5 | M1 Max |
| Eight AES chains | superseded by twelve: AES-128-CTR 1 MB 85 / 84 → 70 / 69 µs, AES-256 120 / 120 → 90 / 90 µs (p25) | `RESULTS.md` 2026-11-27 | M1 Max |
| Round 2: a local copy of the round keys (`let keys = roundKeys`), or reading them through the array's `span` | no help: LLVM merges the local copy back, and the `span` path is a `memcpy` of the whole struct; only constant indices removed the copies | `CryptoComparison/RESULTS.md` "Round 2 in detail", step 1 ("Only constant indices remove them"); LESSONS.md "A stored `InlineArray` indexed by a variable is copied to the stack for the access" | M1 Max |
| Round 2: the `sealBatches` peel (the plan's step 5) | not done: about 2% of a batch's instructions, by the plan's review | `CryptoComparison/RESULTS.md` "Round 2 in detail", step 5 | — |
| **Superseded, not rejected:** R² mod n at parse (v9) | parsing −71%, verification +3% at the time; replaced by long division (key parse 6.4–22 → 0.12–0.15 µs) | `RESULTS-rsa.md` v9; `CryptoComparison/RESULTS.md` phase 4 | M3 Ultra; M1 Max |
<!-- src: as each row's Source column; Bytes/Benchmarks/RESULTS.md's machine rule (lines 10–11: M3 Ultra except sections whose heading says M1 Max; the 2026-11-27 section's heading says M1 Max); CryptoComparison/RESULTS.md header and "Method" (the plan's measurements, on an idle M1 Max; "phase N" in the Source column is that file's "2026-11-28: phase N" section); RESULTS-ecc.md, RESULTS-rsa.md, RESULTS-scrypt-x509.md (M3 Ultra) -->

### 9.4 What would help, and where it is proposed

Two Swift proposals that `OPTIMIZATION.md` Part IV lists touch this module:

- **SE-0544**, mutation and consumption in a noncopyable type's `deinit`: accepted, not in Swift 6.4.4 ("'self' is
  immutable" in a `deinit`). It would let a `~Copyable` value wipe a secret in its `deinit` without a heap holder; today
  `SecretBytes` is a class for that reason.
- **SE-0543**, `InlineArray` `==` and `Hashable`: implemented for Swift 6.5, not 6.4.4. A tag comparison would still go
  through `constantTimeEquals`: `==` is free to stop at the first difference.
<!-- src: Bytes/OPTIMIZATION.md Part IV, §3.13 "Smaller gaps" table (SE-0544: "Accepted; Swift 6.4.4 says 'self' is immutable"; SE-0543: "Implemented for Swift 6.5; does not typecheck on 6.4.4"), https://github.com/swiftlang/swift-evolution/blob/main/proposals/0544-mutate-or-consume-in-deinit.md, https://github.com/swiftlang/swift-evolution/blob/main/proposals/0543-inline-array-hashable.md -->

See [OPTIMIZATION.md §3.13](OPTIMIZATION.md#313-smaller-gaps) for both. The other needs this document's records show are
observations, and the survey behind Part IV lists no proposal for any of them:

- a way to pin the register assignment of a destructive instruction (9.1, cause 1);
- partial specialization of generic functions, so a function generic in a hash type can still run specialized curve
  arithmetic (5.3);
- guaranteed unrolling of loops with constant trip counts, in Swift ([CO §3.9](#39-p-384-in-swift) on P-384's
  written-out rows) and in C compiled through a module header, whatever its optimization attributes (9.1, cause 3);
- value barriers for constant-time code, so masks stay masks whatever the optimizer learns.

## Glossary

Each term is bold where the text first defines it; this list collects them alphabetically. The cryptography's terms
(the primitives, the fields and curves, the instructions, constant time) are in
[CRYPTO-FOUNDATIONS.md's glossary](CRYPTO-FOUNDATIONS.md#glossary), the processor's and compiler's in
[FOUNDATIONS.md's glossary](FOUNDATIONS.md#glossary), and the Bytes toolkit's in
[OPTIMIZATION.md's glossary](OPTIMIZATION.md#glossary). Where an entry here names one of their terms (aggregated
GHASH, the comb, product scanning), it says what BytesCrypto does with it.

- **Add-back**: the rare step of `RSAModulus.toMontgomery`'s long division that adds n′ back when a quotient digit was
  one too big; it runs about once in 2⁶³ steps for random input (Knuth: of order 2/b), so `RSATests` reaches it with
  Hacker's Delight's divmnu case ([§3.11](#311-rsa-verification)).
- **Addition chain (`P256Field.inverted`)**: P-256's inversion a^(p − 2) as a fixed sequence of squarings and products
  built from p − 2's bits: 255 squarings and 12 products, 267 field products against the 4-bit window's 298
  ([§3.8](#38-p-256-a-field-in-c-a-comb-masked-selection-signed-windows)).
- **`AES.Counter`, counter layouts**: the next counter block, its layout, and any pending keystream. The layouts are
  128-bit little-endian (WinZip AES), the last four bytes big-endian and wrapping (GCM's inc32), and the last eight
  big-endian, wrapping with no carry (CommonCrypto's CTR_BE) ([§2.2](#22-aes-and-counter-mode)).
- **Aggregated GHASH**: BytesCrypto's GHASH XORs eight blocks' unreduced products against H⁸ … H¹ and reduces once,
  with two more `pmull`s (`reduceInVectors`); a tail's blocks and the lengths block use Hᵏ … H¹ the same way
  ([§3.2.2](#322-ghash-by-pmull-three-products-eight-blocks-one-reduction)).
- **Allocation row**: CryptoComparison's twin `Allocations: ROW: IMPLEMENTATION` of each timing row, which counts only
  `mallocCountTotal` and `syscalls`, single-threaded and apart from the timing; threaded rows have none
  ([§5.1](#51-the-gates-and-the-two-baselines)).
- **Allocation rule**: the span, `InlineArray`, and `…Bytes` forms don't allocate; the forms that return `[UInt8]`,
  `[[UInt8]]`, or `String` allocate once per call ([§2.12](#212-summary-table), [§5.2](#52-where-the-zeros-come-from)).
- **Bitsliced AES (`AESBitsliced`), plane**: the portable builds' cipher, a port of BearSSL's `aes_ct64`: four blocks
  transposed into eight 64-bit planes, plane i holding bit i of all 64 bytes, so SubBytes is Boyar and Peralta's
  circuit, 115 two-input gates as the code writes it, applied to whole planes; the planes are a struct's eight stored
  properties (`BitPlanes`), which keeps them in registers.
- **Blocks in flight**: independent blocks whose round chains the core overlaps. Counter mode keeps twelve: a unit that
  takes four operations a cycle at 3 cycles of latency needs about twelve, and twelve states still fit beside fifteen
  round keys in the 32 vector registers ([§3.1](#31-aes-counter-mode-twelve-chains-in-flight)).
- **BoringSSL, `NoAsm`**: BoringSSL called directly through the `CCryptoBoringSSL` module of swift-crypto 5.2.0, with
  its assembly (`--reference asm`, the default) or built with `OPENSSL_NO_ASM` (`NoAsm`): its portable C, the
  competitor the portable builds are judged against ([§8.1](#81-the-harness)).
- **Branch list (`Tools/calls --branches`)**: each conditional branch of the compiled functions with its count,
  mnemonic, and direction (`back` is a loop's); every forward branch must test a public value
  ([§4.2](#42-masks-over-branches-in-the-instruction-stream)).
- **`Builtin` intrinsic**: an LLVM intrinsic reached through Swift's `Builtin` module (the `BuiltinModule` feature). It
  reaches `aese`, `aesmc`, `sha256h`, and `pmull` but not overloaded intrinsics, and `sha512h` and `eor3` crash the
  compiler for iOS-family targets, so the C shim stays ([§1.3](#13-three-builds-and-the-c-shim)).
- **Carry builtins**: clang's `__builtin_addcll` and `__builtin_subcll`, two `llvm.uadd.with.overflow` calls and the OR
  of their overflow bits. P-256's Montgomery product was C with them until 2026-12-12 (`bytes_p256_multiply`, −12% of an
  ECDH's cycles against Swift's `UInt128` carries); `P256Field.adc` and `sbb` now write the same intrinsics through
  `Builtin`, and compile to the same code ([§3.8](#38-p-256-a-field-in-c-a-comb-masked-selection-signed-windows)).
- **`CBytesCrypto`, header-only C shim**: BytesCrypto's C module, one header of `static inline
  __attribute__((always_inline))` wrappers, one per cryptography instruction, plus DIT (P-256's field product was in it until 2026-12-12); Swift
  inlines each wrapper as the instruction itself ([§1.3](#13-three-builds-and-the-c-shim)).
- **Chain bound, throughput bound**: what limits a loop: its longest dependency chains, or the issue slots its µops
  need. Count every vector µop: at about 12.5 a block in all, twelve AES blocks need 37.5 issue cycles against 32 for
  their chains, so the slots bind ([§3.1](#31-aes-counter-mode-twelve-chains-in-flight)); `Tools/counters` tells which.
- **`_checkIndex` regression**: P-256's ECDH at 1.94 M instructions after an access-level change pushed the ladder past
  the inliner's budget, leaving `InlineArray._checkIndex` a call at 5,383 sites; point doubling and addition
  `@inline(never)` took it back to 0.816 M ([§3.8](#38-p-256-a-field-in-c-a-comb-masked-selection-signed-windows)).
- **`codegen-check`, `codegen.txt`**: `CryptoComparison/codegen.txt` listed each hot loop's required instructions and
  forbidden calls, and the hot functions that may not call `_checkIndex`, `swift_allocObject`, or `swift_once`;
  `codegen-check` ran `Tools/loops` and `Tools/calls` over the optimized build after each phase. Retired 2026-12-21:
  its rows are in `Bytes/codegen-gates.tsv`, run by `Tools/codegen-gates Bytes` (`none` and `nobranch` rows).
- **`Column` (`RSAModulus.Column`)**: RSA's column accumulator: two two-limb sums, `t` and `u`, that the products
  alternate between so each `adds`/`adcs` need not wait on the previous product's flags, and a shared top limb, `top`,
  merged once a column ([§3.11](#311-rsa-verification)).
- **Comb (`multiplyGenerator`)**: P-256's k·G in 37 signed 7-bit windows, each adding an entry of its own literal
  table of 1·2⁷ⁱG … 64·2⁷ⁱG by one mixed addition; no doublings run between windows (one is computed and selected in
  the last, defensively). P-384 has none ([§3.8](#38-p-256-a-field-in-c-a-comb-masked-selection-signed-windows)).
- **Combination by powers**: joining the lanes' chunk MACs in order, each computed from zero: y ← y·Hᴸ ⊕ g for GHASH,
  h ← h·rᴸ + g mod 2¹³⁰ − 5 for Poly1305, L the chunk's block count, Hᴸ and rᴸ by square-and-multiply on the public L
  ([§6](#6-multi-core-parallelciphers-tls-lanes-scrypt-lanes)).
- **`constantTimeEquals`**: the public comparison of two spans with no early exit (the OR of their bytes' XORs); the
  AEADs' `open` and the `lanes:` forms compare tags with it ([§4.1](#41-the-rules-in-the-sources)).
- **Contest class**: a CryptoComparison type (`Sources/Contestants/`) per primitive that holds the inputs, keys set up
  beforehand, and an output buffer, with one method per implementation doing one operation ([§8.1](#81-the-harness)).
- **Core row, API row**: CryptoComparison's two kinds of row. A core row keeps keys outside the timed call, writes into
  the caller's buffer, and passes digests where the API allows; an API row times the library's natural one-shot call,
  allocations included ([§8.1](#81-the-harness)).
- **CryptoComparison**: the benchmark-only package at the repository's root that compares BytesCrypto with CryptoKit,
  Security, CommonCrypto, BoringSSL, and swift-crypto on BoringSSL, so no library package takes a third-party
  dependency; its rows are named `<primitive> <size>: <implementation>` ([§8.1](#81-the-harness)).
- **CryptoKit, Security, CommonCrypto**: Apple's cryptography, compared as the system ships it, with its own hardware
  code in every row and every build ([§8.1](#81-the-harness)).
- **`CryptoTables`**: the executable that writes `ECGeneratorTables.swift`, the comb's and verification's tables, as
  literal data from the module's own arithmetic, so no use pays a `swift_once` check
  ([§1.1](#11-what-is-in-the-module)).
- **`CryptoTiming`**: the executable that runs one operation many times with a chosen secret and prints the
  instructions and cycles of the measured loop (from `proc_pid_rusage`, after a warm-up pass); `ct-check`'s driver
  ([§4.4](#44-toolsct-check-constant-time-by-counts)).
- **`ct-check`**: `Tools/ct-check` runs a program once per secret and repeat, takes each secret's minimum instruction
  count, and says `same` when the minima's spread is within max(T, 3 × noise); its positive control, ECDSA
  verification over different digests, differs ([§4.4](#44-toolsct-check-constant-time-by-counts)).
- **Destructive operand, register assignment**: `sha256h` overwrites its first operand while `sha256h2` needs the old
  value, so one copy a quad is unavoidable; the assignment decides whether it sits on the chain (a C probe: 93.4
  cycles a block as LLVM assigns, 85.1 as BoringSSL does) ([§9.1](#91-where-the-gap-is-and-what-it-is)).
- **Differential test**: the same input through two implementations, the outputs compared; it needs no published
  answer, so it reaches every length, key, and split point ([§7.3](#73-differential-tests)).
- **Eight-block ChaCha20**: `ChaCha20.xor` keeps one block per vector lane, word w of blocks 0 to 7 in one
  `SIMD8<UInt32>`, so each quarter-round step is one instruction for eight blocks; `xorTransposed` transposes the words
  back into blocks ([§3.3](#33-chacha20-eight-blocks-across-lanes-and-the-three-short-paths)).
- **Fast set, bulk set**: `swift test` runs the fast set; `BULK_TESTS=1 swift test -c release` adds the `.bulk` suites.
  Wycheproof's vectors split by class (a result and its sorted flags): one of each class in the fast set, the rest in
  the bulk set (`VectorSplit`) ([§7.2](#72-project-wycheproof)).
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
  key's factor is precomputed (`powerSums`); LLVM forms the block's in general registers, which measured faster than
  vectors ([§3.2.1](#321-stitched-seal-and-open)).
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
- **Long-division entry (`RSAModulus.toMontgomery`)**: entering Montgomery form as s·R mod n by long division, s·2⁶⁴
  mod n once per limb, instead of a product with R² mod n; key parsing went from 6.4–22 µs to 0.12–0.15
  ([§3.11](#311-rsa-verification)).
- **Masked select, scan (`combSelect`)**: reading every table entry and keeping one with an all-ones-or-zero mask, so no
  address depends on a secret; the comb's scan is 14 NEON instructions an entry, all 64 entries every window
  ([§3.8](#38-p-256-a-field-in-c-a-comb-masked-selection-signed-windows)).
- **Multi-buffer hashing**: several independent messages interleaved, so that one's `sha256h` issues while another's
  waits; it would hide the hash chain's latency, needs a batch API, and is not implemented
  ([§3.5](#35-sha-hardware-rounds-constants-and-the-register-assignment-limit)).
- **`MutableRawSpan`**: a non-escapable view of memory someone else owns, which the callee may write but not keep
  ([§1.2](#12-design-rules-every-api-follows)).
- **Noise (as `ct-check` measures it)**: the largest gap between a secret's two smallest runs. The widest spread of any
  secret's runs, the first definition, let one interrupted run hide a 500-instruction difference
  ([§4.4](#44-toolsct-check-constant-time-by-counts)).
- **Optimized, portable, and portable-no-c builds**: Bytes' three builds: the default traits; `--traits Portable` (the
  C modules' portable fallbacks); `--disable-default-traits` (no C). Both portable builds compile the same Swift for
  BytesCrypto, so its matrix has two columns, hardware and Swift ([§1.3](#13-three-builds-and-the-c-shim)).
- **Overlapping loads (`loadPaddedWords`)**: 1 to 15 bytes read without reading past them: two overlapping 8-byte loads
  for 8 or more, two 4-byte loads for 4 to 7, bytes below that, each shifted into place; for GCM's and Poly1305's last
  partial block ([§3.2.4](#324-short-messages-and-tails)).
- **`P256Field`**: P-256's field for its prime's shape: −p⁻¹ mod 2⁶⁴ is 1, so each reduction round's multiplier is the
  low limb, and m·p is two shifts and one full multiply; Swift in every build, carries through `Builtin`
  ([§3.8](#38-p-256-a-field-in-c-a-comb-masked-selection-signed-windows)).
- **Partial specialization**: specializing a function for some of its generic parameters only. Swift doesn't, so a
  signing entry generic in its hash ran the curve arithmetic unspecialized (14.9 M instructions against 2.04 M) until
  it was split ([§3.10](#310-ecdsa-verification-and-signing)).
- **Poisoned output**: CryptoComparison fills each contest's output buffer with `0xA5` before each implementation runs,
  so one that writes nothing can't pass on the last one's bytes ([§7.3](#73-differential-tests)).
- **Powers table (`powers`, `powerSums`)**: H¹ … H⁹ and each one's halves XORed (the key's Karatsuba factor), computed
  once in `AESGCM.init` in the hardware build, 288 bytes inside the value; the loops use H⁸ … H¹, the short path H⁹
  ([§3.2.2](#322-ghash-by-pmull-three-products-eight-blocks-one-reduction)).
- **Product scanning (`RSAModulus.multiply`)**: RSA's Montgomery product one column of a·b + q·n at a time in a
  three-limb accumulator, each result limb stored once; it replaced CIOS, then gained a stack workspace, unrolling by
  four, and two accumulators a column ([§3.11](#311-rsa-verification)).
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
- **`Residue`**: the generic Montgomery arithmetic mod the curves' primes and orders, over 4 or 6 limbs with CIOS
  rows; P-384's field and the scalars mod n ([§3.9](#39-p-384-in-swift)).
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
  unsigned 4-bit windows took 64) ([§3.8](#38-p-256-a-field-in-c-a-comb-masked-selection-signed-windows)).
- **SLP's trap**: LLVM's SLP vectorizer turning a scalar kernel's edges into vector code: scalar Salsa20/8's XOR and add
  moved every word between register files; loading 64-bit pairs keeps them scalar, and `Tools/loops … --forbid` holds
  it ([§3.7](#37-scrypt-memory-and-a-chain-that-stays-scalar)).
- **Starting point, final run**: CryptoComparison's two complete runs (M1 Max), baselines `cmp-before-optimized` and
  `cmp-final-optimized`; the phases between have their own (`cmp-phase3-curves`, `cmp-phase4-rsa-division`,
  `cmp-phase6-aead`, `cmp-phase8-lanes`, `cmp-portable-noasm*`) ([§8.2](#82-results-the-optimized-build-m1-max)).
- **Stitching**: two independent computations on different units in one loop body, close enough for the core's window
  to hold both: AES rounds with GHASH's `pmull` products, ChaCha20's vector rounds with Poly1305's multiplies
  ([§3.2.1](#321-stitched-seal-and-open), [§3.4](#34-poly1305-limbs-and-stitching-with-chacha20)).
- **swift-crypto on BoringSSL**: swift-crypto 5.x re-exports CryptoKit on Darwin, so CryptoComparison builds a patched
  copy with its `canImport(CryptoKit)` and `canImport(CommonCrypto)` gates forced off; `bench check-references`
  confirms none of its objects calls Apple's cryptography ([§8.1](#81-the-harness)).
- **TLS record layer**: `TLSRecordProtection` seals and opens one record; `TLSRecordSealer` and `TLSRecordOpener` are
  `~Copyable` `ResettableByteTransform`s (so `ByteTransform`s) that frame a stream into records. With `sealingLanes`
  above 1 the sealer seals full records in parallel, the stream unchanged ([§6.6](#66-tls-records-and-scrypt)).
- **Twelve-block kernel (`AES.counterModeBatches12`, `batches12`, `round12`)**: counter mode on 192 bytes at a time: an
  `@inline(never)` switch over the nine pairs of key size and counter layout, each case one straight-line loop of the
  `@inline(__always)` body `batches12` ([§3.1](#31-aes-counter-mode-twelve-chains-in-flight)).
- **Typed errors (`BytesError`, `TLSAlert`)**: every throwing API names its error. BytesCrypto throws five of
  `BytesError`'s cases (`.mismatch`, `.invalidValue`, `.insufficientCapacity`, `.insufficientData`, `.trailingData`);
  record protection throws the `TLSAlert` to send, and the TLS stages a `BytesError`, keeping the alert in `alert`
  ([§5.4](#54-typed-throws-and-the-error-model)).
- **Variable-base ladder (`JacobianPoint.multiply`)**: k·P for a point known only at run time: 1P … 16P built per call,
  then 52 signed 5-bit windows (77 for P-384): 255 doublings and 52 additions whatever the digits, each entry read
  under masks ([§3.8](#38-p-256-a-field-in-c-a-comb-masked-selection-signed-windows)).
- **Win, tie, ceiling**: a win is a p50 below every competitor's beyond the run's noise, with no more mallocs or system
  calls than any; within 5% is a tie, not a win; where a hardware unit bounds everyone, equal is the ceiling, shown with
  `Tools/counters`. A row without a competitor is not won ([§8.1](#81-the-harness)).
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
- **Zero-malloc gate**: a package-benchmark threshold file in `Thresholds/` holding `"mallocCountTotal" : 0` for one
  `Allocations:` benchmark; `swift package benchmark thresholds check` fails if that row's p90 malloc count rises above
  zero. BytesCrypto has nineteen ([§5.1](#51-the-gates-and-the-two-baselines)).
