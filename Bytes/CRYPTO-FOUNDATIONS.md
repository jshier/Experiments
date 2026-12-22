# From bits to ciphertext: the mathematics and hardware behind BytesCrypto

A cryptographic primitive is a small function with a precisely stated promise: this cipher's output looks random to
anyone without the key, this tag can't be forged, this signature can only come from the private key. Every design
choice in BytesCrypto follows from such a promise and from the machine that keeps it. A nonce is 12 bytes and must never
repeat because counter mode's promise depends on it. A tag is compared without an early exit because the time a
comparison takes can reveal how much of a forgery was right. ECDSA nonces come from HMAC over the key and the message
because a nonce used twice reveals the key. A table index must not depend on a key because the cache remembers which
line was read. This document explains those promises, the mathematics each algorithm needs to keep them, and the ARMv8
instructions that make them fast.

**Who it is for.** You have a computer science degree, you write Swift, and you know cryptography as "encryption,
hashes, and keys exist". You have read [FOUNDATIONS.md](FOUNDATIONS.md), or you follow its links when a section uses a
pipeline, a vector lane, or a dependency chain. Everything else is built up here: groups and fields before elliptic
curves, modular arithmetic before Montgomery form, GF(2⁸) before AES, GF(2¹²⁸) before GHASH.

**What it builds up.** First the vocabulary: what each primitive is for (§1). Then the arithmetic every algorithm
needs (§2). Then each primitive in turn, each with a worked small example and the standard's own test vector: AES and
counter mode (§3), authenticated encryption (§4), hashes and key derivation (§5), elliptic curves (§6), and RSA, HPKE,
certificates, and TLS 1.3 (§7). It ends with the hardware: ARMv8's cryptography instructions (§8), and what "constant
time" means on a core that predicts branches and caches memory (§9).

**What it does not do.** It designs no protocols and proves nothing: security notions appear only as far as they
explain a design choice. It makes no audit claim. BytesCrypto says of itself that it is not independently audited.
<!-- src: Bytes/Sources/BytesCrypto/ChaCha20Poly1305.swift, the type's documentation ("not independently audited") -->
The companion document, [CRYPTO-OPTIMIZATION.md](CRYPTO-OPTIMIZATION.md), covers BytesCrypto's APIs, the techniques
that make each primitive fast in Swift, and how it compares with CryptoKit, Security, CommonCrypto, BoringSSL, and
swift-crypto.

**How to read it.** Each section introduces its terms in **bold** where it defines them; the [Glossary](#glossary)
collects them. Every number is followed by an HTML comment naming its source in the repository, invisible in rendered
Markdown (the online page shows them on request). The online page draws the figures marked in the text as interactive
diagrams: you can step through an AES round, type numbers into a Montgomery product, and add points on a small curve.
In the Markdown each figure has a text version in its place.

**The machines.** Numbers come from an Apple M1 Max (8 performance and 2 efficiency cores, about 3.23 GHz) or an Apple
M3 Ultra (24 performance and 8 efficiency cores, about 4.05 GHz), and each number says which. (The M1 Max's
performance cores measured 3.21 GHz under the AES loops: §8.) CryptoComparison's
measurements through 2026-11-29 and the records of 2026-11-27 and 2026-11-28 are M1 Max, and its 2026-12-05 pass is M3
Ultra; the older sections of `Bytes/Benchmarks/RESULTS.md`
and its `RESULTS-ecc.md`, `RESULTS-rsa.md`, and `RESULTS-scrypt-x509.md` are M3 Ultra. The two machines never share a
table: their clocks and cores differ, so a ratio across them means nothing. Software: macOS 27.2 and release builds;
CryptoComparison and the listings use Xcode 27.3 with Swift 6.4.4, and the older M3 Ultra log names its own compiler
(Swift 6.4.2).
The M3 Ultra's instruction and memory measurements (§8) are the hardware probes of 2026-11-29 (macOS 27.2.1, Xcode 27.3,
Swift 6.4.4; clock 4.05 GHz, median of three calibrations: 4.043–4.052 GHz). The probe set of 2026-12-16 (macOS 27.3,
Xcode 27.3 (27C47), clock 4.055 GHz) repeats them within noise; where it differs, a figure below says so.
<!-- src: Tools/probes/results/M3-Ultra-2026-12-16/machine.tsv (macos 27.3 (26C62); xcode 27.3 (27C47); swift 6.4.4) and insn-clock.tsv (median 4.055 GHz); insn.tsv of that set against 2026-11-29 (every instruction row this document quotes within noise; the `aese`+`aesmc` pair reads 2.67 cycles, not 2.70); sysctl 2026-12-20: Apple M3 Ultra, 24 performance and 8 efficiency cores; Bytes/FOUNDATIONS.md "The machines"; Bytes/Benchmarks/RESULTS.md lines 10–11 (M3 Ultra except the sections marked M1 Max); CryptoComparison/RESULTS.md header (M1 Max); Tools/probes/results/M3-Ultra-2026-11-29/machine.tsv (macos 27.2.1 (26B131), xcode 27.3, swift 6.4.4) and insn-clock.tsv (median 4.050 GHz) -->

**A note on the listings.** Assembly in this document comes from the release object of BytesCrypto (Xcode 27.3, Swift
6.4.4, the default build), disassembled with `xcrun objdump -d --no-show-raw-insn --symbolize-operands`, or from small
probes compiled for this document; each listing says which. What a probe shows is the compiler's output for that
probe, not a number from the benchmarks. Files named `listings/…` and `probes/…` are the documents' working set, kept
outside the repository (`~/Scratch/crypto-docs.noindex/` on the machine that made them). Each is reproducible: a
listing by running the command it names (`Tools/loops`, `Tools/calls`, or `objdump`) on BytesCrypto's release object
(`swift build -c release --target BytesCrypto` in `Bytes`), a probe by compiling its source as the text says.

**Prerequisites from FOUNDATIONS.md.** [§1.2, latency and dependency chains](FOUNDATIONS.md#12-latency-throughput-and-dependency-chains),
[§2, SIMD and NEON](FOUNDATIONS.md#2-simd-and-neon), [§2.9, the carry-less multiply, AES, and SHA
instructions](FOUNDATIONS.md#29-carry-less-multiply-crc-aes-and-sha-instructions), [§3.4, flags and
selects](FOUNDATIONS.md#34-compare-branch-and-select), and [§5.1, instructions against cycles](FOUNDATIONS.md#51-instructions-cycles-and-time).

**The standards.** Each section cites the standard it follows by section number.

| Standard | What it defines | Used in |
|---|---|---|
| [FIPS 197](https://csrc.nist.gov/pubs/fips/197/final) | AES | §3 |
| [SP 800-38A](https://csrc.nist.gov/pubs/sp/800/38/a/final) | Counter mode | §3.4 |
| [SP 800-38D](https://csrc.nist.gov/pubs/sp/800/38/d/final); McGrew and Viega, "The Galois/Counter Mode of Operation (GCM)" (2005), for its test vectors | AES-GCM | §4.1–§4.3 |
| [RFC 8439](https://www.rfc-editor.org/rfc/rfc8439) | ChaCha20, Poly1305, and their AEAD | §4.4–§4.6 |
| [FIPS 180-4](https://csrc.nist.gov/pubs/fips/180-4/upd1/final); NIST's [examples with intermediate values](https://csrc.nist.gov/projects/cryptographic-standards-and-guidelines/example-values) | SHA-1 and SHA-2 | §5.1–§5.2 |
| [RFC 2104](https://www.rfc-editor.org/rfc/rfc2104), [RFC 5869](https://www.rfc-editor.org/rfc/rfc5869), [RFC 8018](https://www.rfc-editor.org/rfc/rfc8018), [RFC 7914](https://www.rfc-editor.org/rfc/rfc7914) | HMAC, HKDF, PBKDF2, scrypt | §5.3–§5.6 |
| [SEC 1](https://www.secg.org/sec1-v2.pdf), [FIPS 186-5](https://csrc.nist.gov/pubs/fips/186-5/final), [RFC 6979](https://www.rfc-editor.org/rfc/rfc6979) | Elliptic-curve keys, ECDH, ECDSA, deterministic nonces | §6 |
| [RFC 8017](https://www.rfc-editor.org/rfc/rfc8017), [RFC 4055](https://www.rfc-editor.org/rfc/rfc4055) | RSA, PKCS #1 v1.5 and PSS signatures, PSS keys in certificates | §7.1–§7.3 |
| [RFC 9180](https://www.rfc-editor.org/rfc/rfc9180) | HPKE | §7.4 |
| [ITU-T X.690](https://www.itu.int/rec/T-REC-X.690), [RFC 5280](https://www.rfc-editor.org/rfc/rfc5280), [RFC 7468](https://www.rfc-editor.org/rfc/rfc7468) | DER, X.509 certificates, PEM | §7.5 |
| [RFC 8446](https://www.rfc-editor.org/rfc/rfc8446), [RFC 8448](https://www.rfc-editor.org/rfc/rfc8448) | TLS 1.3 and its example traces | §7.6 |
| [Arm A64 instruction set](https://developer.arm.com/documentation/ddi0602/latest) | `AESE`, `AESMC`, `PMULL`, `SHA256H`, `SHA512H`, `EOR3`, `UMULH`, `ADCS`, and the `DIT` register | §8, §9 |
| Apple, [Writing ARM64 code for Apple platforms](https://developer.apple.com/documentation/xcode/writing-arm64-code-for-apple-platforms) | Data-independent timing on Apple silicon | §9.3 |

## Contents

- [1. What each primitive is for](#1-what-each-primitive-is-for)
  - [1.1 Primitives, keys, and nonces](#11-primitives-keys-and-nonces)
  - [1.2 Confidentiality: block ciphers, stream ciphers, modes](#12-confidentiality-block-ciphers-stream-ciphers-modes)
  - [1.3 Integrity: hashes, MACs, AEAD](#13-integrity-hashes-macs-aead)
  - [1.4 Keys from other keys: KDFs and password hashing](#14-keys-from-other-keys-kdfs-and-password-hashing)
  - [1.5 Public keys: agreement, signatures, encryption, certificates](#15-public-keys-agreement-signatures-encryption-certificates)
  - [1.6 Where each primitive sits, and what is not here](#16-where-each-primitive-sits-and-what-is-not-here)
- [2. Arithmetic: groups, fields, limbs, and Montgomery](#2-arithmetic-groups-fields-limbs-and-montgomery)
  - [2.1 Modular arithmetic, groups, and fields](#21-modular-arithmetic-groups-and-fields)
  - [2.2 Big integers as limbs](#22-big-integers-as-limbs)
  - [2.3 Montgomery form](#23-montgomery-form)
  - [2.4 Constant-time arithmetic, in one paragraph (forward to §9)](#24-constant-time-arithmetic-in-one-paragraph-forward-to-9)
- [3. Block ciphers: AES and counter mode](#3-block-ciphers-aes-and-counter-mode)
  - [3.1 The structure of AES](#31-the-structure-of-aes)
  - [3.2 GF(2⁸): another field, behind SubBytes and MixColumns](#32-gf2-another-field-behind-subbytes-and-mixcolumns)
  - [3.3 AES round by round: FIPS 197's example](#33-aes-round-by-round-fips-197s-example)
  - [3.4 Counter mode and its three layouts](#34-counter-mode-and-its-three-layouts)
  - [3.5 What AES alone does not give](#35-what-aes-alone-does-not-give)
- [4. Authenticated encryption: GCM, ChaCha20, Poly1305](#4-authenticated-encryption-gcm-chacha20-poly1305)
  - [4.1 Authenticating with a polynomial: universal hashing](#41-authenticating-with-a-polynomial-universal-hashing)
  - [4.2 GF(2¹²⁸) and GHASH](#42-gf2-and-ghash)
  - [4.3 AES-GCM assembled](#43-aes-gcm-assembled)
  - [4.4 ChaCha20: add, rotate, XOR](#44-chacha20-add-rotate-xor)
  - [4.5 Poly1305: the field 2¹³⁰ − 5](#45-poly1305-the-field-2--5)
  - [4.6 ChaCha20-Poly1305 assembled (RFC 8439 §2.8)](#46-chacha20-poly1305-assembled-rfc-8439-28)
  - [4.7 The AEAD interface as a contract](#47-the-aead-interface-as-a-contract)
- [5. Hashes, MACs, and key derivation](#5-hashes-macs-and-key-derivation)
  - [5.1 The Merkle–Damgård construction](#51-the-merkledamgård-construction)
  - [5.2 SHA-256: schedule, rounds, and SHA-512's pairing](#52-sha-256-schedule-rounds-and-sha-512s-pairing)
  - [5.3 HMAC](#53-hmac)
  - [5.4 HKDF](#54-hkdf)
  - [5.5 PBKDF2](#55-pbkdf2)
  - [5.6 scrypt](#56-scrypt)
- [6. Elliptic curves](#6-elliptic-curves)
  - [6.1 The group law](#61-the-group-law)
  - [6.2 P-256 and P-384](#62-p-256-and-p-384)
  - [6.3 Coordinates: affine, projective, Jacobian](#63-coordinates-affine-projective-jacobian)
  - [6.4 Scalar multiplication](#64-scalar-multiplication)
  - [6.5 Field inversion and square roots](#65-field-inversion-and-square-roots)
  - [6.6 ECDH](#66-ecdh)
  - [6.7 ECDSA and its nonces](#67-ecdsa-and-its-nonces)
- [7. RSA, HPKE, certificates, and TLS 1.3](#7-rsa-hpke-certificates-and-tls-13)
  - [7.1 RSA](#71-rsa)
  - [7.2 Padding: PKCS #1 v1.5 and PSS](#72-padding-pkcs-1-v15-and-pss)
  - [7.3 RSA in Montgomery form, and entering it by division](#73-rsa-in-montgomery-form-and-entering-it-by-division)
  - [7.4 HPKE (RFC 9180), base mode](#74-hpke-rfc-9180-base-mode)
  - [7.5 DER, PEM, and X.509](#75-der-pem-and-x509)
  - [7.6 TLS 1.3: the key schedule and the record layer](#76-tls-13-the-key-schedule-and-the-record-layer)
- [8. The hardware: ARMv8's cryptography instructions](#8-the-hardware-armv8s-cryptography-instructions)
  - [8.1 What the CPU provides, and how code asks](#81-what-the-cpu-provides-and-how-code-asks)
  - [8.2 AES: `aese`, `aesmc`, and why twelve blocks](#82-aes-aese-aesmc-and-why-twelve-blocks)
  - [8.3 `pmull` and GHASH](#83-pmull-and-ghash)
  - [8.4 SHA instructions](#84-sha-instructions)
  - [8.5 NEON for ARX: ChaCha20 across lanes](#85-neon-for-arx-chacha20-across-lanes)
  - [8.6 Integer multiply, carries, and flags](#86-integer-multiply-carries-and-flags)
  - [8.7 What the portable builds do instead](#87-what-the-portable-builds-do-instead)
  - [8.8 Chains, throughput, and the vocabulary of FOUNDATIONS §1.2](#88-chains-throughput-and-the-vocabulary-of-foundations-12)
- [9. Constant time](#9-constant-time)
  - [9.1 What can leak](#91-what-can-leak)
  - [9.2 Techniques](#92-techniques)
  - [9.3 Data Independent Timing](#93-data-independent-timing)
  - [9.4 What is deliberately variable time](#94-what-is-deliberately-variable-time)
  - [9.5 How this repository checks it, and what the checks cannot see](#95-how-this-repository-checks-it-and-what-the-checks-cannot-see)
- [Glossary](#glossary)

## 1. What each primitive is for

Cryptography arrives as a list of names: AES, GCM, SHA-256, HMAC, HKDF, ECDSA. Each name is a small function with a
precisely stated promise, and the promise decides how the function may be used and how it must be written. This
section defines the vocabulary the rest of the document uses, once, and ties each term to the BytesCrypto type that
implements it. The mathematics starts in [§2](#2-arithmetic-groups-fields-limbs-and-montgomery).

### 1.1 Primitives, keys, and nonces

A **primitive** is a function with a security promise stated against an attacker: "without the key, the output looks
random", "nobody can find two inputs with the same output". Protocols such as TLS are built from primitives and
inherit their promises only if every primitive is used within its rules.

The data has names. The **plaintext** is the message to protect; the **ciphertext** is what an encryption makes of it.
A **key** is the secret that makes the output depend on who computes it. A **secret key** (or symmetric key) is shared
by both ends and used for encrypting and authenticating. A **private key** is known to one party and has a matching
**public key** that anyone may hold: the private key signs or decrypts, the public key verifies or encrypts. A
**nonce** ("number used once") is a public value that must never repeat under one key; an **IV** (initialization
vector) is the older name for the per-message input of a mode, sometimes a nonce, sometimes required to be random. A
**tag** is a short value computed over a message with a key, which lets the receiver check that the message is the one
that was sent. **Associated data** (AAD) is data the tag covers but the cipher leaves readable, such as a record header.

BytesCrypto's authenticated ciphers show all of these in one call. The example is the `AESGCM` doc comment:

```swift
// Bytes/Sources/BytesCrypto/AESGCM.swift, the AESGCM doc comment
let aead = AESGCM(key: key)                                         // 16 or 32 bytes for TLS
let tag = aead.seal(&message, nonce: nonce, authenticating: header)  // encrypts `message` in place
try aead.open(&message, nonce: nonce, authenticating: header, tag: tag.span.bytes)  // throws `.mismatch` if forged
```

The key is 16, 24, or 32 bytes; the nonce is 12 bytes (a precondition); `seal(_:nonce:authenticating:)` encrypts the
message in place and returns the tag as an `InlineArray<16, UInt8>`; `open(_:nonce:authenticating:tag:)` checks the tag
and decrypts in place, or throws.
<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift AESGCM.init(key:) ("16, 24, or 32 bytes"), seal(_:nonce:authenticating:) -> InlineArray<16, UInt8>, open(_:nonce:authenticating:tag:) throws(BytesError); AESGCM.j0 and counterBlocks: precondition(nonce.byteCount == 12) -->

Each promise is made against an attacker of a stated strength. Four levels recur in this document:

- **Sees ciphertext.** The attacker reads what crosses the network and tries to learn the plaintext or the key.
- **Chooses plaintext.** The attacker gets you to encrypt messages it picks (a web page that makes your browser send
  requests), then reads the results.
- **Modifies messages.** The attacker changes, replays, reorders, or forges ciphertexts and watches how you react.
- **Times your code.** The attacker measures how long your operations take, or shares a CPU with you and watches the
  cache. Code that is correct can still leak its key this way; [§9](#9-constant-time) is about this attacker.

The rest of this section introduces one role at a time. The table is the map:

| Role | Promise | BytesCrypto | Section |
|---|---|---|---|
| Block cipher | a keyed permutation of 16-byte blocks that looks random without the key | `AES` (encryption only) | [§3](#3-block-ciphers-aes-and-counter-mode) |
| Mode of operation | turns the block cipher into a cipher for messages of any length | `AES.Counter`, `AES.counterMode(_:into:counter:)` | [§3.4](#34-counter-mode-and-its-three-layouts) |
| Stream cipher | a keystream that looks random, XORed with the message | ChaCha20 (internal, inside the AEAD) | [§4.4](#44-chacha20-add-rotate-xor) |
| AEAD | confidentiality and integrity of a message and its associated data | `AESGCM`, `ChaCha20Poly1305` | [§4](#4-authenticated-encryption-gcm-chacha20-poly1305) |
| Hash | a fixed-size fingerprint nobody can make collide | `SHA1`, `SHA224`, `SHA256`, `SHA384`, `SHA512` | [§5](#5-hashes-macs-and-key-derivation) |
| MAC | a tag nobody without the key can forge | `HMAC`; GHASH and Poly1305 inside the AEADs | [§5.3](#53-hmac), [§4.1](#41-authenticating-with-a-polynomial-universal-hashing) |
| KDF | keys from a secret that is not yet a uniform key | `HKDF` | [§5.4](#54-hkdf) |
| Password hash | keys from a password, made expensive to guess | `PBKDF2`, `Scrypt` | [§5.5](#55-pbkdf2), [§5.6](#56-scrypt) |
| Key agreement | a shared secret from each side's public key | `P256.PrivateKey.sharedSecret(with:)`, `P384`'s; HPKE | [§6.6](#66-ecdh) |
| Signature | proof that the holder of a private key approved a message | ECDSA (`P256`, `P384`: sign and verify); RSA PKCS #1 v1.5 and PSS (verify only) | [§6.7](#67-ecdsa-and-its-nonces), [§7.1](#71-rsa) |
| Public-key encryption | encrypt to a public key | `HPKE` (RSA encryption is not implemented) | [§7.4](#74-hpke-rfc-9180-base-mode) |
| Certificate | a public key bound to a name by a signature | `X509Certificate`, `isSigned(by:)` | [§7.5](#75-der-pem-and-x509) |
<!-- src: Bytes/Sources/BytesCrypto: AES.swift (`AES` has `encrypt` only), ChaCha20Poly1305.swift (`enum ChaCha20` has no access modifier: internal), SHA.swift (public SHA1, SHA224, SHA256, SHA384, SHA512), KeyDerivation.swift (public HMAC, PBKDF2, HKDF), Scrypt.swift, NISTCurves.swift (sharedSecret(with:), signature(for:), isValidSignature), RSA.swift lines 30–32 ("RSASSA-PSS verification is isValidPSSSignature …; signing and encryption aren't implemented"), HPKE.swift, X509Certificate.swift -->

### 1.2 Confidentiality: block ciphers, stream ciphers, modes

A **block cipher** is a family of permutations of fixed-size blocks, one permutation per key. AES's blocks are 16 bytes:
`AES.encrypt(_:)` maps a `SIMD16<UInt8>` to another, and without the key the mapping should be indistinguishable from
a random permutation. A block cipher alone encrypts exactly 16 bytes. A **mode of operation** extends it to messages.

The obvious mode, encrypting each 16-byte block separately (**ECB**, electronic codebook), fails: equal plaintext blocks
give equal ciphertext blocks, so the ciphertext shows the plaintext's repetitions (an image encrypted this way keeps its
outlines). Every mode in use breaks the repetition with a per-message input.

**Counter mode** (CTR, [NIST SP 800-38A](https://nvlpubs.nist.gov/nistpubs/Legacy/SP/nistspecialpublication800-38a.pdf)
§6.5) never feeds the message to the cipher at all. It encrypts a sequence of counter blocks and XORs the result, the
**keystream**, with the message:

```text
keystream  = E(K, counter₀) ‖ E(K, counter₁) ‖ E(K, counter₂) ‖ …
ciphertext = plaintext ⊕ keystream          (the last block's keystream cut to the message's length)
plaintext  = ciphertext ⊕ keystream          (the same operation)
```

That makes a block cipher into a **stream cipher**: a generator of keystream XORed with the data. Three properties follow,
and BytesCrypto relies on each. There is no padding: a 37-byte message is 37 bytes of ciphertext. Encryption and
decryption are one function (`AES.counterMode(_:into:counter:)` does both). And every block is independent of the
others: block 1000's keystream needs only its counter, which is why AES-CTR can keep twelve blocks in the cipher's
pipeline at once ([§8.2](#82-aes-aese-aesmc-and-why-twelve-blocks)) and split a message across cores
([CRYPTO-OPTIMIZATION §6.2](CRYPTO-OPTIMIZATION.md#62-counter-mode-advance-by-the-chunks-start)). ChaCha20
([§4.4](#44-chacha20-add-rotate-xor)) is a stream cipher of the same shape built without a block cipher.

**Why a nonce must not repeat.** Counter blocks come from the nonce, so two messages under one key and one nonce get the
same keystream k. Then the XOR of the two ciphertexts is the XOR of the two plaintexts: c₁ ⊕ c₂ = (p₁ ⊕ k) ⊕ (p₂ ⊕ k) =
p₁ ⊕ p₂. The key never appears. With four bytes and a keystream made up for the example:

| | bytes |
|---|---|
| p₁ = "SELL" | `53 45 4c 4c` |
| p₂ = "HOLD" | `48 4f 4c 44` |
| keystream k (the same for both) | `3a 91 5c 07` |
| c₁ = p₁ ⊕ k | `69 d4 10 4b` |
| c₂ = p₂ ⊕ k | `72 de 10 43` |
| c₁ ⊕ c₂ = p₁ ⊕ p₂ | `1b 0a 00 08` |
<!-- src: probes/cf-a/check-model.mjs, "two-time pad" line (node); the keystream bytes are made up -->

An attacker who knows or guesses one plaintext reads the other directly; one who knows neither still sees where they
agree (the zero byte: both messages have `L` third). This failure is the **two-time pad**. For AES-GCM a repeated nonce is worse: the two tags
together give an equation whose roots include the hash key H ([§4.1](#41-authenticating-with-a-polynomial-universal-hashing)),
and with H the attacker can forge tags for any message under that key. Joux described the attack in his comments to
NIST, "Authentication failures in NIST version of GCM" (2006,
[PDF](https://csrc.nist.gov/csrc/media/projects/block-cipher-techniques/documents/bcm/joux_comments.pdf)); Böck,
Zauner, Devlin, Somorovsky, and Jovanovic found TLS servers on the Internet repeating GCM nonces and forged content on
them ("Nonce-Disrespecting Adversaries", WOOT 2016, [ePrint 2016/475](https://eprint.iacr.org/2016/475)).

BytesCrypto's counter mode counts in three layouts, because three formats count differently;
[§3.4](#34-counter-mode-and-its-three-layouts) shows them.

### 1.3 Integrity: hashes, MACs, AEAD

Encryption alone hides a message without protecting it: flip a ciphertext bit under counter mode and the same plaintext
bit flips ([§3.5](#35-what-aes-alone-does-not-give)). Integrity needs a second kind of primitive.

A **hash function** maps any input to a fixed-size **digest** (32 bytes for SHA-256) with three promises, from weakest to
strongest attacker goal. **Preimage resistance:** given a digest, nobody can find an input that hashes to it.
**Second-preimage resistance:** given an input, nobody can find another with the same digest. **Collision
resistance:** nobody can find any two inputs with the same digest. Collisions are the easiest to find: among about
2^(n/2) random inputs to an n-bit hash, two probably collide (the **birthday bound**), so a 256-bit hash offers about 2¹²⁸
work against collisions. SHA-1 (160 bits) has had practical collisions since 2017; BytesCrypto keeps it because formats
require HMAC-SHA1 and PBKDF2-HMAC-SHA1 (WinZip AES, TOTP), and HMAC does not depend on collision resistance.
<!-- src: Bytes/Sources/BytesCrypto/SHA.swift, SHA1 doc comment ("Broken for collision resistance, but still what HMAC-SHA1 and PBKDF2-HMAC-SHA1 use where formats require them (WinZip AES, TOTP); HMAC doesn't depend on collision resistance"); the 2017 collision: Stevens, Bursztein, Karpman, Albertini, Markov, "The first collision for full SHA-1" (CRYPTO 2017, https://shattered.io) -->

A hash has no key, so anyone can recompute it: a hash sent next to a message protects nothing against an attacker who
changes both. A **MAC** (message authentication code) is a keyed tag: computing it needs the key, and the promise is
that nobody without the key can produce a valid tag for a message the key's holders did not tag (a **forgery**).
BytesCrypto's general-purpose MAC is `HMAC` ([§5.3](#53-hmac)); the AEADs carry their own, GHASH and Poly1305
([§4.1](#41-authenticating-with-a-polynomial-universal-hashing)).

Checking a tag has a trap. The obvious comparison stops at the first differing byte, so it returns sooner the earlier
the difference is. An attacker who can time it learns how many leading bytes of a guessed tag were right, and finds a
valid tag a byte at a time: at most 256 guesses per byte, 16 × 256 for a 16-byte tag (times the measurements each
guess needs), instead of 2¹²⁸. BytesCrypto compares tags with
`constantTimeEquals(_:_:)`, which ORs the differences of every byte together and looks at the result once:

```swift
// Bytes/Sources/BytesCrypto/SHA.swift
@inlinable
public func constantTimeEquals(_ a: RawSpan, _ b: RawSpan) -> Bool {
    guard a.byteCount == b.byteCount else { return false }
    var difference: UInt8 = 0
    for offset in 0..<a.byteCount {
        difference |= a.byte(at: offset) ^ b.byte(at: offset)
    }
    return difference == 0
}
```

The lengths are public, so the length check may exit early. The standalone function's machine code has no branch that
depends on the bytes ([§9.5](#95-how-this-repository-checks-it-and-what-the-checks-cannot-see) has the listing).
<!-- src: listings/README.md "constantTimeEquals standalone" and listings/constant-time-equals.txt (the release object of BytesCrypto, Xcode 27.3, Swift 6.4.4): every conditional branch tests the length or a loop counter; the result is cset -->

An **AEAD** (authenticated encryption with associated data) is encryption and a MAC designed together under one key:
`seal` encrypts the message and returns a tag over the ciphertext and the associated data; `open` recomputes the tag,
compares, and decrypts only a message whose tag matches. BytesCrypto's two AEADs, `AESGCM` and `ChaCha20Poly1305`, make
one contract: the message is encrypted and decrypted in place, the nonce is 12 bytes, the tag 16 bytes, and a message
that fails its check throws `BytesError.mismatch` and is left holding the ciphertext it was given. The order matters:
plaintext from a forged message must never reach the caller, because what a program does with garbage it believed
authentic (an error message, a crash, a different response time) can itself leak. [§4.3](#43-aes-gcm-assembled) shows how
the hardware AES-GCM path decrypts while it hashes and still keeps the contract.
<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift, AESGCM doc comment ("Opening releases no plaintext from a forged message: when the tag doesn't match, open throws with the buffer holding the ciphertext it was given"), open's "- Throws:" (mismatch; invalidValue if tag isn't 16 bytes); ChaCha20Poly1305.swift doc comment ("Opening leaves a forged message as it was") -->

Every AEAD has a limit on how much one key and one nonce may protect, set by its counter and its MAC's margin:

| Limit | Value | Where |
|---|---|---|
| AES-GCM, one message | 2³⁶ − 32 bytes (2³⁹ − 256 bits): the 32-bit block counter must not wrap into J₀ | `AESGCM.maximumMessageByteCount`; [SP 800-38D](https://nvlpubs.nist.gov/nistpubs/Legacy/SP/nistspecialpublication800-38d.pdf) §5.2.1.1 |
| ChaCha20-Poly1305, one message | 2³² − 1 blocks of 64 bytes: the 32-bit block counter must not wrap | `ChaCha20Poly1305.maximumMessageByteCount`; [RFC 8439](https://www.rfc-editor.org/rfc/rfc8439) §2.8 |
| TLS 1.3, AES-GCM, one traffic key | 23,726,566 full-size records (⌊2²⁴·⁵⌋), then a key update | `TLSCipherSuite.recordLimit`; [RFC 8446](https://www.rfc-editor.org/rfc/rfc8446) §5.5 |
| TLS 1.3, ChaCha20-Poly1305, one traffic key | `UInt64.max`: the 64-bit sequence number runs out first | `TLSCipherSuite.recordLimit`; RFC 8446 §5.5 |
<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift maximumMessageByteCount ("The longest message: 2³⁹ − 256 bits", (1 << 36) − 32); ChaCha20Poly1305.swift maximumMessageByteCount (UInt32.max × 64) and doc comment ("2³² − 1 blocks (RFC 8439's limit…)"); TLS.swift TLSCipherSuite.recordLimit (23_726_566 // ⌊2^24.5⌋; UInt64.max) and its doc comment citing RFC 8446, 5.5 -->

### 1.4 Keys from other keys: KDFs and password hashing

A cipher needs a key of exactly its size, uniformly random. The secrets protocols produce are neither: an elliptic-curve
key agreement yields a 32-byte x-coordinate with structure, TLS needs several keys and IVs from one handshake secret,
and a user types a password. A **key derivation function** (KDF) turns such a secret into keys. BytesCrypto's is HKDF
([RFC 5869](https://www.rfc-editor.org/rfc/rfc5869)), built on HMAC in two steps: **extract** condenses the input into
one uniform pseudorandom key, then **expand** stretches that key into as many output bytes as needed, each output
labeled by an `info` string so that different uses get unrelated keys. TLS 1.3's key schedule and HPKE are layered on it
([§5.4](#54-hkdf), [§7.6](#76-tls-13-the-key-schedule-and-the-record-layer)).

A password is a different problem. A random 128-bit key cannot be guessed; a password can, because people choose from a
small space, and an attacker who steals a password's derived key or verifier can try candidates offline as fast as the
derivation runs. A **password hash** makes each guess expensive. PBKDF2
([RFC 8018](https://www.rfc-editor.org/rfc/rfc8018) §5.2) iterates HMAC thousands of times, which costs time but almost no
memory, so a GPU runs thousands of guesses side by side. scrypt ([RFC 7914](https://www.rfc-editor.org/rfc/rfc7914)) also
needs a large table in memory for each guess (16 MiB at N = 2¹⁴, r = 8), so parallel guessing needs parallel memory.
A random key needs neither: it is already uniform, and there is nothing to guess.
<!-- src: Bytes/Sources/BytesCrypto/Scrypt.swift Scrypt doc comment ("ROMix's table is N × 128 × r bytes (16 MiB for N = 2¹⁴, r = 8 …)") -->

### 1.5 Public keys: agreement, signatures, encryption, certificates

Everything so far assumes both sides already share a key. Public-key cryptography makes one from nothing secret in
advance.

**Key agreement** (Diffie–Hellman, here over elliptic curves: **ECDH**) gives each party a private key and a public key
derived from it; each combines its own private key with the other's public key, and both arrive at the same shared
secret, which an eavesdropper who saw both public keys cannot compute. With a generator point G of the curve's group
([§6.1](#61-the-group-law)) and scalar multiplication written d·G:

```mermaid
flowchart LR
  A["Alice: private a"] --> PA["public A = a·G"]
  B["Bob: private b"] --> PB["public B = b·G"]
  PA -- "sent in the clear" --> SB["Bob computes b·A"]
  PB -- "sent in the clear" --> SA["Alice computes a·B"]
  SA --> S["shared secret: a·b·G"]
  SB --> S
```

In BytesCrypto that is `P256.PrivateKey.sharedSecret(with:)` (32 bytes, the x-coordinate) and P-384's (48 bytes). The
shared secret is input to a KDF, never a key by itself ([§6.6](#66-ecdh)).

A **signature** reverses the roles: the private key's holder computes a value over a message that anyone with the public
key can check, and nobody without the private key can produce one for a new message. BytesCrypto signs and verifies
ECDSA on P-256 and P-384 ([§6.7](#67-ecdsa-and-its-nonces)) and verifies RSA signatures in the PKCS #1 v1.5 and PSS
encodings ([§7.1](#71-rsa)).

**Hybrid encryption** encrypts to a public key without encrypting the message with public-key arithmetic: the sender
makes a fresh key pair, agrees a secret with the recipient's public key, derives an AEAD key from it, and seals the
message; the recipient repeats the agreement with its private key. HPKE ([RFC 9180](https://www.rfc-editor.org/rfc/rfc9180))
standardizes this, and `HPKE.Sender`/`HPKE.Recipient` implement its base mode over P-256 ([§7.4](#74-hpke-rfc-9180-base-mode)).

A public key is only useful if you know whose it is. A **certificate** binds a public key to a name and is signed by an
issuer whose own key you trust, or whose certificate is signed by one you trust, up to a root. `X509Certificate` parses
certificates and `isSigned(by:)` checks one signature in such a chain ([§7.5](#75-der-pem-and-x509)).
<!-- src: Bytes/Sources/BytesCrypto/NISTCurves.swift (P256.PrivateKey.sharedSecret(with:) -> InlineArray<32, UInt8>; P384's -> InlineArray<48, UInt8>); HPKE.swift header ("HPKE (RFC 9180), base mode: DHKEM(P-256, HKDF-SHA256)…"); X509Certificate.swift isSigned(by:) -->

### 1.6 Where each primitive sits, and what is not here

The primitives stack: ciphers under AEADs, hashes under HMAC under the KDFs, curves under signatures and agreement, and
the protocols on top.

```mermaid
flowchart TD
  AES["AES, ChaCha20"] --> AEAD["AESGCM, ChaCha20Poly1305"]
  AEAD --> TLS["TLS 1.3 record layer"]
  AEAD --> HPKE["HPKE"]
  SHA["SHA1 … SHA512"] --> HMAC["HMAC"]
  HMAC --> KDF["HKDF, PBKDF2"]
  KDF --> SCRYPT["Scrypt"]
  KDF --> TLS
  KDF --> HPKE
  EC["P256, P384"] --> ECDSA["ECDSA"]
  EC --> ECDH["ECDH"]
  ECDH --> HPKE
  RSA["RSA verification"] --> X509["X509Certificate.isSigned(by:)"]
  ECDSA --> X509
```

What BytesCrypto does not implement, so that you do not look for it:

- **AES decryption.** `AES` has `encrypt` only: counter mode and GCM never run the inverse cipher.
- **RSA signing and RSA encryption.** RSA is public-key operations only (`RSA.swift`: "signing and encryption aren't
  implemented").
- **SHA-3, X25519, HPKE over X25519, and Ed25519.** Planned: `Writeups/Codecs-Crypto-Plan-2026-11-28.md`, decision 10 and
  step 4 of its "Order". The sources hold only the Ed25519 object identifier (`ASN1ObjectIdentifier.ed25519`) and a
  mention of X25519 in a `TLS.swift` doc comment.
- **X.509 path validation.** `isSigned(by:)` checks one link; building and validating a chain under a policy
  (`X509Validator`) is planned (the same plan, decision 9 and step 5).
- **TLS handshake messages.** `TLS.swift` provides the key schedule, traffic keys, and the record layer; the application
  builds and parses the handshake and feeds the key schedule its shared secret and transcript.
- **AES-CBC.** Native7z decrypts 7-Zip's AES-256-CBC with its own C target, a proposal for BytesCrypto.
- **Argon2.**
<!-- src: Bytes/Sources/BytesCrypto/AES.swift header ("Only encryption: counter mode and GCM never run the inverse cipher"); RSA.swift doc comment lines 30–32; ASN1DER.swift ASN1ObjectIdentifier.ed25519; TLS.swift lines 3–9 and the sharedSecret doc comment ("32 bytes for X25519"); Writeups/Codecs-Crypto-Plan-2026-11-28.md "Decisions" 9 and 10 and "Order" steps 4 and 5; PACKAGES.md Native7z row ("7zAES (AES-256-CBC with hardware AES through its CNative7z C target: a proposal for BytesCrypto)"); no SHA-3, Keccak, X25519 implementation, validator, CBC, or Argon2 in Bytes/Sources/BytesCrypto (rg, 2026-11-28) -->

Each API is documented with examples, and the code it replaces, in
[CRYPTO-OPTIMIZATION §2](CRYPTO-OPTIMIZATION.md#2-the-apis-one-primitive-at-a-time).

## 2. Arithmetic: groups, fields, limbs, and Montgomery

RSA, the elliptic curves, ECDSA's scalars, and Poly1305 all compute with integers far wider than a register, modulo a
large number. This section builds that arithmetic from the definitions: residues and inverses, the two algebraic
structures every later section names (groups and fields), numbers as arrays of 64-bit limbs, and Montgomery's way of
reducing without dividing. Each idea comes with a small example you can check by hand.

### 2.1 Modular arithmetic, groups, and fields

Two integers are **congruent** modulo n, written a ≡ b (mod n), when n divides a − b. Arithmetic modulo n works on the
**residues** 0, 1, …, n − 1: add or multiply as usual, then take the remainder. A **modular inverse** of a is a number
a⁻¹ with a · a⁻¹ ≡ 1 (mod n). It exists exactly when gcd(a, n) = 1. Modulo 17: 5 · 7 = 35 = 2 · 17 + 1, so 5⁻¹ ≡ 7
(mod 17).

**Groups.** A **group** is a set with one operation that is associative, has an identity element, and gives every
element an inverse. The nonzero residues modulo a prime p form a group under multiplication (identity 1). Modulo 17,
the powers of 3 run through all sixteen nonzero residues before returning to 1:

| k | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 | 11 | 12 | 13 | 14 | 15 | 16 |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 3ᵏ mod 17 | 3 | 9 | 10 | 13 | 5 | 15 | 11 | 16 | 14 | 8 | 7 | 4 | 12 | 2 | 6 | 1 |
<!-- src: probes/cf-a/check-model.mjs, "3^k mod 17" line (node) -->

A group whose elements are all powers of one element is **cyclic**, and that element is a **generator**. The **order**
of an element is the smallest k > 0 with gᵏ = 1 (here 16 for 3; 16 = 3⁸ has order 2), and the order of a group is its
number of elements. The powers of any element form a **subgroup**, whose order divides the group's. Given g and
y = gᵏ, finding k is the **discrete logarithm** problem. In the table it is a lookup (3ᵏ ≡ 13 gives k = 4); in a group
of 2²⁵⁶ elements chosen well, no known method is fast. Elliptic-curve cryptography ([§6.1](#61-the-group-law)) uses
the points of a curve as such a group, and these four words, order, subgroup, generator, discrete logarithm, are the
ones it needs.

**Fields.** A **field** has two operations, addition and multiplication, each with an identity and inverses (except
that 0 has no multiplicative inverse), linked by the distributive law. The integers modulo a prime p are a field,
written **GF(p)**: every nonzero residue is invertible because gcd(a, p) = 1. The curves' coordinates live in GF(p) for
a 256- or 384-bit p. [§3.2](#32-gf2-another-field-behind-subbytes-and-mixcolumns) builds a field of 256 elements that
is not the integers mod anything (AES's), and [§4.2](#42-gf2-and-ghash) one of 2¹²⁸ elements (GCM's).

**Inverses by Euclid.** The **extended Euclidean algorithm** divides repeatedly, as Euclid's algorithm for the gcd
does, and tracks how each remainder is a multiple of a modulo n. For 38 modulo 97, each row's remainder r satisfies
r ≡ s · 38 (mod 97):

| division | remainder r | s, with r ≡ s · 38 (mod 97) |
|---|---|---|
| (start) | 97 | 0 |
| (start) | 38 | 1 |
| 97 = 2 · 38 + 21 | 21 | 0 − 2 · 1 = −2 |
| 38 = 1 · 21 + 17 | 17 | 1 − 1 · (−2) = 3 |
| 21 = 1 · 17 + 4 | 4 | −2 − 1 · 3 = −5 |
| 17 = 4 · 4 + 1 | 1 | 3 − 4 · (−5) = 23 |
<!-- src: probes/cf-a/check-model.mjs, "ext Euclid 97, 38" line (node) -->

The remainder reached 1 with s = 23, so 38⁻¹ ≡ 23 (mod 97). Check: 38 · 23 = 874 = 9 · 97 + 1.

**Inverses by Fermat.** For a prime p and a not divisible by p, Fermat's little theorem says aᵖ⁻¹ ≡ 1 (mod p), so
**aᵖ⁻² is a⁻¹**. Modulo 17, 5⁻¹ ≡ 5¹⁵, computed by **square-and-multiply**: read the exponent's bits from the top,
square for each bit after the first, and multiply by a when the bit is 1. 15 is `1111` in binary:

```text
start with 5                      (the top bit)
bit 1:  5² = 25 ≡ 8,   × 5 = 40 ≡ 6
bit 1:  6² = 36 ≡ 2,   × 5 = 10
bit 1: 10² = 100 ≡ 15, × 5 = 75 ≡ 7        5¹⁵ ≡ 7 ≡ 5⁻¹ (mod 17), as found above
```

The two methods differ in a way that matters for secrets. Euclid's sequence of steps depends on the value being
inverted: how many divisions, how big each quotient. Fermat's is fixed by the exponent p − 2, which is public, so every
input takes the same operations. BytesCrypto inverts secrets by Fermat (`Residue.inverted`, a 4-bit window over the
exponent; P-256's field by a fixed addition chain of 255 squarings and 12 products, `P256Field.inverted`, where the window
would take 252 squarings and 46 products on p − 2: 31 fewer operations, 267 against 298,
[§6.5](#65-field-inversion-and-square-roots)) and public values by a binary form of Euclid
(`invertedVariableTime`, used for the s of an ECDSA signature being verified), which is faster and branches on the
value's bits.
<!-- src: window counts: P256Field.power skips zero nibbles; p − 2 has 33 nonzero nibbles: 252 squarings, 14 + 32 = 46 products (reviews/rv-1.md finding 3, its probe; FIX-BRIEF settled fact 7) -->
<!-- src: Bytes/Sources/BytesCrypto/ECField.swift Residue.inverted (power(M.inversionExponent): "A fixed 4-bit window") and invertedVariableTime ("Variable-time, its branches following the value's bits: for public values only (ECDSA verification's s)"); P256Field.swift P256Field.inverted ("255 squarings and 12 products … Constant time") -->

Square-and-multiply is also how RSA verification raises a signature to the public exponent. The usual exponent e =
65537 = 2¹⁶ + 1 is a 1 followed by fifteen 0s and a 1: sixteen squarings and one multiplication (`RSAModulus.power`, which
may branch on e's bits because e is public).
<!-- src: Bytes/Sources/BytesCrypto/RSA.swift RSAModulus.power (left to right from bit 62 − leadingZeroBitCount, a square per bit, a multiply where the bit is 1); probes/cf-a/check-model.mjs "65537: 16 squarings, 1 multiplication"; CryptoComparison/RESULTS.md "2026-11-28: phase 4, RSA" ("e = 65537 is 16 squarings and one multiplication") -->

### 2.2 Big integers as limbs

A 256-bit number does not fit a register, so it is stored as an array of 64-bit **limbs**, least significant first: x =
x₀ + x₁·2⁶⁴ + x₂·2¹²⁸ + x₃·2¹⁹². The limb size is the **radix**, 2⁶⁴ here. BytesCrypto uses four limbs for P-256 (the
field `P256Field` stores four as properties; the scalars modulo the group order are `Residue<4, P256OrderModulus>`) and
six for P-384 (`Residue<6, …>`). The moduli's constants are written as six limbs for both curves, a 4-limb modulus using
the first four with zeros above (`MontgomeryModulus` in `ECField.swift`, the moduli in `ECCurve.swift`). RSA uses 16 to
64 limbs, 1024 to 4096 bits.
<!-- src: Bytes/Sources/BytesCrypto/P256Field.swift (var w0, w1, w2, w3); ECCurve.swift (P256Curve Scalar = Residue<4, P256OrderModulus>, P384 Residue<6, P384OrderModulus>; P256FieldModulus.modulus [p0, p1, 0, p3, 0, 0]); ECField.swift MontgomeryModulus ("six of them, of which a 4-limb modulus uses the first four"); RSA.swift header ("specialized for 16, 24, 32, 48, and 64 limbs (1024 to 4096 bits") -->

Adding limbs needs a **carry**: the sum of two 64-bit limbs and a carry in can be 65 bits, and the 65th bit goes into the
next limb's sum. ARM64 has instructions for exactly this: `adds` adds and sets the carry flag, `adcs` adds two registers
and the carry flag and sets the flag again. Subtraction is the mirror, with a **borrow** (`subs`, `sbcs`). Multiplying
two limbs gives a 128-bit product in two instructions: `mul` for the low 64 bits and `umulh` for the high 64.

Multiplying two n-limb numbers by schoolbook makes n² **partial products** aⱼ·bᵢ, each two limbs wide; product aⱼ·bᵢ
belongs at limb position i + j (its low limb) and i + j + 1 (its high limb). There are two orders in which to add them
up.

- **Operand scanning** goes row by row: for each bᵢ, form the whole row a·bᵢ, then add it to the running sum at offset i.
  Each row has two carry chains: one combining its products' high and low limbs into the row, one adding the row to the
  sum. `P256Field.row` is written that way ("each summed in one chain and added at its offset in another"), and
  `ECField.montgomeryRow` interleaves a row of the product with a row of the reduction (CIOS, "coarsely integrated
  operand scanning").
- **Product scanning** goes column by column: for result limb k, add every aⱼ·bₖ₋ⱼ into a three-limb accumulator, emit
  the accumulator's low limb as result limb k, shift the accumulator down a limb, and go on. One carry chain runs through
  the accumulator. `RSAModulus.multiply` works this way.
<!-- src: Bytes/Sources/BytesCrypto/P256Field.swift `*` (until 2026-12-12 `swiftProduct`) ("Rows 1–3, each summed in one chain and added at its offset in another") and row; ECField.swift montgomeryRow ("One CIOS row"); RSA.swift RSAModulus.multiply ("by product scanning … one column of the product a·b + q·n at a time") -->

With 8-bit limbs the whole computation fits on a page. a = `0xffeedd` and b = `0xccbbaa` have limbs a₀ = `dd`,
a₁ = `ee`, a₂ = `ff` and b₀ = `aa`, b₁ = `bb`, b₂ = `cc`. Product scanning:

<!-- viz: cf-limbs -->
| column k | products added | accumulator after | result limb rₖ | carried on |
|---|---|---|---|---|
| 0 | a₀b₀ = `92c2` | `92c2` | `c2` | `92` |
| 1 | a₀b₁ = `a16f`, a₁b₀ = `9e0c` | `1400d` | `0d` | `140` |
| 2 | a₀b₂ = `b01c`, a₁b₁ = `adda`, a₂b₀ = `a956` | `2088c` | `8c` | `208` |
| 3 | a₁b₂ = `bda8`, a₂b₁ = `ba45` | `179f5` | `f5` | `179` |
| 4 | a₂b₂ = `cb34` | `ccad` | `ad` | `cc` |
| 5 | | | `cc` | |

a · b = `0xccadf58c0dc2`. The same products by operand scanning, a row at a time:

| row i | the row a · bᵢ | the sum so far (the row added at limb i) |
|---|---|---|
| 0 | `a9f49ec2` | `a9f49ec2` |
| 1 | `baf37b6f` | `bb9d700dc2` |
| 2 | `cbf2581c` | `ccadf58c0dc2` |

Column k of a 3 × 3 product has min(k + 1, 5 − k) products, each added after the previous one: the column's carry chain
has that many links. Row i's two chains have three and four links. (The figure does a 4 × 4 product, with 8-bit or
64-bit limbs you type.)
<!-- /viz -->
<!-- src: probes/cf-a/check-model.mjs, "3-limb" lines (node; the same model the figure runs, checked against BigInt multiplication on 400 random 4-limb pairs) -->

The order matters to the machine. In product scanning each product costs `mul`, `umulh`, and `adds`, `adcs`, `cinc` into
the accumulator: five instructions. BytesCrypto's RSA code started with CIOS, whose inner loop was 20 instructions for
two products in two separate carry chains; product scanning took a 2048-bit verification from 385 K to 366 K
instructions (M3 Ultra).
<!-- src: Bytes/Benchmarks/RESULTS-rsa.md "Optimization log" (M3 Ultra): rows v1 (385 K instr. 2048) and v2 (366 K), and the "v1 → v2, product scanning" bullet ("CIOS's inner loop (two products per column of a row) was 20 instructions: two separate carry chains …; product scanning … mul, umulh, adds, adcs, cinc per product") -->

The carry chain is also a dependency chain ([FOUNDATIONS §1.2](FOUNDATIONS.md#12-latency-throughput-and-dependency-chains)):
each `adcs` reads the flag the previous one wrote, so a column of 16 products is a chain of 16 links, and no amount of
issue width runs it faster than one link at a time. If `adcs` takes one cycle, as the scalar `add` does in the
repository's clock calibration, a 16-link chain takes at least 16 cycles; `adcs` itself was not measured there.
`RSAModulus.Column` therefore keeps two accumulators, t and u, adds alternate products to each, and merges them once per
column: two chains of half the length. That took 3–5% fewer cycles at 2048 bits and 8–10% at 4096, for 2–3% more
instructions (M3 Ultra). [§8.6](#86-integer-multiply-carries-and-flags) shows the instructions and what the compiler
does with interleaved chains.
<!-- src: Bytes/Benchmarks/RESULTS.md "What the cores can do: instruction and memory measurements (one P core)" (M1 Max): "Cycles come from the clock measured in the same run with a dependent chain of scalar adds (1 cycle each)"; table lists no adcs row; Bytes/Benchmarks/RESULTS-rsa.md (M3 Ultra) "v6 → v8, two carry chains" bullet ("took 3–5% fewer cycles at 2048 bits and 8–10% at 4096 …, for 2–3% more instructions"); RSA.swift RSAModulus.Column doc comment -->

Subtraction works the same way with borrows, and modular arithmetic adds one more step: after an addition the sum may
exceed the modulus, and after a Montgomery product the result may be up to twice it, so each operation ends by
subtracting the modulus once if the result is too big. Whether "too big" holds depends on the value, and a branch on it
would tell a timing attacker something about a secret. BytesCrypto computes both candidates and picks one with a mask
([§2.4](#24-constant-time-arithmetic-in-one-paragraph-forward-to-9)).

### 2.3 Montgomery form

Reducing a product modulo n is the expensive part of modular multiplication. The product of two 256-bit residues has up
to 512 bits, and taking it modulo a 256-bit n is a long division, which CPUs do slowly or, for 512-by-256 bits, not at
all. Montgomery ("Modular multiplication without trial division", Mathematics of Computation, 1985) moved the problem:
divide by a power of two instead, which is a shift.

**Montgomery form.** Choose R, a power of two with **R > n and gcd(R, n) = 1**; for R = 2ʲ the second condition means n
is odd, which every modulus here is (primes and RSA moduli). BytesCrypto takes R = 2⁶⁴ᵏ for a modulus of k limbs: 2²⁵⁶
for P-256, 2³⁸⁴ for P-384. Instead of a, hold ā = a·R mod n, a's **Montgomery form**. The reduction **REDC** takes a t < n·R and
returns t·R⁻¹ mod n:

```text
n′ = −n⁻¹ mod R                                     (computed once per modulus)
m  = (t mod R) · n′ mod R                           (t's low k limbs times n′, low k limbs kept)
u  = (t + m·n) / R                                  (exact: see below; a shift by k limbs)
REDC(t) = u − n if u ≥ n, else u
```

Why it works, in four lines:

```text
t + m·n ≡ t + t·n′·n ≡ t − t ≡ 0          (mod R)   so R divides t + m·n, and u is an integer
u·R = t + m·n ≡ t                          (mod n)   so u ≡ t·R⁻¹ (mod n)
t < n·R and m < R                                    so u < (n·R + R·n)/R = 2n
one subtraction of n, at most, leaves u in [0, n)
```

So REDC(ā·b̄) = a·R · b·R · R⁻¹ = (a·b)·R mod n: the product of two numbers in Montgomery form is in Montgomery form,
and no division by n happened. With n = 97 and R = 128 (n′ = 95, since 97 · 95 = 9215 ≡ −1 mod 128), the product
of 50 and 70:

<!-- viz: cf-montgomery -->
| step | a = 50, b = 70 | a = 2, b = 2 |
|---|---|---|
| ā = a·R mod n, b̄ = b·R mod n | 95, 36 | 62, 62 |
| t = ā·b̄ | 3420 | 3844 |
| m = (t mod 128) · 95 mod 128 | (92 · 95) mod 128 = 36 | (4 · 95) mod 128 = 124 |
| t + m·n | 3420 + 36 · 97 = 6912 = 54 · 128 | 3844 + 124 · 97 = 15872 = 124 · 128 |
| u = (t + m·n)/R | 54 | 124 |
| u ≥ n? | no: REDC = 54 | yes: REDC = 124 − 97 = 27 |
| check: (a·b)·R mod n | 3500 · 128 mod 97 = 54 | 4 · 128 mod 97 = 27 |
| out of Montgomery form: REDC(result) | 8 = 3500 mod 97 | 4 |

n′ by Newton's iteration, for n = 97 and R = 2⁷: x₀ = 97 (right in at least 3 bits), x₁ = 33 (at least 6; here already
all 7), x₂ = 33: 97⁻¹ ≡ 33, n′ = 128 − 33 = 95.
<!-- /viz -->
<!-- src: probes/cf-a/check-model.mjs "REDC worked" and "Newton for 97 mod 128" lines; probes/cf-a/redc-subtract.mjs (the smallest a = b = 2 whose REDC subtracts); the figure runs the same model, checked on 300 random odd moduli -->

**n′ by Newton's iteration.** −n⁻¹ mod 2⁶⁴ needs no Euclid. For odd n, n² ≡ 1 (mod 8), so x₀ = n is n's inverse modulo
2³. The step x ← x·(2 − n·x) doubles the number of correct low bits: if n·x = 1 + e with e ≡ 0 (mod 2ʲ), the new
product is (1 + e)(1 − e) = 1 − e², which is ≡ 1 (mod 2²ʲ). From 3 bits, five steps give 96 ≥ 64.
`RSALimbs.negativeInverse` is exactly that loop:

```swift
// Bytes/Sources/BytesCrypto/RSA.swift
/// −n₀⁻¹ mod 2⁶⁴ for odd n₀, by Newton's iteration: n₀ is its own inverse mod 8, and each step doubles the bits.
package static func negativeInverse(_ n0: UInt64) -> UInt64 {
    var inverse = n0
    for _ in 0..<5 {
        inverse = inverse &* (2 &- n0 &* inverse)
    }
    return 0 &- inverse
}
```

Only n's lowest limb matters, because REDC with 64-bit limbs runs one limb at a time: each step chooses m for one limb,
using n′ mod 2⁶⁴, and shifts that limb out. That is the structure of `ECField.montgomeryRow`: add one row a·bᵢ, set
m = t₀ · n′ mod 2⁶⁴, add m·n (which makes t₀ zero), drop the zero limb.

**P-256's prime makes m free.** P-256's field prime is p = 2²⁵⁶ − 2²²⁴ + 2¹⁹² + 2⁹⁶ − 1, limbs (least significant first)
`FFFFFFFFFFFFFFFF`, `00000000FFFFFFFF`, `0`, `FFFFFFFF00000001`. Its lowest limb is 2⁶⁴ − 1 ≡ −1, so −p⁻¹ mod 2⁶⁴ = 1
(`P256FieldModulus.negativeInverse`) and m is the limb itself. The other limbs are just as kind:

```text
p₀ = 2⁶⁴ − 1,  p₁ = 2³² − 1,  p₂ = 0,  p₃ = 2⁶⁴ − 2³² + 1;   m = t₀
limb 0:  t₀ + m·p₀ = m + m·(2⁶⁴ − 1) = m·2⁶⁴       limb 0 becomes 0, m carries into limb 1
limb 1:  m (that carry) + m·p₁ = m·2³²             m ≪ 32 into limb 1, m ≫ 32 into limb 2: two shifts
limb 2:  m·p₂ = 0                                   nothing
limb 3:  m·p₃                                       one 64 × 64 → 128-bit product into limbs 3 and 4
```

In the source, each of the four reduction rounds is therefore two shifts and one full-width multiplication, added in one
carry chain, with no subtraction (the compiled C product strength-reduces the low half of m·p₃ to a shift and a
subtraction, keeping `umulh` for the high half):

```swift
// Bytes/Sources/BytesCrypto/P256Field.swift, P256Field.reductionRound (its comment about a slower variant omitted)
@inline(__always)
static func reductionRound(_ m: UInt64, _ s1: inout UInt64, _ s2: inout UInt64, _ s3: inout UInt64, _ s4: inout UInt64) -> UInt64 {
    let (high, low) = m.multipliedFullWidth(by: p3)
    var c: UInt64 = 0
    s1 = adc(s1, m &<< 32, &c)
    s2 = adc(s2, m &>> 32, &c)
    s3 = adc(s3, low, &c)
    s4 = adc(s4, high, &c)
    return c
}
```

Until 2026-12-12 the optimized build ran the same algorithm in C (`bytes_p256_multiply` in `CBytesCrypto.h`), whose
carry builtins compiled to shorter chains than Swift's `UInt128` carries; every build now runs the Swift, its carries
written as the same LLVM intrinsics through `Builtin` (`addWithCarry`, `subtractWithBorrow`), which compiles to the C's
instructions. [CRYPTO-OPTIMIZATION §3.8](CRYPTO-OPTIMIZATION.md#38-p-256-a-field-in-c-a-comb-masked-selection-signed-windows)
measures both. P-384's prime has −p⁻¹ mod 2⁶⁴ = `0x0000_0001_0000_0001` (its low limb is 2³² − 1, and
(2³² − 1)(2³² + 1) = 2⁶⁴ − 1 ≡ −1), so its m costs one multiplication.
<!-- src: listings/p256-multiply-c.txt (the release object of BytesCrypto, Xcode 27.3, Swift 6.4.4): `sub x16, x15, x15, lsl #32` (m − m·2³², the low half of m·p₃) and `umulh x15, x15, x12` -->
<!-- src: Bytes/Sources/BytesCrypto/P256Field.swift header and reductionRound; ECCurve.swift P256FieldModulus (modulus limbs, negativeInverse 1) and P384FieldModulus (negativeInverse 0x0000_0001_0000_0001); probes/cf-a/check-model.mjs (Newton on each low limb gives 1, 0x100000001, and P256OrderModulus's 0xCCD1_C8AA_EE00_BC4F) -->

**Entering and leaving.** A value enters Montgomery form by a Montgomery product with R² mod n, a constant per modulus:
REDC(a · R²) = a·R. The curves keep R² mod p as a constant (`MontgomeryModulus.rSquared`). RSA, which meets a new
modulus with every key, instead computes a·R mod n by long division, a·2⁶⁴ mod n one limb at a time, each quotient digit
estimated by Möller and Granlund's division by a precomputed reciprocal ("Improved division by invariant integers",
IEEE Transactions on Computers, 2011, algorithm 4), because a per-key R² costs about a third of a verification
([§7.3](#73-rsa-in-montgomery-form-and-entering-it-by-division)). Leaving is REDC alone, a product with 1: REDC(a·R) = a
(`RSAModulus.reduce`; `Residue.canonical` multiplies by 1).
<!-- src: Bytes/Sources/BytesCrypto/ECField.swift MontgomeryModulus.rSquared ("multiplying by it (Montgomery's way) takes a value into Montgomery form"), Residue.init?(canonicalWords:), Residue.canonical; RSA.swift RSAModulus.toMontgomery doc comment ("by long division, x·2⁶⁴ mod n limbs times, instead of a Montgomery product with R² mod n (which a key would have to compute when made, about a third of a verification …)"; Möller and Granlund algorithm 4; Knuth's D3) and RSAModulus.reduce -->

Montgomery form runs through every public-key primitive in BytesCrypto:

| Where | Modulus | Limbs | Type |
|---|---|---|---|
| P-256 field (coordinates) | p | 4 | `P256Field` (C product in the optimized build) |
| P-384 field | p | 6 | `Residue<6, P384FieldModulus>` |
| ECDSA scalars: s = k⁻¹(e + r·d) mod n | the group order n | 4 or 6 | `Residue<4, P256OrderModulus>`, `Residue<6, P384OrderModulus>` |
| RSA verification: sᵉ mod n | the key's modulus | 16, 24, 32, 48, or 64 | `RSAModulus<limbs>` |
<!-- src: Bytes/Sources/BytesCrypto/P256Field.swift; ECCurve.swift (Scalar typealiases); RSA.swift header -->

Poly1305 is the exception: its modulus 2¹³⁰ − 5 is so close to a power of two that reducing directly is cheaper
([§4.5](#45-poly1305-the-field-2--5)).

### 2.4 Constant-time arithmetic, in one paragraph (forward to §9)

Every operation on a secret in this arithmetic takes the same instructions for any value. Carries and borrows are
arithmetic, never tests. Where a result must be chosen (subtract the modulus or not; take a table entry or not), the
code makes a **mask**, a word of all ones or all zeros, from the condition without a branch, and selects with it:
`select(a, b, mask)` = (a & ~mask) | (b & mask). `zeroMask` makes the mask for "is this zero":

```swift
// Bytes/Sources/BytesCrypto/ECField.swift
/// All ones if `value` is zero, else zero, without a branch.
@inline(__always)
func zeroMask(_ value: UInt64) -> UInt64 {
    // `value | −value` has its top bit set exactly when value ≠ 0.
    ((value | (0 &- value)) &>> 63) &- 1
}
```

`Residue.select` (P-384, and every scalar) and `P256Field.select` (P-256's field) apply a mask limb by limb, and the
compiler emits `csel` or bitwise selects. Exponentiations may branch on the exponent's bits when the exponent is public
(p − 2 for inversion, e for RSA). [§9](#9-constant-time) covers what else can leak and how the repository checks it.
<!-- src: Bytes/Sources/BytesCrypto/ECField.swift header ("Carries and borrows are arithmetic, and the conditional subtraction after each operation picks its result with masks, not branches. The exponentiations … branch only on bits of their exponent, a public constant"), zeroMask, Residue.select, subtractModulusIfAbove; P256Field.swift select and reduceOnce -->

## 3. Block ciphers: AES and counter mode

AES is the block cipher under AES-GCM, WinZip's encryption, and Apple Encrypted Archives. This section builds it from
its field, runs FIPS 197's own example through it round by round, and then turns it into a stream cipher with counter
mode in the three layouts BytesCrypto supports.

### 3.1 The structure of AES

AES ([FIPS 197](https://nvlpubs.nist.gov/nistpubs/FIPS/NIST.FIPS.197.pdf), Advanced Encryption Standard, 2001; this
document cites the 2001 edition's section numbers) encrypts 128-bit blocks under keys of 128, 192, or 256 bits. The
block is held as the **state**, a 4 × 4 grid of bytes filled column by column: byte i of the block is at row i mod 4,
column i div 4. The cipher is a number of **rounds**, 10, 12, or 14 for 16-, 24-, or 32-byte keys (`rounds = wordCount +
6`, with 4, 6, or 8 key words), each mixing in its own **round key** derived from the key by **key expansion**.

One round is four steps, in FIPS 197 §5.1's order:

```mermaid
flowchart LR
  S["state"] --> SB["SubBytes: each byte through the S-box"]
  SB --> SR["ShiftRows: row r rotates left by r"]
  SR --> MC["MixColumns: each column times a fixed matrix"]
  MC --> AK["AddRoundKey: XOR the round key"]
  AK --> N["next round"]
```

Before the first round the state is XORed with round key 0, and the last round omits MixColumns. Each step has a job.
**SubBytes** is the only nonlinear step: without it AES would be a linear map over GF(2), solvable from a few
plaintext–ciphertext pairs. **ShiftRows** and **MixColumns** spread each byte's influence: after two rounds every output
byte depends on every input byte. **AddRoundKey** is the only step that involves the key. The inverse cipher runs the
inverse steps in reverse; BytesCrypto does not implement it, because counter mode and GCM only ever encrypt.
<!-- src: Bytes/Sources/BytesCrypto/AES.swift AES.init(key:) (rounds = wordCount &+ 6), header ("Only encryption"), encryptPortably (the steps in FIPS 197's order, no MixColumns in the last round) -->

### 3.2 GF(2⁸): another field, behind SubBytes and MixColumns

SubBytes and MixColumns are arithmetic in a field of 256 elements, one per byte value. It is not the integers modulo 256
(256 is not prime, and 2 has no inverse modulo 256). Its elements are polynomials.

Read a byte's bits as the coefficients of a polynomial of degree below 8 over **GF(2)**, the field of two elements where
1 + 1 = 0. Bit k is the coefficient of xᵏ: `0x57` = `0101 0111` is x⁶ + x⁴ + x² + x + 1. **Addition** adds coefficients
modulo 2, which is XOR. **Multiplication** multiplies the polynomials and takes the remainder modulo the **irreducible
polynomial** x⁸ + x⁴ + x³ + x + 1 (`0x11B`), which cannot be factored and plays the role a prime plays for GF(p). The
result is the field **GF(2⁸)**.

Multiplying by x is a shift left by one bit. If bit 7 was set, the result has an x⁸ term, and x⁸ ≡ x⁴ + x³ + x + 1, so XOR
`0x1B` (the low eight bits of `0x11B`). FIPS 197 calls this **xtime**; BytesCrypto's `AES.double` computes it without a
branch, the top bit turned into a mask:

```swift
// Bytes/Sources/BytesCrypto/AES.swift
/// `x × 2` in AES's field, GF(2⁸) modulo x⁸ + x⁴ + x³ + x + 1.
@inline(__always)
static func double(_ x: UInt8) -> UInt8 {
    (x &<< 1) ^ (0x1B & (0 &- (x &>> 7)))
}
```

A general product is shift-and-XOR: multiply by x repeatedly and XOR in the copies that the other factor's bits select.
FIPS 197 §4.2.1's example is `0x57` · `0x13`:

<!-- viz: cf-gf256 -->
```text
{57} · {02} = xtime({57}) = {ae}
{57} · {04} = xtime({ae}) = {47}          bit 7 of {ae} was set: {5c} ⊕ {1b}
{57} · {08} = xtime({47}) = {8e}
{57} · {10} = xtime({8e}) = {07}          bit 7 set: {1c} ⊕ {1b}
{13} = {01} ⊕ {02} ⊕ {10}, so {57} · {13} = {57} ⊕ {ae} ⊕ {07} = {fe}

the inverse of {53} as x²⁵⁴ (AES.substitute's chain):
x² = b5, x³ = c3, x⁶ = 34, x¹² = 67, x¹⁵ = 4a, x³⁰ = ef, x⁶⁰ = 08, x¹²⁰ = 40, x¹²⁶ = af, x¹²⁷ = 8c, x²⁵⁴ = ca

S({53}): b = {ca};  b ⊕ rotl(b, 1) ⊕ rotl(b, 2) ⊕ rotl(b, 3) ⊕ rotl(b, 4) ⊕ {63}
       = ca ⊕ 95 ⊕ 2b ⊕ 56 ⊕ ac ⊕ 63 = {ed}
```
<!-- /viz -->
<!-- src: FIPS 197 (2001) §4.2.1 ("{57} • {13} = {fe}") and §5.1.1 (S({53}) = {ed}); {53}⁻¹ = {ca} and the chain from probes/cf-a/check-model.mjs (node), which also checks every nonzero byte's inverse and the S-box's first row against FIPS 197 Fig. 7 -->

**The S-box.** SubBytes replaces each byte b by S(b): first its multiplicative inverse in GF(2⁸) (0 maps to 0), then an
affine map over GF(2): b ⊕ rotl(b, 1) ⊕ rotl(b, 2) ⊕ rotl(b, 3) ⊕ rotl(b, 4) ⊕ `0x63` (FIPS 197 §5.1.1). The nonzero bytes
form a multiplicative group of order 255, so b²⁵⁵ = 1 and b²⁵⁴ = b⁻¹, which is also 0 for b = 0. `AES.substitute`
computes x²⁵⁴ on sixteen bytes at once with eleven field multiplications, then the affine map:

```swift
// Bytes/Sources/BytesCrypto/AES.swift
/// SubBytes on all lanes: the inverse (x²⁵⁴, which maps 0 to 0) then the affine map, by arithmetic alone.
static func substitute(_ x: SIMD16<UInt8>) -> SIMD16<UInt8> {
    let x2 = multiply(x, x)
    let x3 = multiply(x2, x)
    let x6 = multiply(x3, x3)
    let x12 = multiply(x6, x6)
    let x15 = multiply(x12, x3)
    let x30 = multiply(x15, x15)
    let x60 = multiply(x30, x30)
    let x120 = multiply(x60, x60)
    let x126 = multiply(x120, x6)
    let x127 = multiply(x126, x)
    let inverse = multiply(x127, x127) // x²⁵⁴
    // The affine map: b ⊕ rotl(b, 1) ⊕ rotl(b, 2) ⊕ rotl(b, 3) ⊕ rotl(b, 4) ⊕ 0x63.
    @inline(__always) func rotl(_ v: SIMD16<UInt8>, _ n: UInt8) -> SIMD16<UInt8> { (v &<< n) | (v &>> (8 &- n)) }
    return inverse ^ rotl(inverse, 1) ^ rotl(inverse, 2) ^ rotl(inverse, 3) ^ rotl(inverse, 4) ^ 0x63
}
```

**MixColumns** treats each column as four field elements and multiplies by the circulant matrix with first row
{02 03 01 01}: each output byte is 2a ⊕ 3b ⊕ c ⊕ d, where a is the byte in that position and b, c, d the bytes one, two,
and three rows below it in the same column (wrapping). Since 3b = 2b ⊕ b, that is 2(a ⊕ b) ⊕ b ⊕ c ⊕ d: one doubling per
byte. `AES.mixColumns` writes exactly that, with the column neighbours as lane rotations r1, r2, r3:

```swift
// Bytes/Sources/BytesCrypto/AES.swift, AES.mixColumns (the rotations r1, r2, r3 built above it)
let sum = s ^ r1
return doubled(sum) ^ r1 ^ r2 ^ r3
```

**Why not a table.** The fast textbook AES looks up S(b), or whole rounds, in tables indexed by bytes of the state.
Those bytes depend on the key, and which cache lines a table lookup touches is visible to an attacker who shares the
CPU's cache or times the cipher: Bernstein recovered AES keys from a server's timing this way ("Cache-timing attacks on
AES", 2005, [PDF](https://cr.yp.to/antiforgery/cachetiming-20050414.pdf)). BytesCrypto has no AES tables. On Apple
silicon the `aese` instruction does SubBytes in hardware ([§8.2](#82-aes-aese-aesmc-and-why-twelve-blocks)). The
portable builds' cipher is **bitsliced** ([§8.7](#87-what-the-portable-builds-do-instead)), and the arithmetic S-box above
runs only in the portable builds' key schedule (`subWord`; with the instructions it is an `aese`, [§3.3](#33-aes-round-by-round-fips-197s-example)) and
in `encryptPortably`, a `package` reference the tests compare against.
[§9.2](#92-techniques) generalizes the rule.
<!-- src: Bytes/Sources/BytesCrypto/AES.swift header ("Elsewhere, and in Portable builds, the cipher is bitsliced (AESBitsliced …) … The arithmetic S-box below … runs only in the portable builds' key schedule and in encryptPortably, the tests' second reference; with the instructions the key schedule's SubWord is an `aese`"), subWord, encryptPortably (package) -->

### 3.3 AES round by round: FIPS 197's example

**Key expansion** (FIPS 197 §5.2) turns the key into 4·(rounds + 1) 32-bit words W[i], four per round key. The first
Nk words (4, 6, or 8) are the key itself. Each later word is W[i − Nk] ⊕ temp, where temp is W[i − 1], except at every
Nk-th word, where temp is W[i − 1] rotated by one byte (**RotWord**), each byte through the S-box (**SubWord**), and XORed
with a round constant **Rcon** in its first byte (1, 2, 4, 8, …, doubled in GF(2⁸) each time). AES-256 also applies
SubWord at i mod 8 = 4. `AES.init(key:)` follows the standard line for line, the words little-endian in memory order:

```swift
// Bytes/Sources/BytesCrypto/AES.swift, AES.init(key:)
for index in wordCount..<(4 &* (rounds &+ 1)) {
    var word = words[index &- 1]
    if index % wordCount == 0 {
        // RotWord, SubWord, then the round constant in the first byte.
        word = AES.subWord(word.rotatedRight(by: 8)) ^ roundConstant
        roundConstant = UInt32(AES.double(UInt8(truncatingIfNeeded: roundConstant)))
    } else if wordCount > 6 && index % wordCount == 4 {
        word = AES.subWord(word)
    }
    words[index] = words[index &- wordCount] ^ word
}
```

(With byte 0 in the low bits, FIPS 197's left rotation of the word's bytes is `rotatedRight(by: 8)`.) ARM has no key
expansion instruction, so this runs in Swift once per key. SubWord is the one step the hardware does: with the
instructions, `subWord` puts the word in all four columns of a register and runs `aese` with a zero round key (SubBytes on
every byte; ShiftRows moves bytes between columns, which are equal, so it changes nothing), about ten instructions a word
against about 600 for the arithmetic S-box, which the portable builds use.
<!-- src: Bytes/Sources/BytesCrypto/AES.swift subWord doc comment ("About ten instructions a word; the arithmetic S-box below took about 600") -->

FIPS 197 Appendix B encrypts the block `3243f6a8885a308d313198a2e0370734` under the key
`2b7e151628aed2a6abf7158809cf4f3c` (Appendix A.1 expands it: round key 1 is `a0fafe1788542cb123a339392a6c7605`). Here
is round 1, the state as the standard prints it, rows across:

<!-- viz: cf-aes-round -->
```text
start of round 1      after SubBytes        after ShiftRows
(input ⊕ round key 0)
19 a0 9a e9           d4 e0 b8 1e           d4 e0 b8 1e
3d f4 c6 f8           27 bf b4 41           bf b4 41 27
e3 e2 8d 48           11 98 5d 52           5d 52 11 98
be 2b 2a 08           ae f1 e5 30           30 ae f1 e5

after MixColumns      round key 1           after AddRoundKey (start of round 2)
04 e0 48 28           a0 88 23 2a           a4 68 6b 02
66 cb f8 06           fa 54 a3 6c           9c 9f 5b 6a
81 19 d3 26           fe 2c 39 76           7f 35 ea 50
e5 9a 7a 4c           17 b1 39 05           f2 2b 43 49
```

After ten rounds the output is `3925841d02dc09fbdc118597196a0b32`, Appendix B's.
<!-- /viz -->
<!-- src: FIPS 197 (2001) Appendix A.1 (round key 1 = w4…w7) and Appendix B (round-by-round states, output 3925841d…); every grid recomputed by probes/cf-a/check-model.mjs (node), whose AES also matches App. C.1 and node:crypto's AES-128/192/256 on 200 random blocks each -->

Click a byte in the figure to see where it came from: one byte for SubBytes, another position for ShiftRows, a whole
column for MixColumns. Two rounds after any change, every byte has moved.

**ARM's formulation.** The ARMv8 instructions group the steps differently. `aese` XORs a round key **first**, then does
SubBytes and ShiftRows; `aesmc` is MixColumns. So `aese` with round key r − 1 followed by `aesmc` is FIPS 197's
AddRoundKey of round r − 1 followed by round r's first three steps, and the cipher is nine such pairs (for AES-128), one
more `aese` for round 10 (which has no MixColumns), and a final XOR with round key 10. `AES.encrypt` is that sentence in
code:

```swift
// Bytes/Sources/BytesCrypto/AES.swift, AES.encrypt (the hardware path)
var state = block
for round in 0..<(rounds &- 1) {
    state = aesRound(state, roundKeys[round])   // aese then aesmc
}
return bytes_aese(state, roundKeys[rounds &- 1]) ^ roundKeys[rounds]
```

The figure's second tab steps through the same encryption in this order; the state after `aese` with round key 0 is the
state after round 1's ShiftRows above. [§8.2](#82-aes-aese-aesmc-and-why-twelve-blocks) covers the instructions'
latency, their fusion, and why twelve blocks are kept in flight.
<!-- src: Bytes/Sources/CBytesCrypto/include/CBytesCrypto.h bytes_aese (vaeseq_u8), bytes_aesmc (vaesmcq_u8); AES.swift `aesRound` (`bytes_aesmc(bytes_aese(…))`) and AES.encrypt (through `encryptBlocks`); probes/cf-a/check-model.mjs "aese(in, k0) = FIPS round 1 after ShiftRows" and "ARM order … gives App. B" -->

BytesCrypto's own known-answer test for AES is FIPS 197 Appendix C (one key of each size,
`Tests/BytesCryptoTests/PrimitiveTests.swift`).

### 3.4 Counter mode and its three layouts

[§1.2](#12-confidentiality-block-ciphers-stream-ciphers-modes) defined counter mode: encrypt counter blocks, XOR the
keystream with the data. SP 800-38A §6.5 leaves the counter blocks' format to the application; it requires only that no
counter block repeat under a key. Three formats BytesCrypto reads count in three different ways, and `AES.Counter`
supports each:

| Layout (`AES.Counter`) | Used by | Counting bytes | At the wrap |
|---|---|---|---|
| `littleEndian128`, `init(littleEndianFrom:)` | WinZip AES (starts at 1) | all 16, little-endian (byte 0 lowest) | a carry out of byte 7 reaches byte 8; the full 128 bits wrap |
| `bigEndian32`, `init(bigEndian32BitCounterIn:)` | GCM (from J₀ + 1) | the last 4, big-endian | the last 4 bytes wrap to zero; bytes 0–11 never change |
| `bigEndian64`, `init(bigEndian64BitCounterIn:)` | CommonCrypto's CTR mode (`kCCModeOptionCTR_BE`), so Apple Encrypted Archives | the last 8, big-endian | the last 8 bytes wrap to zero, no carry into bytes 0–7 |
<!-- src: Bytes/Sources/BytesCrypto/AES.swift AES.Counter.Layout doc comments and the three inits; LESSONS.md "CommonCrypto's CTR mode (kCCModeOptionCTR_BE) counts only the block's last 8 bytes" ("wrapping with no carry into the first 8 (checked from an IV at 2⁶⁴ − 1)") -->

The difference shows only at a wrap, which is why the repository checked CommonCrypto's behavior from an IV at 2⁶⁴ − 1:
its documentation does not say, and a 128-bit counter would have carried. Near each wrap:

<!-- viz: cf-ctr-layouts -->
| Layout | Counter block k | k + 1 | k + 2 |
|---|---|---|---|
| `bigEndian32` (nonce `cafebabefacedbaddecaf888`) | `cafebabefacedbaddecaf888fffffffe` | `…f888ffffffff` | `…f88800000000` |
| `bigEndian64` (first half `a0a1a2a3a4a5a6a7`) | `a0a1a2a3a4a5a6a7fffffffffffffffe` | `…a6a7ffffffffffffffff` | `…a6a70000000000000000` |
| `littleEndian128` (value 2⁶⁴ − 2) | `feffffffffffffff0000000000000000` | `ffffffffffffffff0000000000000000` | `00000000000000000100000000000000` |

Each block's keystream is AES of that block; the ciphertext is the data XORed with it. The figure animates this as a
data flow, one block a step: the counter block goes into AES under the key, the keystream block that comes out meets
sixteen bytes of plaintext at an XOR, and the ciphertext block lands in the output; the counter then advances in the
layout's way.
<!-- /viz -->
<!-- src: probes/cf-a/check-model.mjs "near the wrap" lines (node; the model's nextCounter mirrors AES.Counter.next() and its CTR matches SP 800-38A F.5.1's first two blocks); the nonce is GCM test case 3's -->

`Counter.next()` returns the current block and advances it in the layout's way:

```swift
// Bytes/Sources/BytesCrypto/AES.swift, AES.Counter.next()
let current = bitCast(block, to: SIMD16<UInt8>.self)
switch layout {
case .littleEndian128:
    let low = UInt64(littleEndian: block[0]) &+ 1
    block[0] = low.littleEndian
    if low == 0 { block[1] = (UInt64(littleEndian: block[1]) &+ 1).littleEndian }
case .bigEndian32:
    // The last four bytes: the high 32 bits of the second word, big-endian.
    let word = UInt32(bigEndian: UInt32(truncatingIfNeeded: block[1] &>> 32)) &+ 1
    block[1] = block[1] & 0xFFFF_FFFF | UInt64(word.bigEndian) &<< 32
case .bigEndian64:
    // The second word, big-endian, wrapping.
    block[1] = (UInt64(bigEndian: block[1]) &+ 1).bigEndian
}
return current
```

The data flows as in every counter mode:

```mermaid
flowchart LR
  C0["counter block 0"] --> E0["AES(K, ·)"]
  C1["counter block 1"] --> E1["AES(K, ·)"]
  E0 --> X0["⊕ data block 0"]
  E1 --> X1["⊕ data block 1"]
  X0 --> O0["output block 0"]
  X1 --> O1["output block 1"]
```

Two details of `AES.counterMode(_:into:counter:)` matter for streams. The keystream is made a whole block at a time, so
a call that ends mid-block keeps the unused bytes in the counter (`pending`, `pendingCount`) and the next call uses them
first: a stream can be processed in pieces of any size and get the same bytes as one call. And because every block is
independent, a long message can be split into chunks that start their counters at `advance(by:)` blocks along, each on
its own core ([CRYPTO-OPTIMIZATION §6.2](CRYPTO-OPTIMIZATION.md#62-counter-mode-advance-by-the-chunks-start)). Inside one
block the ten rounds are a dependency chain; across blocks there is none, which is what lets the hardware path keep
twelve blocks in flight ([§8.2](#82-aes-aese-aesmc-and-why-twelve-blocks),
[CRYPTO-OPTIMIZATION §3.1](CRYPTO-OPTIMIZATION.md#31-aes-counter-mode-twelve-chains-in-flight)).
<!-- src: Bytes/Sources/BytesCrypto/AES.swift counterMode(_:into:counter:) doc comment ("a call that ends mid-block keeps the rest of that block's keystream for the next call"), Counter.pending/pendingCount, Counter.advance(by:) (package; "where a lane's chunk of a message starts") -->

### 3.5 What AES alone does not give

Counter mode hides the plaintext and protects nothing else. Flip bit j of the ciphertext and the decryption has bit j
flipped, because decryption is the same XOR with the same keystream; the attacker needs no key, only a guess of what the
plaintext says. Under AES-128-CTR with SP 800-38A's example key and initial counter:

| | bytes |
|---|---|
| plaintext "PAY ALICE $00100" | `50415920414c49434520243030313030` |
| ciphertext | `bccd8653d92c35f3b7f23245daaf91d4` |
| byte 13 XORed with `0x08` (= `'1'` ⊕ `'9'`) | `bccd8653d92c35f3b7f23245daa791d4` |
| decrypts to "PAY ALICE $00900" | `50415920414c49434520243030393030` |
<!-- src: probes/cf-a/check-model.mjs "bit flip" line (node:crypto aes-128-ctr; key 2b7e1516…, initial counter f0f1…ff from SP 800-38A F.5.1) -->

The decryption succeeds and the amount is nine times larger. Nothing in counter mode can notice, so the receiver needs
a MAC over the ciphertext, checked before the plaintext is used. That is the next section.

## 4. Authenticated encryption: GCM, ChaCha20, Poly1305

BytesCrypto ships two AEADs, the two that TLS 1.3 defines: AES-GCM and ChaCha20-Poly1305. Each pairs a stream cipher with
a MAC of one particular kind: a polynomial evaluated at a secret point. This section builds the idea
([§4.1](#41-authenticating-with-a-polynomial-universal-hashing)), then GCM's side: the field GF(2¹²⁸) and GHASH ([§4.2](#42-gf2-and-ghash)),
and AES-GCM assembled ([§4.3](#43-aes-gcm-assembled)). ChaCha20, Poly1305, and their combination follow from
[§4.4](#44-chacha20-add-rotate-xor) on, and [§4.7](#47-the-aead-interface-as-a-contract) states the interface both share.

### 4.1 Authenticating with a polynomial: universal hashing

Split the data to authenticate into blocks X₁, X₂, …, Xₙ, each read as an element of a finite field, and evaluate the
polynomial with those coefficients at a secret point H of the same field:

```text
tag part = X₁·Hⁿ + X₂·Hⁿ⁻¹ + … + Xₙ·H
```

By Horner's rule that is one multiplication per block, Y ← (Y + Xᵢ)·H, starting from Y = 0. Such a keyed function is a
**universal hash**: for any two different messages, few keys make them collide. The argument is short. If a forger
finds a message X′ ≠ X with the same value, then H is a root of the difference of the two polynomials, a nonzero
polynomial of degree at most ℓ (the longer message's block count). A nonzero polynomial of degree ℓ over a field has at
most ℓ roots, so for a random H the forgery works with probability at most ℓ divided by the field's size: ℓ/2¹²⁸ for
GHASH's field. Poly1305's guarantee is weaker per tag bit: its key r is restricted ("clamped") to 2¹⁰⁶ values, and
[RFC 8439 §4](https://www.rfc-editor.org/rfc/rfc8439#section-4) states that forged messages are rejected with
probability 1 − (n/2¹⁰²) for a 16n-byte message, even after 2⁶⁴ legitimate messages: a forgery succeeds with
probability at most n/2¹⁰². Both are far below any practical forgery rate.

The polynomial alone is linear in its key, so it must not be sent bare: the value is hidden by adding a one-time
pseudorandom mask, and the rules about what may be reused differ between the two AEADs. **GCM's H is reused across all
messages** under a key: H = AES(K, 0¹²⁸) is computed once, and what is fresh per message is the mask AES(K, J₀), from the
nonce ([§4.3](#43-aes-gcm-assembled)). That is why a repeated GCM nonce reveals H: two tags with the same mask, XORed,
cancel the mask and leave a polynomial equation in H with known coefficients, whose roots an attacker can find.
**Poly1305's key r changes with every message**: ChaCha20-Poly1305 derives a fresh (r, s) from ChaCha20's block 0 under
the key and nonce ([§4.6](#46-chacha20-poly1305-assembled-rfc-8439-28)).

The two MACs use two different fields: GF(2¹²⁸), polynomials over GF(2) (next), and the integers modulo the prime
2¹³⁰ − 5 ([§4.5](#45-poly1305-the-field-2--5)).

### 4.2 GF(2¹²⁸) and GHASH

GCM's field is GF(2⁸)'s construction at a larger size: elements are polynomials of degree below 128 over GF(2), added
by XOR and multiplied modulo the **reduction polynomial** x¹²⁸ + x⁷ + x² + x + 1. A 16-byte block is one element. The
**hash key** is H = AES(K, 0¹²⁸), and **GHASH** is the polynomial MAC of §4.1 over the blocks of the associated data and
the ciphertext (Horner: Y ← (Y ⊕ Xᵢ)·H).

**The reflected bit order.** GCM maps a block to a polynomial backwards from what you might expect: the first bit of the
block (the top bit of byte 0) is the coefficient of x⁰, and the last bit (the low bit of byte 15) is the coefficient of
x¹²⁷ ([SP 800-38D](https://nvlpubs.nist.gov/nistpubs/Legacy/SP/nistspecialpublication800-38d.pdf) §6.3). BytesCrypto
reads a block as one 128-bit integer, byte 0 most significant, so **the coefficient of xⁱ is bit 127 − i** of the integer
(`FieldElement`). In this order, the polynomial 1 is the block `80 00 … 00`, and multiplying by x moves bits toward the
integer's low end.
<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift FieldElement doc comment ("a block's bytes read big-endian (byte 0 most significant), so the coefficient of xⁱ is bit 127 − i") -->

**The definition.** SP 800-38D §6.3 (its algorithm 1) multiplies bit by bit: for each of X's 128 bits, most significant
first, XOR V into the result if the bit is set, then multiply V by x, which in this order is a shift right with the
reduction folded in as an XOR of `0xE1` into the top byte when a bit falls off. BytesCrypto keeps that form as
`FieldElement.multiplyPortably`, written with masks, as the tests' reference; neither build uses it for data
(the portable builds multiply by integer products, [§8.7](#87-what-the-portable-builds-do-instead)).

```swift
// Bytes/Sources/BytesCrypto/AESGCM.swift, FieldElement.multiplyPortably's loop
for index in 0..<128 {
    // Bit `index` of X, most significant first.
    let bit = index < 64 ? (x.high &>> UInt64(63 &- index)) & 1 : (x.low &>> UInt64(127 &- index)) & 1
    let take = 0 &- bit
    z.high ^= v.high & take
    z.low ^= v.low & take
    // V × x: a shift toward the high coefficients (right, in this order), reduced by R = 0xE1 ‖ 0¹²⁰.
    let carry = v.low & 1
    v.low = v.low &>> 1 | v.high &<< 63
    v.high = v.high &>> 1 ^ (0xE100_0000_0000_0000 & (0 &- carry))
}
```
<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift header ("SP 800-38D's bit-serial multiply remains as a reference for tests") and FieldElement.multiplyPortably -->

**Carry-less multiplication and Karatsuba.** Multiplying two polynomials over GF(2) is long multiplication with XOR in
place of addition: a **carry-less multiplication**, which ARM's `pmull` does for 64 × 64 bits in one instruction
([FOUNDATIONS §2.9](FOUNDATIONS.md#29-carry-less-multiply-crc-aes-and-sha-instructions) shows it on four bits). A 128 ×
128-bit product from 64-bit halves x = x₁·2⁶⁴ ⊕ x₀ and h = h₁·2⁶⁴ ⊕ h₀ would take four products: x₀h₀, x₁h₁, and the
cross terms x₀h₁ ⊕ x₁h₀. **Karatsuba**'s trick gets the cross terms from one product, because over GF(2) addition and
subtraction are both XOR:

```text
(x₀ ⊕ x₁)(h₀ ⊕ h₁) = x₀h₀ ⊕ x₀h₁ ⊕ x₁h₀ ⊕ x₁h₁
x₀h₁ ⊕ x₁h₀       = (x₀ ⊕ x₁)(h₀ ⊕ h₁) ⊕ x₀h₀ ⊕ x₁h₁
```

So `AESGCM.multiply` makes three products, `low` = x₀·h₀ (`pmull`), `high` = x₁·h₁ (`pmull2`), and `middle` =
(x₀ ⊕ x₁)·(h₀ ⊕ h₁) (`pmull`), and assembles the 255-bit product P = high·2¹²⁸ ⊕ (middle ⊕ low ⊕ high)·2⁶⁴ ⊕ low.
(In the aggregated loops below, `AESGCM.powerSums` stores h₀ ⊕ h₁ for each power of H, so that half of the middle factor
costs nothing per block.)
<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift AESGCM.multiply (bytes_pmull_low(a, b), bytes_pmull_low(a ^ swapped(a), b ^ swapped(b)), bytes_pmull_high(a, b)), reduceInVectors's first lines (middle ^ low ^ high), powerSums doc comment ("each one's halves XORed (Karatsuba's middle factor)") -->

**The shift by one.** Each operand's integer holds its polynomial reflected in 128 bits: coefficient i at bit 127 − i.
In the integer product, bit k collects the products of bits j and k − j, which are the coefficients of x^(127 − j) and
x^(127 − k + j): their product is a term of x^(254 − k). A 256-bit value reflected the same way would hold x^(254 − k) at
bit 255 − (254 − k) = k + 1. So the carry-less product of two reflected elements is the reflected product shifted right by
one, and the code shifts it back left by one before reducing.

**The reduction.** After the shift, the low 128 bits L of the 256-bit value hold the coefficients of x²⁵⁵ … x¹²⁸, the
part above the field, and the high 128 bits G hold x¹²⁷ … x⁰. The identity x¹²⁸ ≡ x⁷ + x² + x + 1 folds a term
x^(128 + k) down to x^(k + 7) + x^(k + 2) + x^(k + 1) + x^k. In the reflected order, raising a degree moves a bit toward
the integer's low end, so folding all of L is L ⊕ (L ≫ 1) ⊕ (L ≫ 2) ⊕ (L ≫ 7) moved into G's position, and the bits that
those right shifts push off L's low end land back in L's range and need a second, much smaller fold. The scalar
reference `AESGCM.reduce` does this in shifts and XORs. The current code, `reduceInVectors`, does each fold as one more
carry-less product by the constant c = `0xC2` ≪ 56 = 2⁶³ + 2⁶² + 2⁵⁷: for a 64-bit limb l, the 128-bit product l·c has low
half (l ≪ 63) ⊕ (l ≪ 62) ⊕ (l ≪ 57) and high half (l ≫ 1) ⊕ (l ≫ 2) ⊕ (l ≫ 7), the two pieces the scalar form computes
with six shifts. Folding twice, swapping the halves between:

```swift
// Bytes/Sources/BytesCrypto/AESGCM.swift, AESGCM.reduceInVectors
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

That is T = L × c, M = swap(L) ⊕ T, U = M × c, and the result H ⊕ swap(M) ⊕ U (H here is the product's high half, not the
hash key). It is the reduction every hardware GHASH path calls: `AESGCM.multiply`, `absorbAggregated`, and the stitched
loops `sealBatches` and `openBatches`. `reduce` stays as the scalar reference the tests compare it with, and both equal
the bit-serial definition. The method is Gueron and Kounavis's reflected reduction, as the `AESGCM.swift` header
credits it; [§8.3](#83-pmull-and-ghash) has the instructions' costs and
[CRYPTO-OPTIMIZATION §3.2](CRYPTO-OPTIMIZATION.md#32-aes-gcm-stitching-aggregated-ghash-and-the-short-path) the loops
that use them.
<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift header ("Gueron and Kounavis's reflected method, its shift-XOR folds done as two more pmulls by 0xC2…: reduceInVectors; reduce, the same in scalar shifts and XORs, is the tests' reference"), reduceInVectors doc comment ("The scalar form's (x₀ ≪ 63) ⊕ (x₀ ≪ 62) ⊕ (x₀ ≪ 57) and (x₀ ≫ 1) ⊕ (x₀ ≫ 2) ⊕ (x₀ ≫ 7) are the low and high halves of x₀ × c"); calls to reduceInVectors in absorbAggregated, multiply, sealBatches, openBatches (rg); probes/cf-a/check-model.mjs: reduceInVectors = reduce = bit-serial on 500 random products -->

**A worked product: McGrew and Viega's test case 2.** Test case 2 of the GCM specification (McGrew and Viega, "The
Galois/Counter Mode of Operation (GCM)", 2005 revision, Appendix B,
[PDF](https://csrc.nist.gov/CSRC/media/Projects/Block-Cipher-Techniques/documents/BCM/proposed-modes/gcm/gcm-revised-spec.pdf);
SP 800-38D has no test vectors) encrypts one zero block under the zero key and nonce. Its hash key and ciphertext are
H = `66e94bd4ef8a2c3b884cfa59ca342b2e` and C = `0388dace60b6a392f328c2b971b2fe78`, and its first GHASH step is X₁ = C·H:

<!-- viz: cf-ghash -->
| stage | value (64-bit limbs, most significant first) |
|---|---|
| X = C: x₁, x₀ | `0388dace60b6a392`, `f328c2b971b2fe78` |
| H: h₁, h₀ | `66e94bd4ef8a2c3b`, `884cfa59ca342b2e` |
| low = x₀·h₀ | `7e35eadec1d9bcc4 473efe75603871d0` |
| high = x₁·h₁ | `009b5741881e0789 22a3f0d23e842b46` |
| middle = (x₀ ⊕ x₁)·(h₀ ⊕ h₁) | `5fafd6573c005aff 045c43f3ef0d62e2` |
| middle ⊕ low ⊕ high (the cross terms) | `21016bc875c7e1b2 61c14d54b1b13874` |
| P (256 bits) | `009b5741881e0789 03a29b1a4b43caf4 1ff4a78a706884b0 473efe75603871d0` |
| P ≪ 1: G (high half), L (low half) | `0136ae83103c0f12 07453634968795e8 3fe94f14e0d10960 8e7dfceac070e3a0` |
| T = l₀ · c | `65bd7ab605a4a8ff 4000000000000000` |
| M = swap(L) ⊕ T | `ebc0865cc5d44b5f 7fe94f14e0d10960` |
| U = m₀ · c | `20f126d1619d64fa c000000000000000` |
| X₁ = G ⊕ swap(M) ⊕ U | `5e2ec746917062882c85b0685353deb7` |

The bit-serial algorithm and the scalar `reduce` give the same X₁. With the lengths block (0 bits of AAD, 128 bits of
ciphertext): GHASH = (X₁ ⊕ `00…0080`)·H = `f38cbb1ad69223dcc3457ae5b6b0f885`, as the specification prints.
<!-- /viz -->
<!-- src: McGrew and Viega, GCM specification (2005 revision), Appendix B, test case 2 (H, C, X1 = 5e2ec746917062882c85b0685353deb7, GHASH = f38cbb1ad69223dcc3457ae5b6b0f885); every stage from probes/cf-a/ghash-stages.mjs (node), the figure's own model; Bytes/Tests/BytesCryptoTests/AESGCMTests.swift specificationVectors checks test case 2's C and T -->

**Aggregated GHASH.** Horner's form is a chain: block i's multiplication cannot start until block i − 1's product is
reduced. Unrolled, the result after n blocks is

```text
Yₙ = (Y₀ ⊕ X₁)·Hⁿ ⊕ X₂·Hⁿ⁻¹ ⊕ … ⊕ Xₙ·H
```

and reduction is linear (the reduction of a sum is the sum of the reductions), so the n products can be computed
independently against a table of powers of H, XORed together unreduced (256 bits each), and reduced once. The hardware
path does this eight blocks at a time in `sealBatches`, `openBatches`, and `absorbAggregated`, against `AESGCM.powers`,
the table H¹ … H⁹ made when the key is set up (nine: a short message's last eight blocks and the lengths block). The
chain shrinks from eight multiply-and-reduce steps to one product, a tree of XORs, and one reduction; the pipes see 24
independent `pmull`s and two dependent ones where they saw a chain.
<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift AESGCM.powers doc comment ("H¹…H⁹, for summing up to nine blocks' products before reducing once (eight in the long loops; a short message's last eight and the lengths block)"), absorbAggregated doc comment ("(hash ⊕ X₁)·Hᶜᵒᵘⁿᵗ ⊕ … ⊕ X_count·H, Karatsuba's three products each, summed, and one reduction"); the pmull counts are arithmetic on three per product and two per reduction -->

<!-- viz: cf-ghash-aggregate -->
| n | serial (Horner) | aggregated |
|---|---|---|
| 1 | 1 product, 1 reduction | 1 product, 1 reduction |
| 2 | 2 products and 2 reductions, each waiting for the last | 2 independent products, 1 reduction |
| 4 | 4 products and 4 reductions in a chain | 4 independent products, 1 reduction |
| 8 | 8 products and 8 reductions in a chain: 40 `pmull`s, three of them per step one after another | 8 independent products (24 `pmull`s), 1 reduction (2 more) |

Both give the same Yₙ (the figure checks it on random blocks); aggregation needs the powers H¹ … Hⁿ. The figure animates
both as a data flow. Serial: the blocks wait while one running Y passes through n multiply-and-reduce steps, one after
another. Aggregated: all n blocks enter their own products at once (each against a different power of H), the 256-bit
products are XORed unreduced, and one reduction gives Yₙ.
<!-- /viz -->

### 4.3 AES-GCM assembled

SP 800-38D §7.1 (GCM-AE) puts the pieces together. For a 96-bit nonce, the only kind BytesCrypto accepts:

1. H = AES(K, 0¹²⁸), once per key (`AESGCM.init(key:)`, which also builds H¹ … H⁹).
2. J₀ = nonce ‖ 0³¹ ‖ 1: the nonce, then a 32-bit big-endian 1 (`AESGCM.j0`, from two loads; `counterBlocks` in the
   portable build).
3. Encrypt the plaintext in counter mode with counter blocks from inc₃₂(J₀), the `bigEndian32` layout
   ([§3.4](#34-counter-mode-and-its-three-layouts)): `AES.Counter(gcmJ0:)` starts at J₀ + 1.
4. S = GHASH over the associated data padded to a whole block, the ciphertext padded to a whole block, and a final block
   of the two lengths in bits, len(A) as 64 bits then len(C) as 64 bits (`finishTag`; `absorbTail` on the hardware path).
5. Tag T = S ⊕ AES(K, J₀).

```mermaid
flowchart LR
  N["nonce"] --> J0["J₀ = nonce ‖ 0³¹ ‖ 1"]
  J0 --> CTR["AES-CTR from J₀ + 1"]
  P["plaintext"] --> CTR
  CTR --> C["ciphertext"]
  A["associated data"] --> G["GHASH under H"]
  C --> G
  L["lengths block"] --> G
  J0 --> EJ["AES(K, J₀)"]
  G --> T["tag = GHASH ⊕ AES(K, J₀)"]
  EJ --> T
```
<!-- src: SP 800-38D §7.1 (GCM-AE steps 1–6); Bytes/Sources/BytesCrypto/AESGCM.swift init(key:), j0 ("J₀ = nonce ‖ 0³¹ ‖ 1 in memory order, from two loads"), counterBlocks, AES.Counter(gcmJ0:) ("J₀ + 1 onward"), finishTag ("the bit lengths hashed in last, then XOR E(K, J₀)"), absorbTail -->

Test case 2 completes the picture: AES(K, J₀) = `58e2fccefa7e3061367f1d57a4e7455a`, and the tag is GHASH ⊕ that =
`ab6e47d42cec13bdf53a67b21257bddf`, the specification's T and the value `AESGCMTests.specificationVectors` checks.
<!-- src: McGrew and Viega (2005), Appendix B test case 2 (T); probes/cf-a/check-model.mjs "test case 2" lines (node; the model's full AES-GCM also equals node:crypto on 60 messages with associated data); Bytes/Tests/BytesCryptoTests/AESGCMTests.swift specificationVectors -->

**The limits follow from the counter.** The counter block's last 32 bits start at 2 and must not wrap back to J₀'s 1,
which would reuse J₀'s keystream as the tag's mask; 2³² − 2 blocks of 16 bytes is 2³⁶ − 32 bytes, SP 800-38D's maximum
plaintext length, and `seal` checks it as a precondition (`open` throws `.invalidValue`). Other nonce lengths go through
GHASH to make J₀ (SP 800-38D §7.1, step 2); TLS 1.3 and HPKE use 96 bits, and BytesCrypto implements only that. A
repeated nonce under one key breaks both halves of the promise: the keystream repeats
([§1.2](#12-confidentiality-block-ciphers-stream-ciphers-modes)) and the tags reveal H (§4.1).
<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift maximumMessageByteCount, seal's precondition, open's guard (throws .invalidValue), j0's precondition ("AES-GCM nonces are 12 bytes here"); SP 800-38D §5.2.1.1 (len(P) ≤ 2³⁹ − 256) -->

**Opening: check, then release.** `open` must not hand back plaintext from a forged message, so the textbook order is to
compute the tag over the ciphertext, compare it with `constantTimeEquals`, and decrypt only if it matches. The portable
build does exactly that at every size. The hardware path does it for messages under 128 bytes. From 128 bytes up it
decrypts in the same pass that hashes (the ciphertext of each group of eight blocks is hashed from memory before the
keystream overwrites it), because one pass over the data is faster than two; if the tag then fails to match, it runs the
same keystream over the decrypted part again, restoring the ciphertext, and throws:

```swift
// Bytes/Sources/BytesCrypto/AESGCM.swift, AESGCM.open (the hardware path)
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

So the contract holds at return, by path:

| Path | When the tag is checked | What the buffer holds during `open` |
|---|---|---|
| Hardware AES-GCM, message under 128 bytes | before anything is decrypted | the ciphertext, until the tag matches |
| Hardware AES-GCM, 128 bytes and more | after decrypting the whole groups of eight blocks in one pass | possibly a forged message's decryption, encrypted back before `open` throws |
| Portable builds (both), every size | before anything is decrypted | the ciphertext, until the tag matches |

In every case a forged message leaves `open` throwing `BytesError.mismatch` with the buffer as it was given. The rule
for callers is the one the doc comment states: don't read the buffer from another thread while `open` runs.
[§4.7](#47-the-aead-interface-as-a-contract) states the rest of the interface, including ChaCha20-Poly1305's threshold,
and [CRYPTO-OPTIMIZATION §2.1](CRYPTO-OPTIMIZATION.md#21-aeads-aesgcm-and-chacha20poly1305) the same contract for the
multi-core `lanes:` forms.
<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift AESGCM doc comment ("Messages of 128 bytes or more are hashed and decrypted in one pass, so during the call the buffer may hold a forged message's decryption, which is encrypted back before open throws; don't read the buffer from elsewhere while open runs (shorter messages are checked before anything is decrypted)"); open: `message.byteCount < 128 ? 0 : … openBatches`, the restore, and the #else (portable) branch: absorb, finishTag, constantTimeEquals, then counterMode -->

### 4.4 ChaCha20: add, rotate, XOR

AES builds its nonlinearity from a field inversion (the S-box of [§3.2](#32-gf2-another-field-behind-subbytes-and-mixcolumns)), and
fast software AES either indexes a table by secret bytes or needs dedicated instructions. ChaCha20 (RFC 8439,
<https://www.rfc-editor.org/rfc/rfc8439>, §2.1–2.4) takes the other road: its only operations are 32-bit **a**ddition
modulo 2³², **r**otation by a constant, and e**X**clusive or. A cipher built from these three is called **ARX**. Addition
is nonlinear when bits are viewed as elements of GF(2), because of its carries; XOR is nonlinear when words are viewed as
integers mod 2³²; rotation moves bits between positions, so the carries' effects keep spreading. Alternating the
three leaves no algebraic structure an attacker can work in. None of the three looks anything up in
memory and none branches, so the cipher has no table indexed by the key or the data and no data-dependent branch.
BytesCrypto's implementation is that and nothing more (`Bytes/Sources/BytesCrypto/ChaCha20Poly1305.swift`, enum
`ChaCha20`); §9 says what "constant time" can and cannot promise beyond it.

**The state.** One ChaCha20 block works on 16 words of 32 bits, drawn as a 4×4 matrix:

```text
 word 0–3    "expa"      "nd 3"      "2-by"      "te k"       the constants 61707865 3320646e 79622d32 6b206574
 word 4–11   key[0]      key[1]      …           key[7]       the 256-bit key, eight little-endian words
 word 12     counter                                         a 32-bit block counter
 word 13–15  nonce[0]    nonce[1]    nonce[2]                 the 96-bit nonce, three little-endian words
```

The constants spell "expand 32-byte k" in ASCII (`ChaCha20.constants`). They are fixed and public: a quarter of
the state that neither the key nor the nonce controls.

**The quarter round** (RFC 8439 §2.1) updates four words a, b, c, d in twelve steps:

```text
a += b;  d ^= a;  d <<<= 16;
c += d;  b ^= c;  b <<<= 12;
a += b;  d ^= a;  d <<<= 8;
c += d;  b ^= c;  b <<<= 7;
```

Here += is addition mod 2³² and <<<= is a left rotation. BytesCrypto's scalar form is the nested function `quarter` in
`ChaCha20.keyBlock`, written as in the RFC:

```swift
func quarter(_ a: Int, _ b: Int, _ c: Int, _ d: Int) {
    x[a] &+= x[b]; x[d] ^= x[a]; x[d] = x[d] &<< 16 | x[d] &>> 16
    x[c] &+= x[d]; x[b] ^= x[c]; x[b] = x[b] &<< 12 | x[b] &>> 20
    x[a] &+= x[b]; x[d] ^= x[a]; x[d] = x[d] &<< 8 | x[d] &>> 24
    x[c] &+= x[d]; x[b] ^= x[c]; x[b] = x[b] &<< 7 | x[b] &>> 25
}
```

RFC 8439 §2.1.1 gives a test: a = `0x11111111`, b = `0x01020304`, c = `0x9b8d6f43`, d = `0x01234567` become a =
`0xea2a92f4`, b = `0xcb1cf8ce`, c = `0x4581472e`, d = `0x5881c4bb`. The first three steps, by hand:

```text
a = 11111111 + 01020304            = 12131415
d = 01234567 ⊕ 12131415            = 13305172
d = 13305172 <<< 16                = 51721330
```

The figure below runs all twelve.

**Rounds.** A **column round** applies the quarter round to each column of the matrix: words (0, 4, 8, 12), (1, 5, 9, 13),
(2, 6, 10, 14), (3, 7, 11, 15). A **diagonal round** applies it to the diagonals: (0, 5, 10, 15), (1, 6, 11, 12), (2, 7,
8, 13), (3, 4, 9, 14). A **double round** is one of each, and ChaCha20 runs ten double rounds, 20 rounds in all
(`for _ in 0..<10` in `keyBlock`, the eight `quarter` calls inside). Then it adds the input state to the result, word by
word. Without that final addition the rounds could be run backwards from the output to the key, since every step is
invertible; with it, the output is the sum of an unknown input and a permutation of that input. The 64 bytes of the 16
words, each written little-endian, are one block of **keystream**. RFC 8439 §2.3.2 runs this on the key `00 01 … 1f`,
nonce `00 00 00 09 00 00 00 4a 00 00 00 00`, and counter 1; its state after the addition starts `e4e7f110 15593bd1
1fdd0f50 c47120a3`, and the figure reproduces all 16 words.

**Encryption.** ChaCha20 is a stream cipher in the shape of counter mode ([§3.4](#34-counter-mode-and-its-three-layouts)):
the block counter counts blocks of 64 bytes, the keystream is block(counter) ‖ block(counter + 1) ‖ …, and ciphertext =
plaintext ⊕ keystream (RFC 8439 §2.4). Encryption and decryption are the same operation. The nonce must not repeat
under one key, for the reason §1.2 gives for any stream cipher: two messages under one keystream XOR to the XOR of
their plaintexts.

In the AEAD, **block 0 makes Poly1305's one-time key**: the first 32 bytes of the keystream block with counter 0 become
(r, s) (§4.5), and the message is encrypted from counter 1 (RFC 8439 §2.6 and §2.8). `ChaCha20Poly1305.seal` calls
`ChaCha20.keyBlock(key:counter: 0, nonce:)` for those 32 bytes and encrypts the message from counter 1 by one of three
routes: up to 192 bytes, block 0 and blocks 1–3 come from one four-block pass (`blocks4`); below 512 bytes, through
`xorShort` (a four-block pass up to 256 bytes, `ChaCha20.xor` above); from 512 bytes on, through the loop stitched with
Poly1305 (`ChaCha20.seal`).

**The dependency structure**, which decides how fast this runs (the hardware view is
[§8.5](#85-neon-for-arx-chacha20-across-lanes)):

- Inside a quarter round, the twelve steps form one chain: every step reads the word the step before wrote.
- Inside a column round, the four quarter rounds touch disjoint words, so they are four independent chains; the
  diagonal round reshuffles which words meet. One block therefore offers four chains of twelve steps per round.
- Across blocks, everything is independent: block 7 never waits for block 6. The only difference between two blocks'
  inputs is word 12, the counter.

So the fast form runs many blocks at once, **one block per SIMD lane**: register w holds word w of every block, and the
step `x0 &+= x4` is one vector addition for all of them. `ChaCha20.xor` runs **eight blocks** (512 bytes) at a time with
each word in a `SIMD8<UInt32>` (two 128-bit registers, so the 16 words fill all 32 vector registers), then **four
blocks** (256 bytes) with `SIMD4<UInt32>`, then the rest with one four-block pass. The counter row is the only row that
differs across lanes: `SIMD8(repeating: blockCounter) &+ SIMD8(0, 1, …, 7)`. After the rounds, lane b of the 16
registers is block b's keystream, spread across registers; `xorTransposed` transposes each group of four registers (a
4×4 transpose of 32-bit lanes) so that block b's words 0–3 form one vector, XORed into the message at offset 64b.

<!-- viz: cf-chacha -->
The quarter round on RFC 8439 §2.1.1's words, step by step (hex):

| step | operation | a | b | c | d |
|---|---|---|---|---|---|
| input | | 11111111 | 01020304 | 9b8d6f43 | 01234567 |
| 1 | a += b | 12131415 | 01020304 | 9b8d6f43 | 01234567 |
| 2 | d ^= a | 12131415 | 01020304 | 9b8d6f43 | 13305172 |
| 3 | d <<<= 16 | 12131415 | 01020304 | 9b8d6f43 | 51721330 |
| 4 | c += d | 12131415 | 01020304 | ecff8273 | 51721330 |
| 5 | b ^= c | 12131415 | edfd8177 | ecff8273 | 51721330 |
| 6 | b <<<= 12 | 12131415 | d8177edf | ecff8273 | 51721330 |
| 7 | a += b | ea2a92f4 | d8177edf | ecff8273 | 51721330 |
| 8 | d ^= a | ea2a92f4 | d8177edf | ecff8273 | bb5881c4 |
| 9 | d <<<= 8 | ea2a92f4 | d8177edf | ecff8273 | 5881c4bb |
| 10 | c += d | ea2a92f4 | d8177edf | 4581472e | 5881c4bb |
| 11 | b ^= c | ea2a92f4 | 9d9639f1 | 4581472e | 5881c4bb |
| 12 | b <<<= 7 | ea2a92f4 | cb1cf8ce | 4581472e | 5881c4bb |

The last row is RFC 8439 §2.1.1's expected output.

The lane layout of `ChaCha20.xor` (four blocks; eight use `SIMD8<UInt32>`, two registers per row):

| register | lane 0 | lane 1 | lane 2 | lane 3 |
|---|---|---|---|---|
| x0…x3 | constants | constants | constants | constants |
| x4…x11 | key words | key words | key words | key words |
| x12 | counter | counter + 1 | counter + 2 | counter + 3 |
| x13…x15 | nonce words | nonce words | nonce words | nonce words |

After the rounds, `xorTransposed(x0, x1, x2, x3)` turns the four registers into block 0's words 0–3, block 1's, block
2's, and block 3's, stored at offsets 0, 64, 128, 192; three more calls do words 4–15.
<!-- /viz -->

### 4.5 Poly1305: the field 2¹³⁰ − 5

Poly1305 (RFC 8439 §2.5; Bernstein, "The Poly1305-AES message-authentication code", FSE 2005) is the polynomial MAC of
[§4.1](#41-authenticating-with-a-polynomial-universal-hashing) over the integers modulo the prime p = 2¹³⁰ − 5. Its key
is 32 bytes, two halves: r, the secret point at which the polynomial is evaluated, and s, a one-time mask added at the
end.

**The algorithm.** Split the message into 16-byte blocks. Read each block as a little-endian integer and add 2⁸ˡ, where
l is the block's length in bytes: a 1 bit just above the block's last byte (2¹²⁸ for a full block). The extra bit makes
a block that ends in zero bytes differ from a shorter one. Then, starting from h = 0:

```text
for each block:   h ← (h + block) · r  mod 2¹³⁰ − 5
tag             = (h + s) mod 2¹²⁸,  written as 16 little-endian bytes
```

This is Horner's rule for the polynomial c₁rⁿ + c₂rⁿ⁻¹ + … + cₙr, with the blocks as coefficients.

**Clamping.** Before use, r is ANDed with `0x0ffffffc0ffffffc0ffffffc0fffffff`: the top four bits of bytes 3, 7, 11, and
15 and the bottom two bits of bytes 4, 8, and 12 are cleared (RFC 8439 §2.5). That leaves 106 free bits, which costs
some security (the bound below) and buys speed: every 32-bit quarter of r is below 2²⁸, and the low 64-bit half of r
has its top four bits clear. BytesCrypto clamps in `Poly1305.init`:

```swift
r0 = rLow & 0x0FFF_FFFC_0FFF_FFFF
r1 = rHigh & 0x0FFF_FFFC_0FFF_FFFC
s1 = r1 &+ (r1 &>> 2)
```

**Why 2¹³⁰ − 5.** The modulus is a prime just below a power of two, so reduction is cheap: since 2¹³⁰ ≡ 5 (mod p), a
number written as hi·2¹³⁰ + lo is congruent to lo + 5·hi. The product of h + block (about 131 bits) and the clamped r
(below 2¹²⁴) is below 2²⁵⁶, and one fold brings it back to about 131 bits with one multiplication by 5, which is a shift
and an add.

**Worked example: RFC 8439 §2.5.2.** Key `85:d6:be:78:57:55:6d:33:7f:44:52:fe:42:d5:06:a8:01:03:80:8a:fb:0d:b2:fd:4a:bf:f6:af:41:49:f5:1b`,
message "Cryptographic Forum Research Group" (34 bytes: two full blocks and a two-byte block). The RFC's numbers, which
the figure recomputes:

```text
r (clamped)  = 806d5400e52447c036d555408bed685
s            = 1bf54941aff6bf4afdb20dfb8a800301

block 1      = 6f4620636968706172676f7470797243 + 2¹²⁸ = 016f4620636968706172676f7470797243
h            = (0 + block 1)·r mod p                    = 2c88c77849d64ae9147ddeb88e69c83fc
block 2      = 016f7247206863726165736552206d7572
h            = (h + block 2)·r mod p                    = 2d8adaf23b0337fa7cccfb4ea344b30de
block 3      = 7075 + 2¹⁶ = 017075
h            = (h + block 3)·r mod p                    = 28d31b7caff946c77c8844335369d03a7
h + s        = 2a927010caf8b2bc2c6365130c11d06a8
tag          = low 128 bits, little-endian: a8:06:1d:c1:30:51:36:c6:c2:2b:8b:af:0c:01:27:a9
```

**Limbs.** h has up to 131 bits and r up to 124, so neither fits a register; [§2.2](#22-big-integers-as-limbs) splits
such numbers into limbs. BytesCrypto keeps h in **radix 2⁶⁴**, as OpenSSL's 64-bit code does: h = h0 + h1·2⁶⁴ +
h2·2¹²⁸ with h2 a few bits, and r = r0 + r1·2⁶⁴. The product h·r has terms at 2⁰, 2⁶⁴, 2¹²⁸, and 2¹⁹². The terms at 2¹²⁸
and above fold back with 2¹³⁰ ≡ 5, and clamping makes that fold exact: r1's two low bits are zero, so r1 = 4·(r1/4), and

```text
h1·r1·2¹²⁸ = h1·(r1/4)·2¹³⁰ ≡ h1·(5·r1/4) = h1·s1          with s1 = r1 + (r1 >> 2)
h2·r1·2¹⁹² ≡ h2·s1·2⁶⁴
```

so the two columns are

```text
d0 = h0·r0 + h1·s1                    (two 64 × 64 → 128-bit products)
d1 = h0·r1 + h1·r0 + h2·s1 + carry    (two 64 × 64 → 128-bit products and one 64-bit product)
top = h2·r0 + carry                   (one 64-bit product), the bits at 2¹²⁸ and above
```

That is the "four 64 × 64 → 128-bit products and two 64-bit ones a block" of the `Poly1305` doc comment. The fold of
`top` is the last trick: top·2¹²⁸ = (top >> 2)·2¹³⁰ + (top & 3)·2¹²⁸ ≡ 5·(top >> 2) + (top & 3)·2¹²⁸, and 5·(top >> 2)
is computed as (top >> 2) + (top & ~3) with no multiplication (`Poly1305.absorb`):

```swift
let d0 = UInt128(a0) &* UInt128(r0) &+ UInt128(b1) &* UInt128(s1)
let d1 = UInt128(a0) &* UInt128(r1) &+ UInt128(b1) &* UInt128(r0) &+ UInt128(h2 &* s1) &+ (d0 &>> 64)
let top = h2 &* r0 &+ UInt64(truncatingIfNeeded: d1 &>> 64)
// Partial reduction: top × 2^128 = (top >> 2) × 2^130 + (top & 3) × 2^128, and 2^130 ≡ 5.
let fold = (top &>> 2) &+ (top & ~3)
```

The result is only **partly reduced**: h stays below about 2¹³⁰ plus a little, congruent to the true h mod p but not
always equal to it. Full reduction waits for the tag. `tag()` computes g = h + 5; if g reaches 2¹³⁰ (bit 130 set), then h
≥ p and h − p is g's low bits; a mask built from that bit selects g or h without a branch, and s is added mod 2¹²⁸.

Other radixes trade products for headroom. Radix 2⁴⁴ (three limbs, poly1305-donna-64) took nine 128-bit products a block
(the `Poly1305` doc comment). Radix 2²⁶ (five limbs, poly1305-donna-32) takes 25 products of 32-bit limbs into 64-bit
sums, and it needs no clamping of the second factor: BytesCrypto uses it in `Poly1305.multiply` (`ParallelCiphers.swift`)
to combine lanes by powers of r, which are not clamped ([CO §6.4](CRYPTO-OPTIMIZATION.md#64-combining-poly1305-h--hrᴸ--g-mod-2--5)).

Every block's step depends on the h of the step before: Poly1305 is **one chain**, with a multiply latency in each link.
BytesCrypto keeps it scalar, in general-purpose registers, where it runs beside ChaCha20's vector work
([CO §3.4](CRYPTO-OPTIMIZATION.md#34-poly1305-limbs-and-stitching-with-chacha20)).

**One time only.** RFC 8439 §4 states the guarantee: forged messages are "rejected with a probability of 1-(n/(2^102))
for a 16n-byte message, even after sending 2^64 legitimate messages". It holds only if (r, s) authenticates one message.
With two messages under one (r, s), the difference of the two tags cancels s and leaves a known polynomial in r (up to
the two reductions' small ambiguity); its roots give r, then s follows, and the attacker can tag any message.
ChaCha20-Poly1305 never reuses the pair: (r, s) comes from keystream block 0 under the (key, nonce), so a fresh nonce
gives a fresh pair. A repeated nonce gives the same pair, which is one more reason the nonce must not repeat.

<!-- viz: cf-poly1305 -->
RFC 8439 §2.5.2, block by block (hex; p = 2¹³⁰ − 5, r = 806d5400e52447c036d555408bed685):

| block | block + 2⁸ˡ | h + block | h after (h + block)·r mod p |
|---|---|---|---|
| 1: "Cryptographic Fo" | 016f4620636968706172676f7470797243 | 016f4620636968706172676f7470797243 | 2c88c77849d64ae9147ddeb88e69c83fc |
| 2: "rum Research Gro" | 016f7247206863726165736552206d7572 | 437febea505c820f2ad5150db0709f96e | 2d8adaf23b0337fa7cccfb4ea344b30de |
| 3: "up" | 017075 | 2d8adaf23b0337fa7cccfb4ea344ca153 | 28d31b7caff946c77c8844335369d03a7 |

h + s = 2a927010caf8b2bc2c6365130c11d06a8; the tag is its low 128 bits, little-endian:
`a8:06:1d:c1:30:51:36:c6:c2:2b:8b:af:0c:01:27:a9`.
<!-- /viz -->

### 4.6 ChaCha20-Poly1305 assembled (RFC 8439 §2.8)

The AEAD combines the two with one 32-byte key and a 12-byte nonce:

1. Run ChaCha20 with counter 0. The keystream block's first 32 bytes are the one-time Poly1305 key (r, then s); the
   other 32 are discarded.
2. Encrypt the message with ChaCha20 from counter 1.
3. Run Poly1305 over the associated data, zero bytes up to a multiple of 16, the ciphertext, zero bytes up to a multiple
   of 16, then the associated data's length and the ciphertext's length as 64-bit little-endian integers.
4. The tag is Poly1305's output.

```mermaid
flowchart LR
    K["key, nonce"] --> B0["ChaCha20 block 0"]
    B0 --> RS["r, s"]
    K --> KS["ChaCha20 blocks 1, 2, …"]
    P["plaintext"] --> X["XOR"]
    KS --> X
    X --> C["ciphertext"]
    A["associated data"] --> M["Poly1305 over AAD, pad, C, pad, lengths"]
    C --> M
    RS --> M
    M --> T["tag (16 bytes)"]
```

Because every MAC input is padded to 16 bytes, BytesCrypto's `Poly1305.blocks` always adds 2¹²⁸ (a partial last block
is zero-padded first, as step 3 requires), and the lengths block is one more `absorb` (`Poly1305.lengths`). The RFC's
§2.8.2 example (the "Ladies and Gentlemen of the class of '99" message) is test case 1 of Project Wycheproof's
`chacha20_poly1305_test.json`, which `WycheproofTests.chaCha20Poly1305` runs with every other vector in that file.
<!-- src: TestData/wycheproof/chacha20_poly1305_test.json, tcId 1, comment "RFC 7539"; Bytes/Tests/BytesCryptoTests/WycheproofTests.swift, `chaCha20Poly1305` -->

**Limits.** The block counter is 32 bits and block 0 is the key, so one message is at most 2³² − 1 blocks of 64 bytes
(`ChaCha20Poly1305.maximumMessageByteCount`: `UInt32.max × 64`, 274,877,906,880 bytes, about 256 GiB).
<!-- src: arithmetic, (2³² − 1) × 64, on `ChaCha20Poly1305.maximumMessageByteCount` and RFC 8439 §2.8 -->
 Past that the
counter would wrap to 0 and reuse the key block as keystream. The nonce rule is absolute: a (key, nonce) pair encrypts
one message, because a repeat gives the same keystream (§1.2) and the same (r, s) (§4.5).

**Open.** `ChaCha20Poly1305.open` has three paths, all with one outcome: a message whose tag does not match is left as it
was, and `open` throws `BytesError.mismatch`.

- Up to 192 bytes, block 0 and the keystream come from one four-block pass; the tag is checked, then the message is
  decrypted.
- Up to 511 bytes, the tag is checked first and the message is decrypted after.
- From 512 bytes on, ChaCha20 decrypts while Poly1305 reads the ciphertext in the same loop (CO §3.4's stitching); if the
  tag then fails, `open` XORs the same keystream in again, which restores the ciphertext (`if stitched {
  ChaCha20.xor(&message, …) }`). Another thread reading the buffer during the call could see plaintext, which the doc
  comment warns about.

**The two AEADs side by side.** Both meet the same interface (§4.7); they differ in everything under it.

| | AES-GCM (§4.1–4.3) | ChaCha20-Poly1305 |
|---|---|---|
| Key | 16, 24, or 32 bytes, expanded into round keys | 32 bytes, used as eight state words, no expansion |
| Keystream | AES in counter mode, 32-bit counter from J₀ + 1 | ChaCha20, 32-bit block counter from 1 |
| MAC field | GF(2¹²⁸), H = E(K, 0¹²⁸), fixed for the key | integers mod 2¹³⁰ − 5, (r, s) fresh per (key, nonce) |
| MAC work per 16 bytes | three carry-less multiplies (one Karatsuba product), and a reduction per eight blocks (§4.2) | four 128-bit and two 64-bit integer products |
| Instructions BytesCrypto uses | `aese`, `aesmc`, `pmull` (§8.2–8.3) | vector add, XOR, shift; scalar `mul`, `umulh` |
| Without crypto instructions | bitsliced AES, GHASH by integer products (§8.7) | the same code |
| Blocks in flight (long messages) | twelve (CTR), eight (GCM, stitched with GHASH) | eight, stitched with one Poly1305 chain |
| Nonce | 12 bytes | 12 bytes |
| Longest message | 2³⁶ − 32 bytes (`AESGCM.maximumMessageByteCount`) | (2³² − 1) × 64 bytes |
| A repeated nonce reveals | the XOR of the plaintexts, and H (forgeries for every message under the key) | the XOR of the plaintexts, and that nonce's (r, s) |
| Tag | 16 bytes | 16 bytes |

The side-channel posture follows from the operations. AES in software needs care (a table S-box leaks through the cache;
BytesCrypto's answers are the hardware instructions or bitslicing), while ChaCha20 and Poly1305 use only additions,
XORs, rotations, and multiplications by any build. On a CPU without AES instructions, ChaCha20-Poly1305 is the fast and
safe choice; on Apple silicon both have fast paths, in [CO §3.2](CRYPTO-OPTIMIZATION.md#32-aes-gcm-stitching-aggregated-ghash-and-the-short-path)
for AES-GCM and [CO §3.3](CRYPTO-OPTIMIZATION.md#33-chacha20-eight-blocks-across-lanes-and-the-three-short-paths)–3.4 for
ChaCha20-Poly1305.

### 4.7 The AEAD interface as a contract

`AESGCM` and `ChaCha20Poly1305` keep one contract, written down as the `package protocol AEAD`
(`Bytes/Sources/BytesCrypto/AEAD.swift`), through which the TLS record layer, HPKE, and the tests treat them alike.
Each rule below is in the sources:

| Rule | Where it is enforced |
|---|---|
| The nonce is 12 bytes | a precondition: `AESGCM.j0`, `ChaCha20Poly1305.nonceWords` (a wrong size traps) |
| The tag is 16 bytes | `seal` returns `InlineArray<16, UInt8>`; `open` throws `BytesError.invalidValue` for another size |
| Messages have a maximum length | `maximumMessageByteCount`: a precondition in `seal`, `.invalidValue` from `open` |
| Encryption is in place | `seal(_ message: inout MutableRawSpan, …)`: the plaintext is replaced by the ciphertext |
| A forgery changes nothing | `open` throws `BytesError.mismatch` and leaves the message as it was (checked first, or re-encrypted) |
| The tag comparison has no early exit | `constantTimeEquals(expected.span.bytes, tag)` in every `open` path |
| A nonce never repeats under a key | the caller's duty; TLS and HPKE derive each record's nonce as a base IV XORed with a 64-bit sequence number (`perMessageNonce`, internal: RFC 8446 §5.3, RFC 9180 §5.2) |

The last rule is the one the type system cannot check. `perMessageNonce` XORs the big-endian sequence number into the
nonce's last eight bytes, so consecutive records under one key get distinct nonces as long as the sequence number never
goes back; [§7.6](#76-tls-13-the-key-schedule-and-the-record-layer) shows where TLS keeps that promise, and
[CO §2.1](CRYPTO-OPTIMIZATION.md#21-aeads-aesgcm-and-chacha20poly1305) shows the calls.

## 5. Hashes, MACs, and key derivation

A hash function maps any message to a short digest that nobody can steer ([§1.3](#13-integrity-hashes-macs-aead)
defines the three resistances). This section builds the SHA-2 family from its compression function, shows SHA-256's
round in full with FIPS 180-2's worked example, and then layers on it the keyed constructions BytesCrypto implements:
HMAC, HKDF, PBKDF2, and scrypt. The code is `Bytes/Sources/BytesCrypto/SHA.swift`, `KeyDerivation.swift`, and
`Scrypt.swift`; the standards are FIPS 180-4 (<https://doi.org/10.6028/NIST.FIPS.180-4>), RFC 2104, 5869, 8018, and 7914.
The instructions behind the hardware rounds are [§8.4](#84-sha-instructions); the techniques that make them fast are
[CO §3.5–3.7](CRYPTO-OPTIMIZATION.md#35-sha-hardware-rounds-constants-and-the-register-assignment-limit).

### 5.1 The Merkle–Damgård construction

A **compression function** f takes a fixed-size chaining state and one fixed-size message block and returns a new state.
SHA-1 and SHA-2 extend it to any length by the **Merkle–Damgård construction**: pad the message to whole blocks, start
from a fixed initial state, and feed the blocks through f one at a time. The final state is the digest (or, for the
truncated variants, its first bytes).

```mermaid
flowchart LR
    IV["initial state H0"] --> F1["f"]
    M1["block 1"] --> F1
    F1 --> F2["f"]
    M2["block 2"] --> F2
    F2 --> F3["f"]
    M3["last block, padded"] --> F3
    F3 --> D["digest"]
```

**Padding** (FIPS 180-4 §5.1): append one 1 bit (the byte `0x80`), then zero bytes, then the message length in bits as a
big-endian integer, so that the total is a whole number of blocks. The length field is 8 bytes for the 64-byte-block
hashes and 16 bytes for the 128-byte ones. `HashBuffer.pad` writes exactly this, and compresses one extra block when
the `0x80` and the length do not fit in what is left. For SHA-256, a message of 55 bytes pads to one block (55 + 1 + 8 =
64); a message of 56 bytes needs two. The figure in §5.2 shows both. Padding with the length makes the encoding
suffix-free, which the security argument of the construction needs: no padded message is the end of another.

**Streaming.** Since f sees one block at a time, a hash can absorb a message in pieces of any size. `HashBuffer.absorb`
keeps a partial block and the total length, completes the partial block first, compresses every whole block straight
from the caller's bytes without copying, and keeps the rest for the next call.

**The family**, as BytesCrypto implements it (`HashFunction.blockByteCount` and `digestByteCount` on each type):

| Hash | Block | State | Rounds | Digest | Status |
|---|---|---|---|---|---|
| `SHA1` | 64 bytes | five 32-bit words | 80 | 20 bytes | collisions found; kept for HMAC-SHA1 and PBKDF2 where formats require it |
| `SHA224` | 64 bytes | eight 32-bit words | 64 | 28 bytes | SHA-256 with other initial values, truncated |
| `SHA256` | 64 bytes | eight 32-bit words | 64 | 32 bytes | |
| `SHA384` | 128 bytes | eight 64-bit words | 80 | 48 bytes | SHA-512 with other initial values, truncated |
| `SHA512` | 128 bytes | eight 64-bit words | 80 | 64 bytes | |

SHA-1 is broken for collision resistance: Stevens, Bursztein, Karpman, Albertini, and Markov published two different
PDF files with one SHA-1 digest ("The first collision for full SHA-1", CRYPTO 2017). The `SHA1` doc comment states why it
stays: HMAC's security does not rest on collision resistance, and WinZip AES and TOTP require HMAC-SHA1.

**Length extension.** The digest of a Merkle–Damgård hash is its whole final state. Anyone who knows H(m) and the length
of m can set the state to H(m), compute the padding m had, and continue hashing: they obtain H(m ‖ pad(m) ‖ m′) for any
m′ without knowing m. So H(key ‖ message) is not a MAC: an attacker who sees one tag can produce a valid tag for the
message followed by its padding and any suffix the attacker chooses. SHA-384, which reveals only 6 of its 8 state words, resists this; SHA-256 and SHA-512 do not.
A keyed hash needs a construction that hides the final state behind a second, keyed hash: HMAC (§5.3).

### 5.2 SHA-256: schedule, rounds, and SHA-512's pairing

SHA-256 (FIPS 180-4 §6.2) works on 32-bit words with all additions mod 2³². Its compression function has three parts.

**The message schedule.** The block's 64 bytes are 16 big-endian words W[0…15]. The schedule extends them to 64:

```text
W[t] = σ₁(W[t−2]) + W[t−7] + σ₀(W[t−15]) + W[t−16]          for t = 16 … 63
σ₀(x) = (x ⋙ 7) ⊕ (x ⋙ 18) ⊕ (x ≫ 3)
σ₁(x) = (x ⋙ 17) ⊕ (x ⋙ 19) ⊕ (x ≫ 10)
```

where ⋙ rotates right and ≫ shifts right. Each new word depends on words 2, 7, 15, and 16 positions back, so only the
last 16 are ever needed: `SHA256.compressPortably` keeps a 16-word circular buffer.

**The round.** Eight working variables a…h start as the chaining state. Round t computes

```text
Σ₁(e)       = (e ⋙ 6) ⊕ (e ⋙ 11) ⊕ (e ⋙ 25)
Ch(e, f, g) = (e ∧ f) ⊕ (¬e ∧ g)                 each bit of e chooses f's bit or g's
Σ₀(a)       = (a ⋙ 2) ⊕ (a ⋙ 13) ⊕ (a ⋙ 22)
Maj(a, b, c) = (a ∧ b) ⊕ (a ∧ c) ⊕ (b ∧ c)       each bit is the majority of three
T₁ = h + Σ₁(e) + Ch(e, f, g) + K[t] + W[t]
T₂ = Σ₀(a) + Maj(a, b, c)
(a, b, c, d, e, f, g, h) ← (T₁ + T₂, a, b, c, d + T₁, e, f, g)
```

K[0…63] are constants, the first 32 bits of the fractional parts of the cube roots of the first 64 primes
(`SHA256.roundConstants`). After 64 rounds, the eight variables are added to the chaining state.

**Renamed rounds.** Only two variables get new values in a round: the new a and the new e. The other six are the old
values moved one name over. Moving them costs six copies a round; unrolled code instead **renames** them, so round t + 1
calls the same round function with the arguments rotated. `SHA256.compressPortably` writes eight rounds at a time this
way: `round(a, b, c, &d, e, f, g, &h, …)` then `round(h, a, b, &c, d, e, f, &g, …)`, each changing only its `d` and `h`
parameters (the new e is d + T₁, and the new a lands in h's storage). After eight rounds the names are back where they
started.

**Worked: "abc"** (FIPS 180-2 App. B.1, which FIPS 180-4 replaced without the examples; NIST keeps them as "Examples with
Intermediate Values", <https://csrc.nist.gov/projects/cryptographic-standards-and-guidelines/example-values>). The
message is the three bytes `61 62 63`; padded, it is one block: `61 62 63 80`, 52 zero bytes, and the length `00 … 00 18`
(24 bits). W[0] = `0x61626380`, W[1…14] = 0, W[15] = `0x00000018`. After round 0, a = `0x5d6aebcd` and e = `0xfa2a4622`,
and the digest is

```text
ba7816bf 8f01cfea 414140de 5dae2223 b00361a3 96177a9c b410ff61 f20015ad
```

which `PrimitiveTests` checks against `SHA256.hash`. <!-- src: Bytes/Tests/BytesCryptoTests/PrimitiveTests.swift, the `SHA256.hash(abc…)` expectation -->

**SHA-1** in a paragraph: five words a…e, 80 rounds, a schedule W[t] = (W[t−3] ⊕ W[t−8] ⊕ W[t−14] ⊕ W[t−16]) ⋘ 1, and a
round function that changes every 20 rounds (choose, parity, majority, parity), each phase with its own constant. Its
round changes only two variables in place: e becomes the new a, and b is rotated by 30 bits (the new c). So BytesCrypto
renames five at a time (`SHA1.compressPortably`).

**SHA-512** (FIPS 180-4 §6.4) is SHA-256 widened: 64-bit words, 128-byte blocks, 80 rounds, 80 constants, a 16-byte length
field, and other rotation amounts (Σ₀: 28, 34, 39; Σ₁: 14, 18, 41; σ₀: 1, 8, ≫ 7; σ₁: 19, 61, ≫ 6, as in `SHA512Words`
and `SHA512Schedule`). SHA-384 is SHA-512 with eight other initial words, its digest the first six.

**The hardware rounds.** ARMv8 computes four SHA-256 rounds per instruction pair. `sha256h` takes the (a, b, c, d) and
(e, f, g, h) halves of the state, each in one vector register, and four words of W + K, and returns the new (a, b, c, d)
after four rounds; `sha256h2` takes the same inputs and returns the new (e, f, g, h). `sha256h` overwrites its first
operand, so the old (a, b, c, d) that `sha256h2` needs must be copied first. That copy is the `previous` in
`SHA256.compressWithInstructions`:

```swift
@inline(__always) func quad(_ w: SIMD4<UInt32>, _ c: SIMD4<UInt32>) {
    let wk = w &+ c
    let previous = abcd
    abcd = bytes_sha256h(abcd, efgh, wk)
    efgh = bytes_sha256h2(efgh, previous, wk)
}
```

`sha256su0` and `sha256su1` extend the schedule four words at a time: su0 adds σ₀ of the next four words, su1 adds
W[t − 7] and σ₁ of W[t − 2], two of which it has just made itself. Sixteen quads make the 64 rounds. The figure's
instruction view models both instructions from Arm's pseudocode and checks every quad against the plain rounds. Why the
copy costs cycles, and what BoringSSL does about it, is [CO §3.5](CRYPTO-OPTIMIZATION.md#35-sha-hardware-rounds-constants-and-the-register-assignment-limit).

**SHA-512's pairing.** The SHA-512 instructions (ARMv8.2) do **two** rounds per pair, on 128-bit vectors of two 64-bit
lanes, and the state must be arranged for them. BytesCrypto keeps it as four pairs, AB, CD, EF, GH (`SHA512Pairs`; A in
lane 0 of AB), and the schedule as eight pairs of words (`SHA512Window`). For rounds i and i + 1 (`SHA512Pairs.rounds`):

```text
kw  = (W[i] + K[i], W[i+1] + K[i+1])
sum = GH + (kw₁, kw₀)          lane 1 holds round i's h + K + W, lane 0 round i+1's g + K + W
fg  = (F, G),  de = (D, E)     each one `ext` of neighbouring pairs
t1  = sha512h(sum, fg, de)     the two rounds' T₁ values (round i's in lane 1)
AB′ = sha512h2(t1, CD, AB)     the new a and b
(AB, CD, EF, GH) ← (AB′, AB, CD + t1, EF)
```

The last line is the renaming again, done on pairs: after two rounds the old a and b are the new c and d, the old e and f
the new g and h, and the new e and f are the old c and d plus the two T₁ values. `sha512su0` and `sha512su1` extend the
schedule two words at a time from the pairs at j, j + 1, the pair straddling j + 9, and j + 14 (`SHA512Window.advance`;
the instructions' operand meaning is in the doc comments of `bytes_sha512h` and its neighbours in
`Bytes/Sources/CBytesCrypto/include/CBytesCrypto.h`). A port to another instruction set needs exactly this: which lane
holds which round, and that the state rotates by a pair every two rounds. The figure steps through all 40 pairs of a
block and checks each against two plain rounds. [§8.4](#84-sha-instructions) gives the instructions' latencies.

<!-- viz: cf-sha256 -->
Padding "abc" to one 64-byte block (hex):

```text
61 62 63 80 00 00 00 00 00 00 00 00 00 00 00 00
00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00
00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00
00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 18
```

The first rounds of SHA-256("abc"), state after each round (hex):

| round | a | b | c | d | e | f | g | h |
|---|---|---|---|---|---|---|---|---|
| start | 6a09e667 | bb67ae85 | 3c6ef372 | a54ff53a | 510e527f | 9b05688c | 1f83d9ab | 5be0cd19 |
| 0 | 5d6aebcd | 6a09e667 | bb67ae85 | 3c6ef372 | fa2a4622 | 510e527f | 9b05688c | 1f83d9ab |
| 1 | 5a6ad9ad | 5d6aebcd | 6a09e667 | bb67ae85 | 78ce7989 | fa2a4622 | 510e527f | 9b05688c |
| 2 | c8c347a7 | 5a6ad9ad | 5d6aebcd | 6a09e667 | f92939eb | 78ce7989 | fa2a4622 | 510e527f |
| 3 | d550f666 | c8c347a7 | 5a6ad9ad | 5d6aebcd | 24e00850 | f92939eb | 78ce7989 | fa2a4622 |

One quad in instructions (`SHA256.compressWithInstructions`): `wk = w0 + c0`; `previous = abcd`; `abcd = sha256h(abcd,
efgh, wk)`; `efgh = sha256h2(efgh, previous, wk)`; `w0 = sha256su1(sha256su0(w0, w1), w2, w3)`. After quad 0 on "abc",
abcd = (d550f666, c8c347a7, 5a6ad9ad, 5d6aebcd) and efgh = (24e00850, f92939eb, 78ce7989, fa2a4622): the state after
round 3 above.
<!-- /viz -->

### 5.3 HMAC

HMAC (RFC 2104, <https://www.rfc-editor.org/rfc/rfc2104>, §2) turns any of these hashes into a MAC:

```text
HMAC(K, m) = H((K′ ⊕ opad) ‖ H((K′ ⊕ ipad) ‖ m))
```

K′ is the key padded with zeros to the hash's block size, or, if the key is longer than a block, the key's digest padded
the same way. ipad is the byte `0x36` repeated and opad the byte `0x5c` repeated, a block each. The inner hash absorbs
the message; the outer hash absorbs only the inner digest, so the attacker never sees a state they could extend: the
final state belongs to a hash whose input began with a secret block. HMAC's proof needs the compression function to
behave like a pseudorandom function when keyed through its chaining input, a weaker assumption than collision resistance,
which is why HMAC-SHA1 is still sound.

```mermaid
flowchart LR
    K["K′ ⊕ ipad"] --> I["inner hash"]
    M["message"] --> I
    I --> D["inner digest"]
    O["K′ ⊕ opad"] --> OH["outer hash"]
    D --> OH
    OH --> T["HMAC"]
```

**Keyed states.** The first block of each hash depends only on the key, so its compression can be done once.
`HMAC.init(key:)` absorbs K′ ⊕ ipad into a hash value `inner` and K′ ⊕ opad into `outer`, then wipes the padded key with
`secureZero` (a store the optimizer must keep; [§9.2](#92-techniques)). A keyed `HMAC` is a plain value of two hash
states, so copying it copies the key setup. For SHA-256 and a message shorter than 56 bytes, one MAC costs four
compressions when the key is set up for it (the ipad block, the message's block, the opad block, the inner digest's
block) and two when a keyed `HMAC` made earlier is copied (arithmetic on `HMAC.init` and `finalize`). HKDF, PBKDF2, and
RFC 6979's nonce generator all copy keyed states this way; [CO §3.6](CRYPTO-OPTIMIZATION.md#36-hmac-hkdf-pbkdf2-reuse-the-keyed-state)
measures it.

### 5.4 HKDF

A Diffie–Hellman shared secret (§6.6) is a good secret and a bad key: it is a point coordinate, not uniformly random
bits, and it is one value where a protocol needs several keys. HKDF (RFC 5869, <https://www.rfc-editor.org/rfc/rfc5869>)
fixes both in two steps:

- **Extract** (§2.2): PRK = HMAC(salt, IKM). The input keying material is concentrated into one pseudorandom key the
  size of a digest. The salt is optional; an empty salt is a digest's worth of zeros, which is what HMAC's zero padding
  of an empty key gives (`HKDF.extract`).
- **Expand** (§2.3): T(1) = HMAC(PRK, info ‖ `0x01`), T(i) = HMAC(PRK, T(i − 1) ‖ info ‖ i), and the output is T(1) ‖
  T(2) ‖ … cut to the length wanted. The counter is one byte, so at most 255 digests come out (a precondition in
  `HKDF.Expander.expand`). The info string binds each output to its use: two keys expanded with different info are
  independent.

```mermaid
flowchart LR
    S["salt"] --> E["Extract: HMAC(salt, IKM)"]
    I["IKM (shared secret)"] --> E
    E --> P["PRK"]
    P --> X1["Expand: info = key label"]
    P --> X2["Expand: info = IV label"]
    X1 --> K["key"]
    X2 --> V["IV"]
```

Two steps keep two jobs apart: extract makes a uniform key from a nonuniform secret, expand stretches a uniform key into
as many as needed. A protocol whose secret is already uniform, as TLS 1.3's traffic secrets are, calls expand alone.
`HKDF.Expander` keys the HMAC with the PRK once and copies it for each output (two compressions saved per output, §5.3).
TLS 1.3's `HKDF-Expand-Label` and HPKE's labeled extract and expand are layered on these two calls
([§7.4](#74-hpke-rfc-9180-base-mode), [§7.6](#76-tls-13-the-key-schedule-and-the-record-layer)).

### 5.5 PBKDF2

A password is a weak secret: an attacker who has a password's verifier, or a file encrypted under it, can try candidates
offline, as fast as the hardware runs. A **password hash** cannot add entropy; it makes each guess expensive. PBKDF2
(RFC 8018, <https://www.rfc-editor.org/rfc/rfc8018>, §5.2) does it by iteration:

```text
U₁ = HMAC(P, S ‖ INT(i))         INT(i): the block index i as 4 big-endian bytes
U_j = HMAC(P, U_{j−1})           for j = 2 … c
T_i = U₁ ⊕ U₂ ⊕ … ⊕ U_c
key = T₁ ‖ T₂ ‖ …                cut to the length wanted
```

c is the **iteration count**, and each output block of a digest's size costs c HMACs. The salt S makes each user's
computation different, so one precomputed table cannot attack many passwords. With the keyed states of §5.3, an
iteration whose U fits one block costs two compressions (`PBKDF2.deriveKey` copies `keyed` for every U).

WinZip AES uses PBKDF2-HMAC-SHA1 with 1,000 iterations and 66 bytes of output for AES-256 (an encryption key, a MAC key,
and a 2-byte verifier), which is four SHA-1 output blocks. <!-- src: CryptoComparison/RESULTS.md "Left open after the 2026-11-28 and 2026-11-29 rounds", PBKDF2 ("WinZip AES-256's 66 bytes: 4 SHA-1 blocks"); KeyDerivation.swift, the `PBKDF2` doc comment (1,000 iterations) --> At two compressions an iteration that is
8,000 SHA-1 compressions per password (arithmetic on those two numbers).

PBKDF2's weakness is its size. Its state is two hash states and a digest, a few hundred bytes, so a GPU or an ASIC runs
thousands of guesses side by side, each in its own tiny core. Iteration multiplies the defender's and the attacker's cost
alike, and the attacker's hardware is built for exactly this. scrypt changes what each guess costs.

### 5.6 scrypt

scrypt (Percival, "Stronger key derivation via sequential memory-hard functions", BSDCan 2009; RFC 7914,
<https://www.rfc-editor.org/rfc/rfc7914>) makes each guess need a large amount of memory for its whole run. Its
parameters are N (the cost, a power of two), r (the block size, in units of 128 bytes), and p (the parallelism). It has
four stages (RFC 7914 §6, `Scrypt.deriveKey`):

```mermaid
flowchart LR
    P["password, salt"] --> K1["PBKDF2-HMAC-SHA256, 1 iteration"]
    K1 --> B["p blocks of 128·r bytes"]
    B --> F["ROMix phase 1: fill V with N BlockMix steps"]
    F --> R["ROMix phase 2: N reads of V at data-chosen j"]
    R --> K2["PBKDF2-HMAC-SHA256, 1 iteration, salt = the blocks"]
    K2 --> D["derived key"]
```

**ROMix** (RFC 7914 §5) runs on one block X of 128·r bytes:

```text
for i = 0 … N−1:   V[i] = X;  X = BlockMix(X)                   phase 1: fill the table
for i = 0 … N−1:   j = Integerify(X) mod N;  X = BlockMix(X ⊕ V[j])  phase 2: read it back
```

Integerify(X) reads the first 8 bytes of X's last 64-byte block as a little-endian integer. The table V holds N blocks,
N·128·r bytes: 16 MiB for N = 2¹⁴ and r = 8 (the `Scrypt` doc comment). `Scrypt.romix` keeps V and the two working
blocks in one scratch region, and phase 2 alternates X and Y two reads at a time.

**BlockMix** (RFC 7914 §4) splits its input into 2r blocks of 64 bytes, B₀…B₂ᵣ₋₁, and chains them through Salsa20/8:

```text
X = B₂ᵣ₋₁
for i = 0 … 2r−1:   X = Salsa20/8(X ⊕ Bᵢ);  Yᵢ = X
output = Y₀ ‖ Y₂ ‖ … ‖ Y₂ᵣ₋₂ ‖ Y₁ ‖ Y₃ ‖ … ‖ Y₂ᵣ₋₁
```

Each Salsa20/8 call starts from the one before, so a BlockMix is one dependency chain, and ROMix is a chain of 2N of
those. That is the property [CO §3.7](CRYPTO-OPTIMIZATION.md#37-scrypt-memory-and-a-chain-that-stays-scalar) and
[§8.5](#85-neon-for-arx-chacha20-across-lanes) build on: there is nothing to put in parallel lanes inside one ROMix.

**Salsa20/8** (RFC 7914 §3) is ChaCha20's predecessor reduced to eight rounds: 16 words, a column round and a row round
per double round, four double rounds, then the input added back. Its quarter round has a different shape: each step adds
two words, rotates the sum, and XORs it into a third (`x4 ^= rotate(x0 &+ x12, 7)` in `SalsaState.salsa20_8`), with the
rotations 7, 9, 13, and 18 where ChaCha20 uses 16, 12, 8, and 7.

**Why the memory cannot be skipped.** An attacker who wants to run ROMix with less memory can keep only every k-th entry
of V, V[0], V[k], V[2k], …: N/k blocks instead of N. Phase 1 costs the same N BlockMix calls (every entry is still
computed, most are thrown away). In phase 2, a read of V[j] for a j that was not stored recomputes it from the stored
entry below, V[j − (j mod k)], with j mod k BlockMix calls. The indices j come from the data, so they are spread evenly,
and j mod k averages (k − 1)/2:

```text
memory  = N/k blocks
work    = N (phase 1) + N (phase 2) + N·(k − 1)/2 (recomputation)  ≈  N·(k + 3)/2 BlockMix calls
```

Memory falls by k and phase 2's work grows by about (k + 1)/2: the product of memory and time stays of the order of N² whatever k is.
An attacker can trade memory for time; they cannot avoid paying for one of them. (Percival argued this for an attacker
that stores whole blocks; Alwen, Chen, Pietrzak, Reyzin, and Tessaro proved scrypt's cumulative memory cost is of the
order of N² for any attacker, "Scrypt is Maximally Memory-Hard", EUROCRYPT 2017.) On a GPU, memory is the scarce resource per guess, which is what scrypt charges for.
The figure runs ROMix for real at N = 16, recomputes the missing entries, and checks each against the stored value.

**Not constant time, by design.** Phase 2 reads V at an index derived from the password: an attacker who shares the
CPU's caches can learn which lines were touched and, from that, something about the password. Every scrypt has this
property (the `Scrypt` doc comment says so; [§9.4](#94-what-is-deliberately-variable-time) lists it with the other
deliberate exceptions). Argon2 (RFC 9106, <https://www.rfc-editor.org/rfc/rfc9106>), which BytesCrypto does not
implement, splits the difference: Argon2id "works as Argon2i for the first half of the first pass over the memory and
as Argon2d for the rest" (§1), that is, with data-independent addressing first and data-dependent addressing after
(§3.4.1.3).

<!-- viz: cf-romix -->
scrypt with password "", salt "", N = 16, r = 1, p = 1 (RFC 7914 §12's first vector). Phase 2's 16 reads choose j = 4,
2, 5, 7, 9, 1, 7, 2, 13, 2, 11, 10, 10, 15, 13, 2. Keeping every k-th entry of V:

| k | memory (blocks of 128 bytes) | BlockMix calls for these reads | on average, 2N + N(k − 1)/2 |
|---|---|---|---|
| 1 | 16 | 32 | 32 |
| 2 | 8 | 41 | 40 |
| 4 | 4 | 61 | 56 |
| 8 | 2 | 89 | 88 |

The derived key is `77 d6 57 62 38 65 7b 20 3b 19 ca 42 c1 8a 04 97 f1 6b 48 44 e3 07 4a e8 df df fa 3f ed e2 14 42 fc
d0 06 9d ed 09 48 f8 32 6a 75 3a 0f c8 1f 17 e8 d3 e0 fb 2e 0d 36 28 cf 35 e2 0c 38 d1 89 06`, the RFC's.
<!-- /viz -->

## 6. Elliptic curves

Elliptic curves give public-key cryptography with short keys: a 256-bit curve key resists the best known attack about as
well as a 3,072-bit RSA key (NIST SP 800-57 Part 1, Table 2). This section builds the group of points on a curve from the
group and field vocabulary of [§2.1](#21-modular-arithmetic-groups-and-fields), shows the two curves BytesCrypto
implements, P-256 and P-384, then the coordinates and scalar-multiplication algorithms it uses and why, and ends with
ECDH and ECDSA with RFC 6979's nonces. The code is `Bytes/Sources/BytesCrypto/ECCurve.swift` (curves, points, scalar
multiplication), `ECKeys.swift` (keys, ECDH, verification), `ECDSASigning.swift`, `NISTCurves.swift` (the public `P256`
and `P384`), and the fields in `P256Field.swift` and `ECField.swift`. The standards are SEC 1 version 2
(<https://www.secg.org/sec1-v2.pdf>), FIPS 186-5 (<https://doi.org/10.6028/NIST.FIPS.186-5>) with the curve parameters
in NIST SP 800-186 (<https://doi.org/10.6028/NIST.SP.800-186>), and RFC 6979.

### 6.1 The group law

An **elliptic curve** over the field GF(p) (p a prime above 3) is the set of points (x, y) with x and y in GF(p) that
satisfy an equation in **short Weierstrass form**

```text
y² = x³ + a·x + b        with 4a³ + 27b² ≢ 0 (mod p)
```

together with one extra point, the **point at infinity** ∞. The condition on a and b rules out curves with a cusp or a
self-intersection. Both NIST curves have a = −3.

**Adding points.** Over the real numbers the rule is geometric: the line through P and Q meets the curve in a third
point; reflect it across the x-axis to get P + Q. To double P, use the tangent at P. Over GF(p) there is no picture, but
the same algebra works, with division meaning multiplication by an inverse mod p:

```text
P + Q, P ≠ ±Q:   λ = (y₂ − y₁) / (x₂ − x₁)             the chord's slope
P + P, y₁ ≠ 0:   λ = (3x₁² + a) / (2y₁)                 the tangent's slope
then              x₃ = λ² − x₁ − x₂
                  y₃ = λ·(x₁ − x₃) − y₁
```

The special cases complete the rule: −(x, y) = (x, −y); P + (−P) = ∞ (the line is vertical); P + ∞ = P; and a point with
y = 0 is its own negative, so its double is ∞. With this operation the points form an abelian **group** with identity ∞.
(Associativity is the hard part of the proof; it is in any textbook, for instance Washington, *Elliptic Curves: Number
Theory and Cryptography*.)

**Worked example.** Take p = 17, a = −3, b = 3: y² = x³ − 3x + 3 mod 17. Testing every x from 0 to 16 for a square root
gives 22 points, and with ∞ the group has 23 elements. Take P = (1, 1) (1³ − 3 + 3 = 1 = 1²). Doubling:

```text
λ  = (3·1² − 3) / (2·1) = 0 / 2 = 0
x₃ = 0² − 1 − 1 = −2 ≡ 15
y₃ = 0·(1 − 15) − 1 = −1 ≡ 16          so 2P = (15, 16)
```

Check: 15³ − 3·15 + 3 = 3,333 = 196·17 + 1, and 16² = 256 = 15·17 + 1. Both sides are 1 mod 17, so (15, 16) is on the
curve. Adding P and 2P:

```text
λ  = (16 − 1) / (15 − 1) = 15 / 14 = 15·14⁻¹ = 15·11 = 165 ≡ 12     (14·11 = 154 = 9·17 + 1)
x₃ = 12² − 1 − 15 = 128 ≡ 9
y₃ = 12·(1 − 9) − 1 = −97 ≡ 5          so 3P = (9, 5)
```

and 9³ − 27 + 3 = 705 = 41·17 + 8, while 5² = 25 = 17 + 8. The figure below computes any sum on this curve and two others.

**Order.** The number of points, ∞ included, is the group's **order** n. The **order of a point** P is the smallest k > 0
with k·P = ∞, where k·P means P added to itself k times; it divides n (Lagrange's theorem). On the curve above n = 23 is
prime, so every point other than ∞ has order 23 and generates the whole group: the group is cyclic. Hasse's theorem bounds
n within 2√p of p + 1, so a 256-bit p gives a 256-bit n.

**The hard problem.** Given P and Q = k·P, finding k is the **elliptic-curve discrete logarithm problem**. Computing k·P
from k is fast (§6.4: a few hundred group operations for 256-bit k), but the best known algorithms for the inverse on a
well-chosen curve, Pollard's rho and its relatives, take about √n group operations, about 2¹²⁸ for P-256. Unlike the
discrete logarithm mod p of §2.1, there is no faster index-calculus attack known for these curves, which is why 256-bit
curve keys suffice.

**Small curves misbehave.** A toy curve shows the arithmetic but can hide a property that matters. Searching every
a = −3 curve for p in {17, 23, 97} by brute force (a Node probe written for this document) finds that most have composite
order: of the 21 such curves over GF(23), 4 have prime order. <!-- src: probe probes/cf-b/curves.mjs in ~/Scratch/crypto-docs.noindex (node), its p = 23 lines: 21 curves with 4a³ + 27b² ≢ 0, prime order for b = 1, 8, 15, 20 --> On y² = x³ − 3x + 4 over GF(23), n = 30, and its points have orders 2, 3, 5,
6, 10, 15, and 30. A point of order 5 generates a subgroup of 5 elements. If a protocol multiplies such a point by a
secret d, the result reveals d mod 5 to anyone who tries the five possibilities: an **invalid-curve** or **small-subgroup
attack**, which is why a public key must be checked. P-256 and P-384 have prime order n and **cofactor** 1 (the cofactor is
the curve's order divided by the generator's), so every point on the curve except ∞ generates the whole group, and the
only checks a public key needs are that it is not ∞, its coordinates are below p, and it lies on the curve (SEC 1
§3.2.2.1, with cofactor 1). BytesCrypto's parsing does all three: `AffinePoint(x963:)` rejects the identity's encoding,
the field's `init(bigEndian:)` rejects a coordinate of p or more, and `AffinePoint(validatingX:y:)` checks the equation;
the `ECCurve.swift` header states why that is enough. Curves with a cofactor
(Curve25519 has 8) need more care; X25519 handles it by clamping the scalar to a multiple of the cofactor, which
BytesCrypto, having no X25519, does not need.

<!-- viz: cf-ec-group -->
On y² = x³ − 3x + 3 over GF(17) (order 23, prime), the multiples of P = (1, 1):

| k | k·P | k | k·P |
|---|---|---|---|
| 1 | (1, 1) | 2 | (15, 16) |
| 3 | (9, 5) | 4 | (3, 15) |
| 11 | (10, 2) | 12 | (10, 15) |
| 22 | (1, 16) | 23 | ∞ |

The two slopes: chord λ = (y₂ − y₁)/(x₂ − x₁), tangent λ = (3x₁² + a)/(2y₁), both mod p; then x₃ = λ² − x₁ − x₂ and y₃ =
λ(x₁ − x₃) − y₁. The curves in the figure: p = 17, b = 3 (order 23); p = 23, b = 8 (order 31); p = 23, b = 4 (order 30:
point orders 2, 3, 5, 6, 10, 15, 30); p = 97, b = 6 (order 107); p = 97, b = 15 (order 91 = 7 · 13).
<!-- /viz -->

### 6.2 P-256 and P-384

The two curves BytesCrypto implements are NIST's P-256 (also secp256r1, prime256v1) and P-384 (secp384r1), with
parameters from SP 800-186:

| | P-256 | P-384 |
|---|---|---|
| p | 2²⁵⁶ − 2²²⁴ + 2¹⁹² + 2⁹⁶ − 1 | 2³⁸⁴ − 2¹²⁸ − 2⁹⁶ + 2³² − 1 |
| a | −3 | −3 |
| order n | prime, 256 bits | prime, 384 bits |
| cofactor | 1 | 1 |
| field element, scalar | 32 bytes (4 limbs) | 48 bytes (6 limbs) |
| ECDSA hash (`PrimeCurve.Hash`) | SHA-256 | SHA-384 |
| field type | `P256Field` | `Residue<6, P384FieldModulus>` |

Both primes are sums and differences of powers of two (**generalized Mersenne primes**), which makes reduction cheap
([§2.3](#23-montgomery-form) shows P-256's reduction rounds). The constants b, G, and n are in `ECCurve.swift`
(`P256Curve`, `P384Curve`, and the moduli, with b and G stored in Montgomery form).

**Why a = −3.** In the doubling formula the numerator 3X² + a·Z⁴ (in the Jacobian coordinates of §6.3) becomes 3(X² −
Z⁴) = 3(X − Z²)(X + Z²): one multiplication of two cheap sums replaces the squarings X² and (Z²)² and the multiplication
by a. That is
the `product = (x - delta) * (x + delta)` line in `JacobianPoint.doubled`.

**Keys.** A private key is an integer d in [1, n − 1]; its public key is the point Q = d·G, where G is the curve's
fixed **generator** (base point). Recovering d from Q is the discrete logarithm problem. The encodings BytesCrypto reads
and writes (`P256.PublicKey` and `P256.PrivateKey` in `NISTCurves.swift`):

| Form | Bytes (P-256 / P-384) | Initializer and property |
|---|---|---|
| X9.63 uncompressed: `04` ‖ x ‖ y (SEC 1 §2.3.3) | 65 / 97 | `init(x963Representation:)`, `x963Representation` |
| compressed: `02` or `03` (y's parity) ‖ x | 33 / 49 | `init(compressedRepresentation:)`, `compressedRepresentation` |
| SubjectPublicKeyInfo DER, PEM "PUBLIC KEY" | | `init(derRepresentation:)`, `init(pemRepresentation:)` |
| private: d big-endian | 32 / 48 | `PrivateKey(rawRepresentation:)` |
| private: `04` ‖ x ‖ y ‖ d | 97 / 145 | `PrivateKey(x963Representation:)` |
| private: SEC 1 ECPrivateKey or PKCS #8, DER or PEM | | `PrivateKey(derRepresentation:)`, `PrivateKey(pemRepresentation:)` |

**Decompression** recovers y from x: compute y² = x³ − 3x + b and take a square root. Both primes are 3 mod 4, so a square
root of a square c is c^((p+1)/4) (if r = c^((p+1)/4), then r² = c^((p+1)/2) = c · c^((p−1)/2) = c, since c^((p−1)/2) = 1
for a nonzero square: Euler's criterion). `AffinePoint(x:yIsOdd:)` raises to `squareRootExponent`, checks that the
result squares back to y² (if not, x is not on the curve), and picks the root with the requested parity.

### 6.3 Coordinates: affine, projective, Jacobian

The formulas of §6.1 divide once per addition, and a division mod p is an inversion: by Fermat's a^(p−2) about 270 field
multiplications for P-256 (§6.5), against one for a multiplication. A scalar multiplication does hundreds of additions,
so working in **affine** coordinates (x, y) would spend almost all its time inverting.

**Projective coordinates** defer the division. A point is stored as three numbers whose ratios give x and y, and the
formulas only multiply. BytesCrypto uses **Jacobian** coordinates (X : Y : Z) with x = X/Z² and y = Y/Z³ (`JacobianPoint`);
Z = 0 represents ∞. Any nonzero Z represents the same point, so the formulas never normalize, and one inversion at the
end (x = X·(Z⁻¹)²) returns to affine form (`JacobianPoint.affineX`). The costs, in field multiplications M and squarings
S, from the Explicit-Formulas Database (<https://hyperelliptic.org/EFD/g1p/auto-shortw-jacobian-3.html>) and counted in
the code:

| Operation | Formula | Cost | BytesCrypto |
|---|---|---|---|
| doubling | dbl-2001-b (a = −3) | 3M + 5S | `JacobianPoint.doubled` |
| addition, both Jacobian | add-2007-bl | 11M + 5S | `+` (branches), `addingReportingDoubling` (masks) |
| **mixed addition**: the second point affine (Z = 1) | madd-2007-bl | 7M + 4S | `adding(_:)` (branches), `addingAffine` (masks) |

Mixed addition is why tables of precomputed points are stored in affine form: Z = 1 drops four multiplications and a squaring from
every addition that reads one.

**Complete formulas, and why BytesCrypto does not use them.** These formulas have **special cases**: adding a point to
itself (the chord formula divides by x₂ − x₁ = 0; the doubling formula is needed), adding a point to its negative, and
adding ∞. Code that branches on them leaks, through timing, whether a case occurred, and the case depends on the secret
scalar. Renes, Costello, and Batina's **complete** formulas ("Complete addition formulas for prime order elliptic
curves", EUROCRYPT 2016) have no special cases at all, so they are branch-free by construction, and BytesCrypto's first
version used them. They cost more: a doubling is 8M + 3S against Jacobian's 3M + 5S (the `ECCurve.swift` header). The
current code uses Jacobian formulas and handles each special case by computing every candidate and choosing with masks
(§9.2). Moving the constant-time ladder from complete projective formulas to Jacobian coordinates with masked special
cases removed 28% of P-256 ECDH's instructions, 1,138 K → 820 K per operation, M3 Ultra. <!-- src: Bytes/Benchmarks/RESULTS-ecc.md "Optimization log", rows v1 and v6, P-256 ECDH (instructions, thousands); "What worked, what didn't", first bullet; M3 Ultra per Bytes/Benchmarks/RESULTS.md's machine note --> The log's steps between v1 and v6 that touched ECDH were reverted, so the 28% is the change of formulas
and ladder (then 4-bit unsigned windows; the current ladder's 5-bit Booth windows came later).

**Which special cases can occur.** Masking every case would still cost the work of computing each. The code instead
proves which cases are possible for its scalars and computes only those (the doc comment on `JacobianPoint.multiply`).
The ladder of §6.4 processes k in signed 5-bit windows from the top; before window j's addition, the accumulator holds
32k′·P, where k′ is the value of the digits above window j, and the addition adds the table entry d·P with |d| ≤ 16. The
cases:

- **The accumulator is ∞**: while all windows so far were zero (k′ = 0). Possible; resolved by selecting the entry as the
  result.
- **The digit is 0**: possible; the accumulator is kept by selection.
- **The accumulator equals ±(the entry)**: this needs 32k′ ≡ ±d (mod n). For every window but the last, |32k′| is below
  2^(bits − 3), far below n, and |d| ≤ 16, so the congruence is an equality of small integers, which holds only for k′ =
  0: the first case again.
- **In the last window** (j = 0), 32k′ = k − d. Equal points need k ≡ 2d (mod n). A positive d and k < n would make k = 2d
  ≤ 32, but then the last window's digit is not d. For d < 0, write d = −m with 1 ≤ m ≤ 16: k = n − 2m, and a negative
  last digit is t − 32 for k's low five bits t, so t = (n − 2m) mod 32 = 32 − m, which requires m ≡ n (mod 32). P-256's n
  ends in the byte `0x51`, so n mod 32 = 17; P-384's ends in `0x73`, so n mod 32 = 19. Neither is in 1…16, so equal points
  never meet. Opposite points need k ≡ 0 (mod n), excluded by k in [1, n − 1].

This is a proved non-case, not a tested one: the tests cannot reach it because no scalar does. The code still computes the
doubling in the last window and selects it by mask (one doubling per ECDH, which the doc comment puts at 0.2%), so the
ladder stays correct for a curve whose order would allow the case. <!-- src: ECCurve.swift, the doc comment on `JacobianPoint.multiply` ("one doubling an ECDH, 0.2%") -->
The comb for k·G (§6.4) rules out the special cases below its top window by size; for the top window the doc comment on
`JacobianPoint.multiplyGenerator` reports an exhaustive check for P-256 (no k gives equal points there), which is a
search, not a proof, and the doubling is computed and selected there too.

### 6.4 Scalar multiplication

Every operation in this section is a **scalar multiplication** k·P: public keys (d·G), ECDH (d·Q), signing (k·G for the
nonce k), verification (u₁·G + u₂·Q). The algorithms differ in how they write k, and the choice depends on whether k is
secret and whether P is fixed.

**Double-and-add.** Read k's bits from the top; double the accumulator for every bit and add P for every 1 bit. For a
256-bit k that is 255 doublings and about 128 additions. It branches on every bit of k, and the additions happen only at
1 bits, so its timing and its sequence of operations reveal k: unusable for secrets.

**Fixed windows.** Read k w bits at a time: w doublings, then one addition of the table entry for the window's value,
from a table 0·P … (2ʷ − 1)·P made once. The sequence of operations no longer depends on k (always w doublings and one
addition per window), but the table index does, and §9.2's rule is that a secret must not choose a memory address. The
answer is to read every entry and keep the right one with masks, so the table's size is a cost paid on every window.

**Signed windows (Booth recoding).** Negating a point costs one field negation (y → −y), so a table of 1·P … 16·P serves
digits −16 … 16. Recoding k into signed digits halves the table for the same window width. BytesCrypto's ladder,
`JacobianPoint.multiply`, uses BoringSSL's `booth_recode_w5`: window j looks at the six bits 5j − 1 … 5j + 4 of k (bit −1 is
0), and a value v of those six bits gives the digit ⌈v/2⌉ for v < 32 and −⌈(63 − v)/2⌉ for v ≥ 32. Written as a sum,
digit j = b₅ⱼ₋₁ + b₅ⱼ + 2b₅ⱼ₊₁ + 4b₅ⱼ₊₂ + 8b₅ⱼ₊₃ − 16b₅ⱼ₊₄, and the sum over windows of digitⱼ·32ʲ telescopes to k (the
figure checks it for any k you type). P-256 has 52 windows ((256 + 5)/5, rounded down), P-384 77. Each window is five
doublings, a masked scan of all 16 table entries, a masked negation, and one addition; the top window skips its
doublings.

**NAF.** A **non-adjacent form** writes k with digits that are odd or zero, with every nonzero digit followed by at least
w zeros. Fewer nonzero digits means fewer additions: in the code's convention below, about one digit in w + 2 is
nonzero. NAFs vary in length and position by k, so they are for public scalars only.

**NAF widths: one convention, stated once.** Two conventions exist. BytesCrypto follows BoringSSL and calls a NAF with
digits below 2ʷ in magnitude "width w" (`nonAdjacentForm`: digits in (−2ʷ, 2ʷ)); textbooks such as Hankerson, Menezes, and
Vanstone's *Guide to Elliptic Curve Cryptography* call the same NAF width w + 1. In this document, as in the code:

- **width 7** means |d| ≤ 127, odd: the table holds **64** odd multiples G, 3G, …, 127G (`ECGeneratorTables.oddMultiples`,
  `ECVerification.generatorWidth`);
- **width 4** means |d| ≤ 15, odd: **8** odd multiples Q, 3Q, …, 15Q (`ECVerification.pointWidth`, the `qTable` built in
  `linearCombination`).

`nonAdjacentForm` slides a window of w + 1 bits up k, and when the window is odd it emits a digit: the window's value if
bit w is clear, or the window's value minus 2^(w+1) (a negative digit) if it is set. BoringSSL's `ec_compute_wNAF` adds one
modification that BytesCrypto copies: near the top (when the index plus w + 1 reaches the scalar's bit count) a window
with bit w set emits the positive digit `window & (mask >> 1)` instead, so the recoding never carries a digit past the
scalar's length.

```swift
if window & 1 != 0 {
    if window & bit != 0 {
        digit = index &+ w &+ 1 >= bits ? window & (mask &>> 1) : window &- nextBit
    } else {
        digit = window
    }
    window &-= digit
}
```

**Shamir's trick.** Verification needs u₁·G + u₂·Q. Two scalar multiplications would double twice as often; Shamir's
trick shares one chain of doublings and adds from either table where either NAF has a digit (`ECVerification.linearCombination`).
G's table is a literal (64 affine points in `ECGeneratorTables.swift`, so mixed additions); Q's is computed per
verification (one doubling and seven additions, Jacobian).

**The fixed-base comb.** When P is the fixed generator G, more precomputation pays: P-256's comb stores, for each of 37
windows of 7 bits, the 64 multiples 1·2⁷ⁱG … 64·2⁷ⁱG in affine form (37 × 64 = 2,368 points, literal tables generated by
`Benchmarks/CryptoTables` into `ECGeneratorTables.swift`). Window i's signed digit d (Booth's recoding again, 7 bits, |d| ≤
64, `combBits`) selects |d|·2⁷ⁱG from window i's own table, so k·G = Σ dᵢ·2⁷ⁱ·G is 37 mixed additions and **no doublings between windows**
(`JacobianPoint.multiplyGenerator`); one defensive doubling is computed and selected in the last window. Each selection scans all 64 entries under a mask, with NEON compare-and-mask
instructions ([CO §3.8](CRYPTO-OPTIMIZATION.md#38-p-256-a-field-in-c-a-comb-masked-selection-signed-windows)). P-384 has
no comb (`generatorComb` is `[]`) and computes k·G with the ladder.

**Counts for P-256**, per operation, from the code's constants (the figure computes them for any k):

| Operation | Method | Point operations | Field products (M + S) |
|---|---|---|---|
| ECDH, d·Q | Booth, 5-bit, 52 windows | table: 8 doublings + 7 additions; ladder: 255 doublings + 52 additions, + 1 doubling selected in the last window | 264 × 8 + 59 × 16 = 3,056 |
| public key d·G, signing k·G | comb, 37 windows of 7 bits | 37 mixed additions, + 1 doubling selected in the last window | 37 × 11 + 8 = 415 |
| verification u₁·G + u₂·Q | Shamir, NAF width 7 and 4 | up to 256 doublings; about 257/9 ≈ 29 mixed and 257/6 ≈ 43 full additions on average; Q's table: 1 doubling + 7 additions | about 257 × 8 + 29 × 11 + 50 × 16 ≈ 3,180 |

(Field products are arithmetic on the formula costs, counting a squaring as a product; the verification row is an
average, from one nonzero digit in w + 2. Every row adds one field inversion at the end, §6.5.) The comb's 415 field
products against the ladder's 3,056 are why deriving a public key and signing are several times cheaper than ECDH.
`CryptoTiming`'s instruction counts on an idle M1 Max moved in the same direction when the comb and the other curve
work of the plan's phase 3 went in: public key 817 K → 133 K instructions, signing 890 K → 206 K, ECDH 816 K → 513 K,
verification 828 K → 572 K. <!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 3, the curves", the CryptoTiming before/after table (instructions per operation); M1 Max per that file's header and "Method" ("one interleaved run, idle M1 Max") --> Those changes include the field's own speed-ups, so the ratio is not the
comb's alone; [CO §3.8](CRYPTO-OPTIMIZATION.md#38-p-256-a-field-in-c-a-comb-masked-selection-signed-windows) separates them.

<!-- viz: cf-ec-scalar -->
Per P-256 operation, from BytesCrypto's constants: ECDH by 5-bit Booth windows, 52 windows (table: 8 doublings + 7
additions; ladder: 255 doublings + 52 additions, plus a selected doubling in the last window); public key and signing's
k·G by the comb, 37 mixed additions and no doublings between windows (one defensive doubling computed and selected in
the last window); verification by
Shamir's trick over a width-7 NAF of u₁ (64 odd multiples of G) and a width-4 NAF of u₂ (8 odd multiples of Q), up to
256 shared doublings. Doubling 3M + 5S, addition 11M + 5S, mixed addition 7M + 4S. The same instructions run for every k
in the Booth ladder and the comb; double-and-add and the NAFs vary with k. For the RFC 6979 nonce k =
`a6e3c57d…8aad60`, x(k·G) mod n is RFC 6979 A.2.5's r = `efd48b2a…4eaf3716`.
<!-- /viz -->

### 6.5 Field inversion and square roots

Every scalar multiplication ends with one inversion, Z⁻¹ for x = X·Z⁻², and decompression takes a square root. Both are
powers.

**Fermat inversion** computes a⁻¹ = a^(p−2) (p prime, a ≠ 0; [§2.1](#21-modular-arithmetic-groups-and-fields)). The
exponent p − 2 is public and fixed, so the sequence of squarings and multiplications is the same for every a: constant
time without masks. The generic `Residue.power` uses a fixed 4-bit window (a table of a⁰…a¹⁵, four squarings and at
most one product per nibble), which P-384 still uses (`Residue.inverted` is `power(M.inversionExponent)`).

P-256's inversion uses an **addition chain** specific to p − 2 = 2²⁵⁶ − 2²²⁴ + 2¹⁹² + 2⁹⁶ − 3, whose bits from the top are
32 ones, 31 zeros and a one, 96 zeros, 64 ones, 30 ones, a zero, and a one. Write xₖ = a^(2ᵏ − 1) (k ones in binary).
Squaring xₖ j times and multiplying by xₘ appends m ones after j − m zeros, so the chain builds the long runs of ones
first and then shifts them into place (`P256Field.inverted`):

```text
x2  = x1²·x1          x3  = x2²·x1          x6  = x3^(2³)·x3       x12 = x6^(2⁶)·x6
x15 = x12^(2³)·x3     x30 = x15^(2¹⁵)·x15   x32 = x30^(2²)·x2
r = x32^(2³²)·x1                    32 ones, 31 zeros, a one
r = r^(2¹²⁸)·x32                    96 zeros, 32 ones
r = r^(2³²)·x32                     32 more ones
r = r^(2³⁰)·x30                     30 more ones
r = r^(2²)·x1                       a zero and a one
```

That is 255 squarings and 12 products. The 4-bit window power on the same exponent would take 252 squarings and 46
products: 14 for its table and one for each nonzero nibble after the first, since `power` skips zero nibbles and p − 2
has 33 nonzero ones. The chain saves 31 products, 298 → 267 operations (the doc comment of `P256Field.inverted`). A BigInt replay of the chain, written for
this document, confirms the chain's counts and that the result is a^(p−2). <!-- src: P256Field.swift, `inverted` (the chain) and `power` (`if nibble != 0`); p − 2 = ffffffff00000001000000000000000000000000fffffffffffffffffffffffd: 33 nonzero nibbles, arithmetic; probes/cf-b/check-model.mjs (chain counts) -->


**Variable time for public values.** ECDSA verification inverts s, which is part of the public signature, so it may use
the faster **binary extended Euclidean algorithm** (`Residue.invertedVariableTime`): shifts and subtractions whose
sequence follows the value's bits. Replacing Fermat by it for s⁻¹ removed 8% of a verification's instructions on both
curves. <!-- src: Bytes/Benchmarks/RESULTS-ecc.md "Optimization log", row v7 (P-256 verify 825 K, −8%; P-384 2,984 K, −8%), M3 Ultra -->

**Square roots** for decompression are one more fixed power, c^((p+1)/4) (§6.2), by the window power.

### 6.6 ECDH

**Elliptic-curve Diffie–Hellman** (SEC 1 §3.3.1) lets two parties with key pairs (d_A, Q_A) and (d_B, Q_B) agree on a
secret over a public channel: A computes d_A·Q_B, B computes d_B·Q_A, and both get d_A·d_B·G. An eavesdropper who sees
Q_A and Q_B would need a discrete logarithm. The shared secret is the x-coordinate of that point, 32 bytes for P-256 and
48 for P-384, big-endian (`P256.PrivateKey.sharedSecret(with:)`, which returns `InlineArray<32, UInt8>`).

- **It is not a key.** x is a field element with structure (not every 256-bit string is an x on the curve), so the doc
  comment says to derive keys from it with HKDF (§5.4), as HPKE and TLS do.
- **Validation.** The peer's key was checked to be on the curve when it was parsed (§6.1), and with cofactor 1 nothing
  else is needed. d is in [1, n − 1] and Q has order n, so d·Q is never ∞ (`ECPrivateKeyCore.sharedSecret`).
- **Constant time in d.** The scalar multiplication is the Booth ladder of §6.4 with masked table reads and masked
  special cases, the final inversion is Fermat's, and the whole computation runs inside `withDataIndependentTiming`
  ([§9.3](#93-data-independent-timing)).

### 6.7 ECDSA and its nonces

**Signing** (SEC 1 §4.1.3, FIPS 186-5 §6.4) a message with private key d:

```text
e = the leftmost bits of H(message), as many as n has, as an integer mod n
k = a nonce in [1, n − 1]
r = x(k·G) mod n                        retry with another k if r = 0
s = k⁻¹·(e + r·d) mod n                 retry if s = 0
signature = (r, s)
```

x(k·G) is below p, and p < 2n on both curves, so x mod n is at most one subtraction (`ECDSASigning.swift`,
`signatureSteps`). The scalar arithmetic mod n runs in Montgomery form ([§2.3](#23-montgomery-form)), k⁻¹ by Fermat.

**Verifying** (SEC 1 §4.1.4) with public key Q: check r and s are in [1, n − 1], then

```text
w  = s⁻¹ mod n
u₁ = e·w mod n,   u₂ = r·w mod n
X  = u₁·G + u₂·Q                         reject if ∞
accept if x(X) mod n = r
```

It works because u₁·G + u₂·Q = (e + r·d)·s⁻¹·G = k·G. BytesCrypto computes X by Shamir's trick (§6.4) and avoids the
final inversion: x(X) = X/Z², so instead of x ≡ r it tests r·Z² = X in the field, and also (r + n)·Z² = X when r + n is
below p, because x mod n = r allows x = r + n (`ECVerification.combinationMatches`). Signatures come in two forms: raw r ‖
s, 64 or 96 bytes (`Signature(rawRepresentation:)`), and DER, a SEQUENCE of two INTEGERs read strictly
([§7.5](#75-der-pem-and-x509)).

```mermaid
sequenceDiagram
    participant S as Signer (d)
    participant V as Verifier (Q = d·G)
    S->>S: e = H(m) mod n, k from RFC 6979
    S->>S: r = x(k·G) mod n, s = k⁻¹(e + r·d) mod n
    S->>V: m, (r, s)
    V->>V: w = s⁻¹, u₁ = e·w, u₂ = r·w
    V->>V: X = u₁·G + u₂·Q
    V->>V: accept if x(X) mod n = r
```

**The nonce is the secret that matters.** k must be secret, uniform, and never reused. Two signatures (r, s₁) and (r, s₂)
of messages e₁ and e₂ with the same k share r, and

```text
s₁ − s₂ = k⁻¹·(e₁ − e₂)        so   k = (e₁ − e₂)/(s₁ − s₂) mod n
d = (s₁·k − e₁)/r mod n
```

Two lines of algebra give the private key. Less than reuse is enough: if k's distribution is biased, even by a few bits,
lattice methods recover d from enough signatures. The history of deployed ECDSA failures is mostly the history of bad
random number generators.

**RFC 6979** (<https://www.rfc-editor.org/rfc/rfc6979>) removes the random generator from the nonce: k is derived from the
private key and the message digest by HMAC_DRBG, so equal inputs give the same k and different messages give
independent-looking ones (§3.2). With hash H and hlen its digest length, x the private key and h1 the digest
(`DeterministicNonces`):

```text
b.  V = 0x01 0x01 … (hlen bytes)
c.  K = 0x00 0x00 … (hlen bytes)
d.  K = HMAC_K(V ‖ 0x00 ‖ int2octets(x) ‖ bits2octets(h1) ‖ k′)
e.  V = HMAC_K(V)
f.  K = HMAC_K(V ‖ 0x01 ‖ int2octets(x) ‖ bits2octets(h1) ‖ k′)
g.  V = HMAC_K(V)
h.  repeat: V = HMAC_K(V), appended to T until T has n's length; k = bits2int(T);
    if 1 ≤ k ≤ n − 1, done; else K = HMAC_K(V ‖ 0x00), V = HMAC_K(V), and repeat
```

k′ is empty for RFC 6979's deterministic signatures. Its §3.6 allows **additional data** k′ mixed into steps d and f. With
random k′ the signature is **hedged**: if the random generator works, k is random; if it fails, k is still RFC 6979's,
unpredictable to anyone without d. Randomness also defends against fault attacks, where an attacker who can make the
signer err while signing the same message twice exploits the repeated deterministic k. BytesCrypto's default signature
is hedged: `signature(for:)` draws 32 random bytes as four 64-bit values from the system's generator
(`ECPrivateKeyCore.freshAdditionalData`) and passes them as k′.

A worked example from RFC 6979 A.2.5 (P-256, SHA-256, message "sample", private key x =
`C9AFA9D845BA75166B5C215767B1D6934E50C3DB36E89B127B8A622B120F6721`):

```text
k = A6E3C57DD01ABE90086538398355DD4C3B17AA873382B0F24D6129493D8AAD60
r = EFD48B2AACB6A8FD1140DD9CD45E81D69D2C877B56AAF991C34D0EA84EAF3716
s = F7CB1C942D657C41D436C7A1B6E29F65F3E900DBB9AFF4064DC4AB2F843ACDA8
```

`ECDSASigningTests` checks these with every hash and both messages of A.2.5 and A.2.6, and the figure in §6.4 recomputes r
from k. <!-- src: Bytes/Tests/BytesCryptoTests/ECDSASigningTests.swift, `p256Examples` (SHA-256, "sample") and `p256Key` -->

**What the API exposes.** Every form that cannot give the key away is public; the two that can are `package`
(`NISTCurves.swift`, the `P256` doc comment):

| Method | Nonce | Access |
|---|---|---|
| `signature(for:)` | RFC 6979 hedged with 32 fresh random bytes | public |
| `signature(for:additionalData:)` | RFC 6979 with the caller's k′; empty k′ gives RFC 6979's own signatures | public |
| `signature(digest:hashedWith:additionalData:)` | RFC 6979 over a digest made with hash `H` | public |
| `signature(digest:nonce:)` | a nonce the caller chooses (known-answer and timing tests) | `package` |
| `deterministicNonces(digest:hashedWith:count:)` | RFC 6979's nonce sequence itself (tests of the retry path) | `package` |

Signing runs inside `withDataIndependentTiming`, nonce generation included (`ECPrivateKeyCore.signature(e:nonces:)`); k·G
is the comb, k⁻¹ is Fermat's, and the range checks are retries. A candidate k of n or more is rejected with probability
about 2⁻³² on P-256 ((2²⁵⁶ − n)/2²⁵⁶, n being about 2²⁵⁶ − 2²²⁴) and about 2⁻¹⁹⁴ on P-384; r or s of 0 has
probability about 1/n. A retry depends only on HMAC output, so it reveals only that it happened (the `ECDSASigning.swift`
header). <!-- src: Bytes/Sources/BytesCrypto/ECDSASigning.swift header; arithmetic on P-256's and P-384's n (ECCurve.swift, `P256OrderModulus`, `P384OrderModulus`); Bytes/Tests/BytesCryptoTests/ECDSASigningTests.swift, the retry test's comment ("it's 1 − 2⁻³² likely") --> The APIs with examples are
[CO §2.5](CRYPTO-OPTIMIZATION.md#25-elliptic-curves-p256-and-p384); how verification and signing are made fast is
[CO §3.10](CRYPTO-OPTIMIZATION.md#310-ecdsa-verification-and-signing).

## 7. RSA, HPKE, certificates, and TLS 1.3

The primitives of sections 3 to 6 meet in four larger pieces: RSA signatures, hybrid public-key encryption, certificates,
and the TLS 1.3 key schedule and record layer. Each is described here only as far as BytesCrypto implements it. RSA is
verification only; HPKE is base mode over P-256; certificates are parsed and their signatures checked, but chains are
not validated; TLS 1.3 is the key schedule and the record layer, without the handshake messages. The arithmetic is
section 2's, the hashes and KDFs are section 5's, and the curves are section 6's.

### 7.1 RSA

**RSA** (Rivest, Shamir, Adleman) works in the integers modulo n = p·q, the product of two large secret primes. Its
**public exponent** e and **private exponent** d satisfy e·d ≡ 1 (mod φ(n)), where φ(n) = (p − 1)(q − 1) counts the
residues that have inverses (section [2.1](#21-modular-arithmetic-groups-and-fields)). Euler's theorem then makes the two
exponentiations undo each other: for any m below n, (mᵈ)ᵉ = m^(e·d) ≡ m (mod n) (for m sharing a factor with n too, by
the Chinese remainder theorem). A **signature** on m is s = mᵈ mod n, which only the holder of d can compute; anyone
holding the **public key** (n, e) checks it by computing sᵉ mod n and comparing with m. Computing d from (n, e) is as
hard as factoring n, and no way to take e-th roots mod n without d is known.

The textbook toy: p = 61, q = 53, so n = 3233 and φ(n) = 60 · 52 = 3120. With e = 17, d = 2753, since 17 · 2753 = 46,801 =
15 · 3120 + 1. Signing m = 65 gives s = 65²⁷⁵³ mod 3233 = 588, and verification computes 588¹⁷ mod 3233 = 65.
<!-- src: probes/cf-c/vectors.mjs (node, BigInt): n, φ, e·d mod φ = 1, 65^2753 mod 3233 = 588, 588^17 mod 3233 = 65, 17 · 2753 ≡ 1 (mod 3120) -->

This toy has no padding and is insecure in every way that matters: m is used as it is, so anyone can multiply two
signatures into a third (s₁·s₂ is a signature on m₁·m₂). Real signatures sign an **encoded message** built from the
hash of the message (section 7.2), and real moduli have 2048 bits or more.

Verification uses only public values: the key, the signature, and the message. So it may run in variable time, branching
on the exponent's bits and on comparisons, and BytesCrypto's does (the `RSA.swift` header: "verification handles only
public values … so the arithmetic branches on them freely"). Signing uses d and would have to run in constant time
(section 9); BytesCrypto does not implement RSA signing or RSA encryption (`RSA` doc comment). It accepts moduli of 1024
to 4096 bits (`RSA.PublicKey.minimumModulusBitCount`, `maximumModulusBitCount`) and odd exponents from 3 to 2⁶⁴ − 1
(`RSA.PublicKey.init(modulus:publicExponent:)`).

**Why e = 65537.** Verification costs one squaring per bit of e below its top bit, plus one multiplication per 1 bit
below the top bit (square-and-multiply, section [2.1](#21-modular-arithmetic-groups-and-fields)). 65537 = 2¹⁶ + 1 has two 1 bits: 16
squarings and 1 multiplication. It is prime, cheap, and what nearly every key uses (the `RSA` doc comment says "65537
nearly always").
`RSAModulus.power` runs this left to right: the accumulator starts as the base (the exponent's top bit), then each lower
bit squares it and, for a 1, multiplies by the base. The figure's first tab runs it on the toy key.

**Cost, derived and measured.** Today's verification of s against a key of L limbs (L = 32 for 2048 bits:
`RSALimbs.arithmeticLimbCount`) is:

1. take s into Montgomery form by long division (section 7.3): one row of L products per limb, L² products;
2. raise it to e in Montgomery form: 16 squarings and 1 multiplication for e = 65537 (`RSAModulus.power`);
3. leave Montgomery form by a reduction alone (`RSAModulus.reduce`): L² products.

A Montgomery product of L limbs computes a·b (L² products of 64 × 64 bits) and adds q·n to clear the low half (another
L², section [2.3](#23-montgomery-form)); a square computes each cross product once and doubles it, L(L + 1)/2 for a² plus
the L² of q·n. For 2048 bits that is 16 · 1,552 + 2,048 + 1,024 + 1,024 = 28,928 products, counted from the loops. The
record measured the same arithmetic at "about 30,000 products (60,000 `mul` and `umulh`) in 42,600 cycles: 1.4 cycles
per product, at 6.9 instructions per cycle", on an M3 Ultra, when the signature still entered Montgomery form by a
product with a precomputed Rᵉ mod n instead of by division.
<!-- src: product count: probes/cf-c/vectors.mjs (16 squarings × (32·33/2 + 32²) + 2·32² + 32·32 + 32²), from RSAModulus.square, multiply, toMontgomery, reduce's loops in Bytes/Sources/BytesCrypto/RSA.swift; measurement: Bytes/Benchmarks/RESULTS-rsa.md "Optimization log", bullet "v6 → v8, two carry chains" (M3 Ultra; the v1–v8 scheme with R^e, superseded) -->

On the M1 Max, a whole 2048-bit verification takes 16 µs against BoringSSL's 12 µs (and 33 against 26 at 3072 bits, 58
against 45 at 4096); the gap is BoringSSL's Montgomery product in assembly (CRYPTO-OPTIMIZATION
[§3.11](CRYPTO-OPTIMIZATION.md#311-rsa-verification)).
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: the final run" (M1 Max), Behind table, row "RSA verify" (16 / 33 / 58 µs, BoringSSL 12 / 26 / 45, "Montgomery products (C against assembly)") -->

### 7.2 Padding: PKCS #1 v1.5 and PSS

RSA signs an **encoded message** EM of k bytes, where k is the modulus' size in bytes. RFC 8017 ([PKCS #1
v2.2](https://www.rfc-editor.org/rfc/rfc8017)) defines two encodings. Both start from the message's digest.

**EMSA-PKCS1-v1_5** (RFC 8017 §9.2) is deterministic:

```text
EM = 00 01 ‖ PS ‖ 00 ‖ T          PS: k − tLen − 3 bytes of FF (at least 8)
T  = DigestInfo DER               SEQUENCE { SEQUENCE { hash OID, NULL }, OCTET STRING digest }
```

T names the hash, so a SHA-1 digest cannot pass as a SHA-256 one. RFC 8017 lists T's fixed prefix for each hash (§9.2,
note 1); `RSA.DigestAlgorithm.digestInfoPrefix` holds the five BytesCrypto accepts:

| Hash | DigestInfo prefix (then the digest) | Prefix + digest |
|---|---|---:|
| SHA-1 | `30 21 30 09 06 05 2B 0E 03 02 1A 05 00 04 14` | 15 + 20 |
| SHA-224 | `30 2D 30 0D 06 09 60 86 48 01 65 03 04 02 04 05 00 04 1C` | 19 + 28 |
| SHA-256 | `30 31 30 0D 06 09 60 86 48 01 65 03 04 02 01 05 00 04 20` | 19 + 32 |
| SHA-384 | `30 41 30 0D 06 09 60 86 48 01 65 03 04 02 02 05 00 04 30` | 19 + 48 |
| SHA-512 | `30 51 30 0D 06 09 60 86 48 01 65 03 04 02 03 05 00 04 40` | 19 + 64 |
<!-- src: Bytes/Sources/BytesCrypto/RSA.swift RSA.DigestAlgorithm.digestInfoPrefix; RFC 8017 §9.2 note 1; checked in probes/cf-c/vectors.mjs: node's RSA-2048 PKCS #1 v1.5 signatures of "abc" with each hash, raised to e, equal 00 01 FF…FF 00 ‖ prefix ‖ digest (PS 218, 206, 202, 186, 170 bytes) -->

For a 2048-bit key (k = 256) and SHA-256, PS is 256 − 51 − 3 = 202 bytes of `FF`.

The way to check this encoding matters. A verifier that decrypts and then *parses* EM (find `00 01`, skip `FF`s, read the
DER, take the digest) must decide what to do with a missing `NULL`, a BER length, or bytes after the digest, and every
lenient choice is room for a forgery: bytes the verifier ignores are bytes a forger can choose. BytesCrypto does the opposite: it *builds* the EM the digest would give and compares it with sᵉ mod n limb by
limb (`RSA.PublicKey.isValidSignature(_:digest:digestAlgorithm:)`). Nothing in the decrypted block is parsed, so no
variant is accepted, including DigestInfo without its `NULL`, which Wycheproof calls "acceptable" and BytesCrypto rejects
(`RSA.swift` header; `RESULTS-rsa.md` "API").

**EMSA-PSS** (RFC 8017 §9.1), the **probabilistic signature scheme**, mixes a random **salt** into every signature:

```text
M′ = 00 00 00 00 00 00 00 00 ‖ mHash ‖ salt          eight zero bytes, the message's digest, the salt
H  = Hash(M′)
DB = PS ‖ 01 ‖ salt                                   PS: zero bytes
maskedDB = DB ⊕ MGF1(H, length of DB)                 its top 8·emLen − emBits bits cleared
EM = maskedDB ‖ H ‖ BC                                emBits = modBits − 1, emLen = ⌈emBits / 8⌉
```

**MGF1** (RFC 8017 §B.2.1) stretches a seed into a mask: Hash(seed ‖ 00000000) ‖ Hash(seed ‖ 00000001) ‖ …, truncated.
Because the salt differs per signature, EM cannot be rebuilt and compared; it is decoded, every step checked in the
order RFC 8017 §9.1.2 gives: the trailer `BC`, the cleared top bits, DB unmasked, the zeros and the `01`, the salt taken
out, and H compared with Hash(M′) (`RSA.PublicKey.isValidPSSSignature(_:digest:parameters:)`). PSS has a security proof
that reduces forging to inverting RSA (in the random-oracle model); v1.5 has none, though no practical attack on its signatures is known when they are
verified strictly. The parameters (message hash, MGF1's hash, salt length) travel separately as `RSA.PSSParameters`,
read from a certificate or given by the caller; RFC 8017 recommends MGF1 over the message's hash and a salt as long as
the digest, which is `PSSParameters`' default.
<!-- src: Bytes/Sources/BytesCrypto/RSAPSS.swift (isValidPSSSignature: emBits = modulusBitCount − 1, emLength, the top-bit mask, MGF1 counter loop, PS zeros, 0x01, M′ with eight zero bytes); RFC 8017 §9.1, §9.1.2, §B.2.1; checked in probes/cf-c/vectors.mjs on a node RSA-2048 PSS signature (trailer BC, PS 190 bytes then 01, H = SHA-256(00×8 ‖ mHash ‖ salt)) -->

A key can also restrict itself. A public key whose algorithm identifier is `id-RSASSA-PSS` instead of `rsaEncryption`
(RFC 4055 [§1.2](https://www.rfc-editor.org/rfc/rfc4055#section-1.2)) may verify PSS signatures only, and if it carries
parameters, only with those (a longer salt allowed: §3.3). BytesCrypto records both (`isPSSOnly`, `pssParameters`) and
refuses everything else: a v1.5 signature under such a key fails, and so does a PSS signature with other hashes (LESSONS.md
**"A key's algorithm identifier is a restriction"**). Equality of keys includes the restriction, so pinning a key by `==`
cannot let the less restricted one through (`RSA.PublicKey.==`).

<!-- viz: cf-rsa -->
Square-and-multiply on the toy key, s = 588, e = 17 = 10001₂ (`RSAModulus.power`'s order, mod 3233):

| Bit | Value | Step | acc |
|---:|---:|---|---:|
| 4 | 1 | start: acc = s | 588 |
| 3 | 0 | square | 3046 |
| 2 | 0 | square | 2639 |
| 1 | 0 | square | 439 |
| 0 | 1 | square, multiply by s | 65 |

e = 65537 takes 16 squarings and 1 multiplication; with entering and leaving Montgomery form, a 2048-bit verification is
28,928 products of 64 × 64 bits, counted from `RSAModulus`' loops.

EMSA-PKCS1-v1_5 for a 2048-bit key and SHA-256 (k = 256):

| Bytes | Offset | Contents |
|---:|---:|---|
| 2 | 0 | `00 01` |
| 202 | 2 | `FF` … `FF` |
| 1 | 204 | `00` |
| 19 | 205 | `30 31 30 0D 06 09 60 86 48 01 65 03 04 02 01 05 00 04 20` |
| 32 | 224 | SHA-256 of the message (of "abc": `ba7816bf…f20015ad`) |

EMSA-PSS for a 2048-bit key, SHA-256, a 32-byte salt (emBits 2047, emLen 256):

| Bytes | Contents |
|---:|---|
| 190 | PS, zeros (masked) |
| 1 | `01` (masked) |
| 32 | salt (masked) |
| 32 | H = SHA-256(00 × 8 ‖ mHash ‖ salt) |
| 1 | `BC` |
<!-- /viz -->

### 7.3 RSA in Montgomery form, and entering it by division

`RSAModulus<let limbs: Int>` does RSA's arithmetic in Montgomery form (section [2.3](#23-montgomery-form)) on 16, 24,
32, 48, or 64 limbs of 64 bits; a modulus of another size runs in the next size up, its top limbs zero. Its product
works by **product scanning**: one column of the double-length product a·b + q·n at a time, the reduction's multiplier
q[i] chosen at the end of column i so that the column's low limb becomes zero (`RSAModulus.multiply`; the comparison
with operand scanning is section [2.2](#22-big-integers-as-limbs)). Each product is a `mul` and a `umulh` added into a
three-limb accumulator with `adds`, `adcs`, and a carry into the top limb; section 8.6 shows the instructions. Squares
have their own loop that computes each cross product aᵢaⱼ once and doubles the column's sum (`RSAModulus.square`,
`addSquareColumn`). Everything lives in one stack array of six blocks of L limbs (`RSAModulus.withWorkspace`); nothing
allocates.

**Entering Montgomery form.** The exponentiation needs s̄ = s·R mod n, R = 2^(64L). The usual way is one Montgomery
product with R² mod n: REDC(s · R²) = s·R mod n. But R² mod n depends on the key and costs real work to compute.
Before the change described here, BytesCrypto computed it when a key was parsed, about a third of a verification; a
certificate chain or an archive uses each key once, so that cost counted in full (RESULTS-rsa.md "v9"). BoringSSL
computes it at a key's first verification and caches it in the key (`RSA.PublicKey` doc comment).

Today `RSAModulus.toMontgomery` computes s·R mod n directly, by **long division**: L times, multiply x by 2⁶⁴ and reduce
mod n. On a toy with 8-bit limbs (n = 3233, two limbs, R = 2¹⁶) and x = 588:

```text
step 1:  588 · 2⁸ = 150,528 = 46 · 3233 + 1,810        quotient digit 46
step 2: 1810 · 2⁸ = 463,360 = 143 · 3233 + 1,041      quotient digit 143
         so 588 · 2¹⁶ mod 3233 = 1,041
```
<!-- src: probes/cf-c/vectors.mjs (46, 1810; 143, 1041; 588·65536 mod 3233 = 1041) -->

Each step needs one quotient digit: the (m + 1)-limb value x·2⁶⁴ divided by the m-limb modulus, the digit estimated from
the top three limbs.
ARM64's `udiv` divides 64 bits by 64; there is no 128-by-64 division. `RSAModulus.divide` estimates the digit from the
top two limbs with **Möller and Granlund's algorithm 4** ("Improved division by invariant integers", IEEE Transactions on
Computers, 2011): n is first shifted left until its top bit is set (**normalized**), and its top limb's **reciprocal**
⌊(2¹²⁸ − 1)/d⌋ − 2⁶⁴, computed once, turns every division by d into two multiplications and a few corrections. Knuth's
step D3 then compares the estimate against the third limb and lowers it (at most twice) while it is too big, which leaves
it at most one too big. The step subtracts q̂·n′ from x·2⁶⁴ in one pass, and when that went negative (q̂ was one too big
after all) adds n′ back. The add-back is rare: Knuth puts its probability near 2/b for a base b, about 2 in 2⁶⁴ steps
here, for random input. A test that only used random
input would never reach it, so `RSATests` uses Hacker's Delight's divmnu case, whose normalized top limbs reach it every
time; removing the add-back makes that test fail (LESSONS.md **"Constructed inputs reach 'rare' branches"**).

The consequence, in the run that measured the change (CryptoComparison's phase 4, M1 Max): a parsed key costs
0.12–0.15 µs instead of 6.4–22 µs (2048 to 4096 bits), 0.42–0.45× BoringSSL's parse, and parse-and-verify is within 7–12%
of BoringSSL.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 4, RSA (baseline cmp-phase4-rsa-division)" (M1 Max): public key parse before 6.4 / 13 / 22 µs, Bytes 0.124 / 0.133 / 0.145, ratio 0.42 / 0.44 / 0.45; "parse-and-verify, the common case, is within 7–12% of BoringSSL"; Bytes/Sources/BytesCrypto/RSA.swift RSAModulus.toMontgomery (m significant limbs; the D3 loop `while !rOverflowed`) and divide doc comments; the add-back's probability: Knuth, The Art of Computer Programming, vol. 2, §4.3.1 (Algorithm D and its analysis), not opened for this document; LESSONS.md "Constructed inputs reach 'rare' branches" says "about once in 2⁶⁴ steps" -->

Leaving Montgomery form needs no product at all: REDC of x̄ alone is x̄·R⁻¹ = x, a Montgomery product with 1 without its
row of products (`RSAModulus.reduce`).

### 7.4 HPKE (RFC 9180), base mode

**Hybrid public-key encryption** ([RFC 9180](https://www.rfc-editor.org/rfc/rfc9180)) seals messages to a recipient's
public key with three parts:

- a **KEM** (key encapsulation mechanism) gives the sender a fresh shared secret and an **encapsulated key** `enc` to
  send, from which only the recipient can recover the same secret;
- a **KDF** turns that secret into a key, a base nonce, and an exporter secret;
- an **AEAD** seals each message with the key and a nonce derived from the base nonce.

BytesCrypto implements one KEM, **DHKEM(P-256, HKDF-SHA256)** (identifier `0x0010`), one KDF, HKDF-SHA256 (`0x0001`), and
three AEADs: AES-128-GCM, AES-256-GCM, and ChaCha20-Poly1305 (`HPKE.AEAD`, `0x0001`–`0x0003`), all in **base mode**
(mode 0: no pre-shared key, no sender authentication).
<!-- src: Bytes/Sources/BytesCrypto/HPKE.swift (header; HPKE.AEAD raw values; kemIdentifier 0x0010, kdfIdentifier 0x0001); RFC 9180 §7.1, §7.2, §7.3 -->

**DHKEM** (RFC 9180 §4.1) is ECDH (section [6.6](#66-ecdh)) with an ephemeral key. The sender makes a random key pair,
computes the Diffie–Hellman value dh with the recipient's public key, and sends its own public key as `enc` (65 bytes,
uncompressed). The recipient computes the same dh from `enc` and its private key. Both then run ExtractAndExpand:

```text
eae_prk       = LabeledExtract("", "eae_prk", dh)
shared_secret = LabeledExpand(eae_prk, "shared_secret", enc ‖ pkR, 32)

LabeledExtract(salt, label, ikm)   = HKDF-Extract(salt, "HPKE-v1" ‖ suite_id ‖ label ‖ ikm)
LabeledExpand(prk, label, info, L) = HKDF-Expand(prk, I2OSP(L, 2) ‖ "HPKE-v1" ‖ suite_id ‖ label ‖ info, L)
```

The **labels** bind every derived value to its role, and `suite_id` ("KEM" ‖ kem_id for the KEM, "HPKE" ‖ kem_id ‖ kdf_id
‖ aead_id for the rest) binds it to the algorithms, so a value derived for one purpose or suite can never be confused
with another's. HKDF itself is section [5.4](#54-hkdf). BytesCrypto feeds the labeled inputs to HMAC in pieces rather than
assembling them in a buffer (`HPKE.Suite.labeledExtract`, `labeledExpand`).

The **key schedule** (RFC 9180 §5.1) in base mode:

```text
key_schedule_context = 00 ‖ LabeledExtract("", "psk_id_hash", "") ‖ LabeledExtract("", "info_hash", info)
secret      = LabeledExtract(shared_secret, "secret", "")
key         = LabeledExpand(secret, "key", key_schedule_context, Nk)          16 or 32 bytes
base_nonce  = LabeledExpand(secret, "base_nonce", key_schedule_context, 12)
exporter    = LabeledExpand(secret, "exp", key_schedule_context, 32)
nonce of message i = base_nonce ⊕ i                                         i big-endian in the last bytes
```
<!-- src: Bytes/Sources/BytesCrypto/HPKE.swift HPKE.Context.init (psk_id_hash, info_hash, secret, key, base_nonce, exp), kemSharedSecret (eae_prk, shared_secret, kem_context = enc ‖ pkRm), Suite; Bytes/Sources/BytesCrypto/AEAD.swift perMessageNonce; RFC 9180 §4, §4.1, §5.1, §5.2 -->

The per-message nonce is why the order matters. Each context seals or opens a sequence of messages, the i-th with nonce
base_nonce ⊕ i, so the recipient must open them in the order they were sealed. A failed open does not advance the
sequence (RFC 9180 §5.2), so a forged message cannot desynchronize the ones after it (`HPKE.Context.open`). The sequence is
a 64-bit count that refuses to wrap (`currentNonce`). And because two copies of a sender would seal different messages
under the same key and nonce, which breaks both AEADs (section [1.2](#12-confidentiality-block-ciphers-stream-ciphers-modes)),
`HPKE.Sender` and `HPKE.Recipient` are `~Copyable`.

```mermaid
sequenceDiagram
    participant S as Sender
    participant R as Recipient
    Note over R: key pair (skR, pkR), pkR published
    Note over S: ephemeral (skE, pkE), dh = ECDH(skE, pkR)
    Note over S: shared_secret from dh, enc = pkE, pkR
    Note over S: key, base_nonce from shared_secret and info
    S->>R: enc, then ciphertext and tag of message 0
    Note over R: dh = ECDH(skR, enc), the same shared_secret, key, base_nonce
    Note over R: open message 0 with base_nonce XOR 0
    S->>R: ciphertext and tag of message 1
    Note over R: open with base_nonce XOR 1
```

Decapsulation is constant time in the private key, because ECDH is (`HPKE.swift` header; section 9). The use that
brought HPKE into the repository is Apple's encrypted firmware archives (`.dmg.aea`): an entry's `enc-request` is `enc`
and its `wrapped-key` is the archive key sealed with AES-256-GCM, empty info and associated data, opened with a P-256
private key (`HPKE.swift` header). RFC 9180's own vectors for DHKEM(P-256, HKDF-SHA256) test every AEAD
(`HPKETests.rfc9180Vectors`).

### 7.5 DER, PEM, and X.509

**ASN.1** describes data structures abstractly; **DER** (Distinguished Encoding Rules, [ITU-T
X.690](https://www.itu.int/rec/T-REC-X.690) §8 and §10) writes them as bytes so that every value has exactly one
encoding. That uniqueness is what signatures need: a certificate's signer signs bytes, and a verifier must never meet two
encodings of one value that check differently.

Every DER element is **TLV**: tag, length, value.

- The **identifier octet** (X.690 §8.1.2): two class bits (universal, application, context-specific, private), one
  **constructed** bit (the value holds elements), and a five-bit tag number. `0x30` is a universal constructed SEQUENCE
  (tag 16 with the constructed bit), `0x02` INTEGER, `0x03` BIT STRING, `0x04` OCTET STRING, `0x05` NULL, `0x06` OBJECT
  IDENTIFIER, `0xA0` the context-specific constructed `[0]` that wraps X.509's version. Tag numbers above 30 need more
  octets; X.509 never uses them, and BytesCrypto rejects them (`ASN1Tag`).
- The **length** (X.690 §8.1.3, §10.1): below 128, one byte; from 128, a byte `0x80 | n` and then n bytes of length.
  DER requires the definite form (BER's indefinite `0x80` is out) and the shortest form: no long form for a length that
  fits one byte, no leading zero length byte.
- The **value**. An **INTEGER** is two's complement, big-endian, in the fewest bytes (X.690 §8.3.2): a leading `00` is
  required before a byte with its top bit set (or the value reads as negative), and forbidden before a byte without it. A
  **BIT STRING** starts with a count of unused bits in its last byte. An **OBJECT IDENTIFIER** is a path of numbers,
  the first two packed as 40·a + b, each in base-128 digits with the top bit marking "more digits follow"
  (`1.2.840.10045.2.1` is `2A 86 48 CE 3D 02 01`).

**Strict** parsing means rejecting every encoding DER forbids rather than accepting what BER would allow. Flexibility is an
attack surface here: two parsers that disagree about one byte string can disagree about what was signed, and an encoding
that a lenient verifier accepts but the signer never produced is room for a forgery. BytesCrypto's reader
(`ASN1Element.parseHeader`, behind `readASN1Element`) throws `invalidValue` for a high tag number, an indefinite length,
more than four length bytes, or a length not in its shortest form; `insufficientData` for an element that runs past its
parent; and the typed readers add `X509Layout.checkInteger` (at least one byte, no superfluous leading `00` or `FF`), a
sign check where an unsigned value is expected (`readASN1UnsignedInteger`: RSA's n and e, ECDSA's r and s), whole-byte
BIT STRINGs for keys (`readASN1BitString`), and `readASN1(_:_:)`, which calls `expectEnd()` and throws `trailingData`
for bytes left over in an element. Elements are offsets into the input, so parsing allocates nothing (`ASN1DER.swift`
header).
<!-- src: Bytes/Sources/BytesCrypto/ASN1DER.swift (header; ASN1Element.parseHeader: identifier & 0x1F != 0x1F, lengthByteCount 1…4, "Shortest form: no leading zero byte, and the long form only from 128"; ASN1ObjectIdentifier.validate); Bytes/Sources/BytesCrypto/DER.swift (readASN1UnsignedInteger: checkInteger then first & 0x80 == 0; readASN1BitString allowingUnusedBits false); Bytes/Sources/BytesCrypto/ASN1DER.swift readASN1(_:_:) (`try contents.expectEnd()`, "``BytesError/trailingData`` if `body` leaves contents unread"); Bytes/Sources/BytesCrypto/X509Certificate.swift X509Layout.checkInteger; X.690 §8.1.2, §8.1.3, §8.3.2, §10.1 -->

**Worked: an ECDSA signature.** ECDSA's signature (section [6.7](#67-ecdsa-and-its-nonces)) is SEQUENCE { INTEGER r,
INTEGER s }. Wycheproof's `ecdsa_secp256r1_sha256_test.json`, test 1, is:

```text
30 45                                  SEQUENCE, 69 bytes
   02 21 00 B2 92 A6 … 70 B3 4A        INTEGER r, 33 bytes: 00, then 32 bytes starting B2 (top bit set)
   02 20 01 77 E6 04 … F8 9A 62 E2     INTEGER s, 32 bytes starting 01 (no 00 needed)
```

r's top byte `B2` has its top bit set, so DER puts `00` before it; s's top byte `01` does not, so it has none. The same
file's group key, a P-256 **SubjectPublicKeyInfo** (SPKI), is SEQUENCE { SEQUENCE { OID id-ecPublicKey, OID prime256v1 },
BIT STRING `00 04 x y` }: 91 bytes, the BIT STRING holding the uncompressed point (section 6.2) after its unused-bits byte.

The figure reads these and three of the file's invalid encodings of another signature, each rejected for one reason:

- test 8: the SEQUENCE's length written `81 45`, the long form for 69, which fits one byte: not the shortest length;
- test 84: r written `02 22 00 00 2B …`, a superfluous `00` before a byte below `0x80`: not the shortest INTEGER;
- test 6: s written `02 20 B3 29 …` with no `00` before its high bit: a valid shortest encoding of a *negative*
  INTEGER, rejected because r and s must be positive (`readASN1UnsignedInteger`), not for minimality.
<!-- src: TestData/wycheproof/ecdsa_secp256r1_sha256_test.json (tcId 1 valid "pseudorandom signature"; tcId 8 "length of sequence [r, s] uses long form encoding", BerEncodedSignature; tcId 84 "prepending 0's to r"; tcId 6 "Legacy: ASN encoding of s misses leading 0", MissingZero; group 0's publicKeyDer); the reader's verdicts: probes/cf-c/figure-logic.mjs running viz/cf-c.js's readDER; Bytes/Tests/BytesCryptoTests/ECCTests.swift runs this file (ECDSAVectors.p256) -->

<!-- viz: cf-der -->
Wycheproof `ecdsa_secp256r1_sha256_test.json` test 1, read strictly (offsets in bytes):

```text
0–70   SEQUENCE (30) length 69, short form
  2–36   INTEGER (02) length 33: 00, then a 32-byte magnitude B2 92 A6 19 …
  37–70  INTEGER (02) length 32: a 32-byte magnitude 01 77 E6 04 …
accepted: 71 bytes, one element, nothing after it
```

| Preset | First violation | BytesError |
|---|---|---|
| test 8, `30 81 45 …` | long form for a length of 69 | `invalidValue` |
| test 84, `… 02 22 00 00 2B …` | a `00` before a byte below `0x80` | `invalidValue` |
| test 6, `… 02 20 B3 29 …` | a negative INTEGER where r or s is read | `invalidValue` |
<!-- /viz -->

**PEM** ([RFC 7468](https://www.rfc-editor.org/rfc/rfc7468)) is DER in Base64 between `-----BEGIN label-----` and
`-----END label-----` lines. BytesCrypto's `PEM` is strict too: every block needs an end line with the same label, its
Base64 may hold only the alphabet and whitespace, with the padding RFC 4648 requires and zero padding bits (`PEM`
doc comment). A lax decoder would read "TR==" and "TQ==" as the same bytes; this one rejects the first (`ECCTests`).

**X.509** ([RFC 5280](https://www.rfc-editor.org/rfc/rfc5280) §4.1) certificates are DER:

```text
Certificate  ::= SEQUENCE { tbsCertificate, signatureAlgorithm, signatureValue BIT STRING }
TBSCertificate ::= SEQUENCE { version [0] EXPLICIT DEFAULT v1, serialNumber, signature, issuer, validity,
                              subject, subjectPublicKeyInfo, issuerUniqueID [1], subjectUniqueID [2], extensions [3] }
```

The issuer signs the **TBSCertificate**'s bytes, tag and length included; the outer `signatureAlgorithm` must repeat
the inner `signature` field. `X509Certificate` parses all of it in one pass into offsets and exposes views:

| RFC 5280 field | `X509Certificate` |
|---|---|
| tbsCertificate (the signed bytes) | `tbsCertificate` |
| version, serialNumber | `version`, `serialNumber` |
| signatureAlgorithm and its parameters | `signatureAlgorithm`, `signatureAlgorithmParameters` |
| signatureValue | `signature` (for ECDSA, the DER of r and s) |
| issuer, subject | `issuer`, `subject` (`X509Name`) |
| validity | `notBefore`, `notAfter` (`X509Time`) |
| subjectPublicKeyInfo | `subjectPublicKeyInfo`, `publicKeyAlgorithm`, `namedCurve`, `publicKey` |
| extensions | `extensions`, `extension(_:)`, `basicConstraints`, `keyUsage`, `extendedKeyUsage` |
<!-- src: Bytes/Sources/BytesCrypto/X509Certificate.swift X509Certificate's public properties; RFC 5280 §4.1 -->

Its strictness list (the `X509Certificate` doc comment): definite lengths in their shortest form, no bytes after any
element inside its parent or after the certificate, booleans `00` or `FF`, integers in their shortest form, bit strings
with zero padding, times in RFC 5280's forms (UTC, to the second), the two signature algorithms identical, no extension
twice, extensions only in v3, and no field equal to its `DEFAULT` written out. It does not check the order of `SET OF`
elements.

`isSigned(by:)` checks one signature: the certificate's, with the issuer's key. It accepts RSA PKCS #1 v1.5 with SHA-1,
SHA-224, SHA-256, SHA-384, or SHA-512 (parameters `NULL` or absent, as RFC 4055 lets verifiers accept); RSASSA-PSS with
SHA-256, SHA-384, or SHA-512 and MGF1 over the same hash; and ECDSA with SHA-256, SHA-384, or SHA-512 over a P-256 or
P-384 key. Anything else returns false. Everything around one signature is the caller's: names, validity periods, basic
constraints and key usage, and trusting the root by its identity; the doc comment's example does these for a `.xip`
archive's leaf, intermediate, and root. Path building, revocation, and name constraints are **not implemented**; an
`X509Validator` is planned (`Writeups/Codecs-Crypto-Plan-2026-11-28.md`, phase 5).
<!-- src: Bytes/Sources/BytesCrypto/X509Certificate.swift isSigned(by:) (doc comment and body: RSA.DigestAlgorithm(signatureAlgorithm:), NULL-or-absent parameters per RFC 4055, rsassaPSS with maskDigestAlgorithm == digestAlgorithm and SHA-256/384/512 only, ecdsaWithSHA256/384/512 with prime256v1 or secp384r1); X509Validator: Writeups/Codecs-Crypto-Plan-2026-11-28.md, phase 5 and decision 9 -->

### 7.6 TLS 1.3: the key schedule and the record layer

TLS 1.3 ([RFC 8446](https://www.rfc-editor.org/rfc/rfc8446)) has a handshake, which agrees on keys, and a **record
layer**, which protects data with them. BytesCrypto implements what a TLS 1.3 implementation derives and protects with:
the cipher suites, the **key schedule** (§7.1), traffic keys (§7.3) and their updates (§7.2), the **transcript hash**
(§4.4.1), and the record layer (§5). It does not build or parse handshake messages, do the (EC)DHE, or verify
certificates: an application supplies the shared secret and the transcript hashes from its own handshake (`TLS.swift`
header). The tests replay [RFC 8448](https://www.rfc-editor.org/rfc/rfc8448) §3's trace byte for byte: every secret of
the schedule and every protected record (`TLSTests.rfc8448KeySchedule`, `rfc8448Records`).

**The key schedule** is a ladder of HKDF-Extract steps (section [5.4](#54-hkdf)), each stage's secret salting the next,
with labeled expansions branching off. Every label is expanded through one function:

```text
HKDF-Expand-Label(Secret, Label, Context, Length) = HKDF-Expand(Secret, HkdfLabel, Length)
HkdfLabel = uint16 Length ‖ uint8 len ‖ "tls13 " + Label ‖ uint8 len ‖ Context
Derive-Secret(Secret, Label, Messages) = HKDF-Expand-Label(Secret, Label, Transcript-Hash(Messages), Hash.length)
```
<!-- src: RFC 8446 §7.1; Bytes/Sources/BytesCrypto/TLS.swift TLSSecret.expandLabel (HkdfLabel: UInt16 length, label length, "tls13 " + label, context length, context; 514 bytes at most), derive(_:transcriptHash:) -->

```mermaid
flowchart TD
    PSK["PSK, or 0"] --> ES["Early Secret = Extract(0, PSK)"]
    ES --> D1["Derive-Secret(., derived, empty)"]
    D1 --> HS["Handshake Secret = Extract(., (EC)DHE)"]
    DHE["(EC)DHE shared secret"] --> HS
    HS --> CHS["c hs traffic, s hs traffic"]
    HS --> D2["Derive-Secret(., derived, empty)"]
    D2 --> MS["Master Secret = Extract(., 0)"]
    MS --> CAP["c ap traffic, s ap traffic"]
    MS --> EXP["exp master, res master"]
    CHS --> KEYS["Expand-Label: key, iv"]
    CAP --> KEYS
    CAP --> UPD["traffic upd: the next secret"]
```

With no PSK, the early secret is HKDF-Extract(0, 0) over 32 zero bytes:
`33ad0a1c607ec03b09e6cd9893680ce210adf300aa1f2660e1b22e10f170f92a`, and Derive-Secret(early, "derived", "") is
`6f2615a108c702c5678f54fc9dbab69716c076189c48250cebeac3576c3611ba`, the salt of the handshake secret's extraction (RFC
8448 §3; recomputed in a probe). `TLSKeySchedule` follows the ladder: `init(suite:preSharedKey:)` makes the early secret,
`addSharedSecret(_:)` moves to the handshake secret, `finishHandshakeSecrets()` to the master secret, and
`secret(_:transcriptHash:)` derives any labeled secret from the current stage. `TLSTrafficKeys(secret:)` expands a
traffic secret into the AEAD key and the 12-byte **IV** with the labels "key" and "iv", and `TLSSecret.updated` is the
next traffic secret for a **KeyUpdate** (label "traffic upd").
<!-- src: TestData/rfc8448/rfc8448.txt §3 ("derive secret for handshake "tls13 derived": PRK 33 ad 0a 1c …", "extract secret "handshake": salt 6f 26 15 a1 …"); probes/cf-c/vectors.mjs (HMAC-SHA256 of 32 zero bytes keyed with 32 zero bytes; HKDF-Expand-Label "derived" with SHA-256("")); Bytes/Sources/BytesCrypto/TLS.swift TLSKeySchedule, TLSTrafficKeys, TLSSecret.updated -->

**The record.** Each record protects up to 2¹⁴ bytes. The plaintext is followed by its real content type and optional
zero padding (which hides the content's length), and the whole is sealed with the suite's AEAD (§5.2):

```text
header (additional data) = 17 03 03 ‖ length          type application_data, legacy version 0x0303
inner plaintext          = content ‖ content type ‖ 00 … 00
nonce                    = IV ⊕ sequence number      the 64-bit sequence big-endian in the IV's last 8 bytes
record                   = header ‖ AEAD(inner plaintext) ‖ tag
```

So an IV of `00 01 02 … 0B` gives record 1 the nonce `00 01 … 09 0A 0A`. The opener strips the padding by scanning back
over zeros to the type byte (`TLSRecordProtection.open`). Every record's nonce is distinct because the sequence only
counts up. This is where nonce reuse can hide: a sealer that is reset with the same keys must not start its sequence
again, or new records go out under nonces already used. `TLSRecordSealer.reset()` discards buffered bytes and keeps the
sequence; the opener's `reset(sequence:)`, for replaying records in tests, is explicit (LESSONS.md **"Nonce reuse hides
in `reset()`"**). Once each record's sequence number is fixed, records are independent, which is what sealing them on
several cores relies on (CRYPTO-OPTIMIZATION [§6.6](CRYPTO-OPTIMIZATION.md#66-tls-records-and-scrypt)).
<!-- src: Bytes/Sources/BytesCrypto/TLSRecord.swift TLSRecordProtection.seal (header [23, 0x03, 0x03, length], content, type, padding zeros, nonce from sequence), open (strip zeros back to the type), TLSRecordSealer.reset() doc comment; Bytes/Sources/BytesCrypto/AEAD.swift perMessageNonce; nonce example computed in probes/cf-c/vectors.mjs; RFC 8446 §5.2, §5.3 -->

**Limits.** A key may protect only so many records before the AEAD's safety margin erodes. RFC 8446 §5.5 allows
2^24.5 full-size records per key for AES-GCM; for ChaCha20-Poly1305 the 64-bit sequence number runs out first.
`TLSCipherSuite.recordLimit` is 23,726,566 (⌊2^24.5⌋) for the AES suites and `UInt64.max` for ChaCha20-Poly1305. A sealer
made from a traffic secret updates its keys itself one record before the limit, sending a KeyUpdate under the old key
(`TLSRecordProtection.needsKeyUpdate`, `TLSRecordSealer.sealRecord`); a sealer made from bare keys cannot, and fails with
`internalError` one record before the limit, where it would need the KeyUpdate. `TLSRecordProtection.seal` on its own
refuses at the limit.
<!-- src: Bytes/Sources/BytesCrypto/TLS.swift TLSCipherSuite.recordLimit (23_726_566, "⌊2^24.5⌋"; UInt64.max for ChaCha20-Poly1305); Bytes/Sources/BytesCrypto/TLSRecord.swift needsKeyUpdate (sequence ≥ recordLimit − 1), sealRecord, seal (guard sequence < recordLimit else internalError); RFC 8446 §5.5; ⌊2^24.5⌋ = 23,726,566 checked in probes/cf-c/vectors.mjs -->

## 8. The hardware: ARMv8's cryptography instructions

Sections 3 to 6 defined the computations; this section is about the machine that runs them. ARMv8 has instructions for
whole steps of AES, GHASH, and SHA, and integer instructions that make big-number arithmetic cheap. For each, this section
says what it computes in the earlier sections' terms, how fast it is on the M1 Max's performance core (the repository's
own measurements), and what dependency structure decides how fast an algorithm built on it can go.
[FOUNDATIONS.md §2.9](FOUNDATIONS.md#29-carry-less-multiply-crc-aes-and-sha-instructions) introduced these instructions;
here they get their cryptographic meaning. The words latency, throughput, chain, and issue slot are FOUNDATIONS
[§1.1](FOUNDATIONS.md#11-instructions-pipelines-and-issue-width) and
[§1.2](FOUNDATIONS.md#12-latency-throughput-and-dependency-chains)'s.

The numbers below come from one table, measured by `Tools/cpu-probe insn` on one P core of an M1 Max: latency from one
dependent chain of 32 copies of an instruction, throughput from 16 independent chains, cycles from a clock calibrated
with a chain of scalar `add`s (1 cycle each) at 3.209–3.221 GHz (the chip's documented clock is 3.23 GHz).

| Instruction | Unit | Latency (cycles) | Throughput (a cycle) |
|---|---|---:|---:|
| `add`, `eor`, `eor3`, `bcax`, `shl`, `zip1`, `uzp1`, `ext`, `rev32` (16 bytes) | vector | 2 | 4 |
| `usra`, `mul.4s`, `umull`, `udot` | vector | 3 | 3.9–4.0 |
| `pmull`, `pmull2` (64 × 64 → 128) | vector | 3 | 4 |
| `aese` / `aesmc` | vector | 3 / 2 | 4 / 4 |
| `aese`+`aesmc` pair (fused) | vector | 3 per pair | 3.7–3.95 pairs |
| `fmla.4s` | vector | 4 | 3.9–4.0 |
| `sha256h`, `sha512h`, `sha1c` | vector | 4, 2, 4 | 0.5, 0.5, 0.25 |
| `mul`, `crc32x` | scalar | 3, 3 | 2, 1 |
| `add` (the clock calibration) | scalar | 1 | not measured |
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-19, M1 Max experiments…" › "What the cores can do: instruction and memory measurements (one P core)" (M1 Max; Tools/cpu-probe insn re-run 2026-11-21; latency 32-chain, throughput 16 chains (7 scalar), best of 5; clock 3.209–3.221 GHz from a scalar add chain at 1 cycle; table rows as given) -->

The same probe on an M3 Ultra P core (4.05 GHz, the set of 2026-11-29) reads the same table with one difference: `aese`
alone has 2.67 cycles of latency, not 3, and the fused `aese`+`aesmc` pair 2.70, with 4 a cycle in both (16 chains).
`aesmc` is 2.0 and 4 a cycle, `pmull`/`pmull2` 3.0 and 4 (8 chains reach only 2.67 a cycle), `eor3` and `bcax` 2.0 and 4
(about 2.8 a cycle at 24 chains), `sha256h` 4.0 and 0.5, `sha512h` 2.0 and 0.5, `sha1c` 4.0 and 0.25, `mul` 3.0 and 2, and
`crc32x` 3.0 and 1. The clocks differ, so these are cycle counts, not times.
<!-- src: Tools/probes/results/M3-Ultra-2026-11-29/insn.tsv (aese 2.67/4.00 at 16 chains, aesmc 2.02/4.01, aese+aesmc pair 2.70/4.00, pmull.1q 3.04 and pmull2.1q 3.02 / 4.00 with 8-chain throughput 2.60 and 2.67, eor3 2.03 and bcax 2.01 / 4.00 with 2.85 and 2.81 at 24 chains, sha256h 4.03/0.50, sha512h 2.00/0.50); extra/cpu-probe-insn.tsv (sha1c 4.01/0.25 as cpu-probe insn measures it, mul 3.01/2.01, crc32x 3.01/1.00; its own clock reading 4.028 GHz); same instruction timings within noise as M3-Ultra-2026-11-20 -->
### 8.1 What the CPU provides, and how code asks

The instructions come in **architecture extensions**, each a feature flag a CPU has or lacks: **FEAT_AES** (`aese`,
`aesd`, `aesmc`, `aesimc`), **FEAT_PMULL** (the 64-bit `pmull`/`pmull2`), **FEAT_SHA1**, **FEAT_SHA256**, **FEAT_SHA512**
(ARMv8.2), **FEAT_SHA3** (which brings `eor3`, a three-way XOR, and `bcax`), and **FEAT_DIT** (ARMv8.4, data-independent
timing, section 9.3). Every Apple silicon Mac has all of them. Arm documents each instruction in its A64 reference
([AESE](https://developer.arm.com/documentation/ddi0602/latest/SIMD-FP-Instructions/AESE--AES-single-round-encryption-),
[PMULL](https://developer.arm.com/documentation/ddi0602/latest/SIMD-FP-Instructions/PMULL--PMULL2--Polynomial-Multiply-Long-),
[SHA256H](https://developer.arm.com/documentation/ddi0602/latest/SIMD-FP-Instructions/SHA256H--SHA256-hash-update--part-1--),
and the pages beside them).

Code can ask for an extension when it is compiled or when it runs. BytesCrypto decides at **compile time** for
everything but DIT. `CBytesCrypto.h` defines its wrappers only when `__aarch64__`, `__ARM_FEATURE_AES`, and
`__ARM_FEATURE_SHA2` are defined and `BYTES_PORTABLE` is not; the Swift side compiles its hardware paths under
`#if HardwareCrypto && arch(arm64) && !Portable`. SHA-512's instructions have their own flag: the header exposes
`__ARM_FEATURE_SHA512` as the constant `BYTES_HAS_SHA512_INSTRUCTIONS`, which folds, and notes that Swift's importer
defines that feature for arm64 macOS, so on every Apple silicon Mac SHA-512 runs on its instructions. A13 and later
devices have them too, but a build for another platform uses them only if the CPU it targets defines the feature;
otherwise the constant folds to 0 and SHA-512 takes the portable path (CRYPTO-OPTIMIZATION
[§1.3](CRYPTO-OPTIMIZATION.md#13-three-builds-and-the-c-shim)). `eor3` has no wrapper: LLVM selects it for a
three-way `^` of vectors in Swift where the target has the SHA-3 extension (a `bytes_xor3` wrapper did the same until it
was removed unused), and uses two `eor`s without it.
<!-- src: Bytes/Sources/CBytesCrypto/include/CBytesCrypto.h (the #if on __aarch64__, __ARM_FEATURE_AES, __ARM_FEATURE_SHA2, !BYTES_PORTABLE; the SHA-512 paragraph); Bytes/Sources/BytesCrypto/AES.swift `AES.finish` and AESGCM.swift `reduceInVectors` (three-way `^`, the `eor3` of the listings below); Bytes/Sources/BytesCrypto/AES.swift and SHA.swift (#if HardwareCrypto && arch(arm64) && !Portable) -->

DIT alone is checked at **run time**, because writing PSTATE.DIT traps on a CPU without the feature: Apple's
`timingsafe_enable_if_supported()` does the check where BytesCrypto sets DIT (section 9.3), and
`DataIndependentTiming.isAvailable` reads `hw.optional.arm.FEAT_DIT` once for code that reads the state. On other
platforms the DIT code compiles away.

**Why a C shim.** Swift has no public intrinsics for these instructions, so BytesCrypto reaches them through
`CBytesCrypto.h`: one `static inline __attribute__((always_inline))` C function per instruction over C vector types
that Swift imports as `SIMD16<UInt8>`, `SIMD4<UInt32>`, and `SIMD2<UInt64>`, so each call compiles to the instruction
itself (FOUNDATIONS [§2.10](FOUNDATIONS.md#210-reaching-these-from-swift)). Swift's internal `Builtin` module can reach
`aese`, `aesmc`, `sha256h`, and `pmull`, but not overloaded intrinsics such as `tbl1`, and the shims are already inlined,
so moving them would change which module holds them and not the code (LESSONS.md **"Swift's `Builtin` reaches `aese`,
`aesmc`, `sha256h`, and `pmull`"**). Everything else (key schedules, modes, padding, the rounds' order) is Swift,
including the small compositions of wrappers (`aesRound` is `bytes_aesmc(bytes_aese(…))`).

### 8.2 AES: `aese`, `aesmc`, and why twelve blocks

`aese` computes AddRoundKey (an XOR with its key operand), then SubBytes and ShiftRows, on one 16-byte block; `aesmc`
computes MixColumns. Section [3.3](#33-aes-round-by-round-fips-197s-example) shows why that order makes a round's key
addition belong to the start of the *next* instruction pair: AES-128 is nine `aese`+`aesmc` pairs, then `aese` with the
tenth key, then an XOR with the eleventh (`AES.swift`: `aesRound`, `bytes_aesmc` of `bytes_aese`, is
"one full middle round but its key addition").

**Fusion.** Apple's cores fuse an `aese` with the `aesmc` right after it into one operation: the pair has 3 cycles of
latency (the separate instructions 3 and 2) and issues 3.7–3.95 pairs a cycle. Fusion needs the two adjacent and on one register (`aesmc vN, vN` right after `aese vN`). The listing of
`AES.counterModeBatches12` shows every pair that way, 1,188 pairs in its nine loops (three key sizes by three counter
layouts).
<!-- src: Bytes/Benchmarks/RESULTS.md "What the cores can do" (aese / aesmc 3 / 2; fused pair 3 per pair, 3.7–3.95 pairs; M1 Max); listings/aes-ctr-batches12.txt (Tools/loops BytesCrypto.o 'AES\.counterModeBatches12' --body, release object of BytesCrypto, Xcode 27.3, Swift 6.4.4: loops of 108, 108, 108, 132, 132, 156, 156, 132, 156 aesmc, 1,188 in all; each aesmc follows its aese); Bytes/Benchmarks/RESULTS.md "2026-11-27" ("every aesmc right after its aese (1,188 pairs, checked in the disassembly)") -->

The assembly listings in this document are ARM64 (the instruction set of Apple silicon) in the disassembler's syntax, as
Apple's tools print it. FOUNDATIONS' [Reading ARM64 assembly](FOUNDATIONS.md#3-reading-arm64-assembly) is the primer. On
the web version, hovering over or tapping an instruction explains it in general and links Arm's reference page; the
`;` comments here say what each line does in this code.

```asm
; AES.counterModeBatches12, loop 1 (AES-128, big-endian 32-bit counter): one block of the twelve.
; v8 is this block's working register, v0–v7, v16 and v17 hold the round keys, v19 the last round key
; (XORed after the last aese), v18 and v21 the batch's counter and this block's offset from it, and v31
; the data this block's keystream is combined with.
; Notation: ".4s" and ".16b" after a mnemonic say how the 128-bit register is cut into lanes: 4s is four
; 32-bit words, 16b is sixteen bytes. "v8, v8" means the result goes back into the register it read.
  add.4s   v8, v18, v21        ; this block's counter: the batch's counter plus its offset (per 32-bit word)
  rev32.16b v8, v8             ; reverse the bytes inside each 32-bit word: the counter to big-endian
  aese.16b v8, v0              ; round 1: AddRoundKey(k0), SubBytes, ShiftRows on the counter block
  aesmc.16b v8, v8             ; MixColumns, fused with the aese above
  aese.16b v8, v1              ; … rounds 2 to 9 alike (v2–v7, v16) …
  aesmc.16b v8, v8             ; MixColumns again, on the register aese just wrote
  aese.16b v8, v17             ; round 10: no MixColumns
  eor3.16b v31, v31, v8, v19   ; v31 = v31 ^ v8 ^ v19: plaintext ⊕ keystream ⊕ k10 in one instruction
```
<!-- src: listings/aes-ctr-batches12.txt loop 1 (0x110c–0x15a8, 296 instructions: 120 aese, 108 aesmc, 12 eor3, 12 rev32, 11 add.4s), lines at 0x11cc–0x1228 abridged; release object of BytesCrypto (Xcode 27.3, Swift 6.4.4), Tools/loops … --body -->

**Chains needed = latency × throughput.** One block's ten rounds are a chain: each round waits 3 cycles for the last. Blocks
in counter mode are independent (section [3.4](#34-counter-mode-and-its-three-layouts)): no chain runs across blocks. So the
core is busy only if enough chains are in flight to cover the latency: with c chains, at most c ÷ 3 pairs can start each
cycle. To reach the 3.7–3.95 a cycle the units can issue, it takes 3 × 3.7 to 3 × 3.95, about 11 to 12 chains; eight
chains cap the pair at 8 ÷ 3 = 2.7 a cycle (arithmetic on the table). The figure runs this for any count and any row of
the table.

The record shows the step from eight to twelve. With eight blocks in flight, a group of 128 bytes took about ten rounds
of 3 cycles plus the final XOR, about 32 cycles: 4 bytes a cycle, a 12.8 GB/s bound at 3.21 GHz, and AES-128-CTR measured
12 GB/s at 1 MB, at that bound. Twelve chains (`counterModeBatches12`) took AES-128-CTR at 1 MB from 85 to 70 µs (−18%,
15.1 GB/s) and AES-256-CTR from 120 to 90 µs (−25%), in BytesCompression's benchmarks at p25 (M1 Max). Against other
libraries the comparison of record is CryptoComparison's final run (M1 Max, p50), a different harness: there
CommonCrypto's assembly stays ahead at 1 MB, 78 µs against Bytes' 88 for AES-128 (BoringSSL 87), 1.13×, and 107 against
129 for AES-256 (CRYPTO-OPTIMIZATION [§9.1](CRYPTO-OPTIMIZATION.md#91-where-the-gap-is-and-what-it-is)). Counting the
rounds alone had predicted 1.5× from eight to twelve chains. Once the chains stop binding, issue binds: the rounds, the counter's `add` and
`rev32`, the last round, and the final XOR come to about 12.5 vector µops a block in all, so twelve blocks need 12 × 12.5
÷ 4 = 37.5 cycles of issue per 192 bytes, not the 30 the rounds alone would take (LESSONS.md **"Count every vector µop,
not just the bound you're attacking"**; CRYPTO-OPTIMIZATION
[§3.1](CRYPTO-OPTIMIZATION.md#31-aes-counter-mode-twelve-chains-in-flight)).
<!-- src: Bytes/Benchmarks/RESULTS.md "What the cores can do" paragraph (eight blocks, about 32 cycles a 128-byte group, 4 bytes a cycle or 12.8 GB/s at 3.21 GHz, measured 12 GB/s at 1 MB; M1 Max) and "2026-11-27: AES-CTR with 12 blocks in flight" (BytesCompression baselines ctr12-old-{1,2} → ctr12-new-{1,2}, p25: AES-128-CTR 85 / 84 → 70 / 69 µs, −18%, 15.1 GB/s; AES-256-CTR 120 → 90 µs, −25%; M1 Max); CryptoComparison/RESULTS.md "2026-11-28: the final run" (baseline cmp-final-optimized, M1 Max, p50), Behind table row "AES-CTR 1 MB" (88 / 129 µs, CommonCrypto 78 / 107, 1.13 / 1.21), BoringSSL's 87 µs from the same baseline; 12.5 vector µops a block in all: Bytes/Benchmarks/RESULTS.md "2026-11-27: AES-CTR with 12 blocks in flight" ("about 12.5 vector µops a block in all"; "37–38 cycles per 192 bytes at four vector µops a cycle"; 12 × 12.5 ÷ 4 = 37.5); 3 × 3.7 = 11.1, 3 × 3.95 = 11.85, 8 ÷ 3 = 2.67: probes/cf-c/vectors.mjs -->

<!-- viz: cf-chains -->
Blocks in flight against fused `aese`+`aesmc` pairs started a cycle (latency 3 cycles, at most 3.7–3.95 a cycle; M1
Max): n ÷ 3, capped.

| Blocks in flight | Pairs a cycle |
|---:|---|
| 1 | 0.33 |
| 4 | 1.33 |
| 8 | 2.67 |
| 11 | 3.67 |
| 12 | 3.7–3.95 (capped) |
| 16 | 3.7–3.95 (capped) |

Chains needed for each instruction (latency × throughput, arithmetic on the table above): vector `add`/`eor` 8; `pmull`
12; fused AES pair 11.1–11.85; `fmla.4s` 15.6–16; `sha256h` 2; `sha512h` 1; `sha1c` 1; scalar `mul` 6; `crc32x` 3.
<!-- /viz -->

**Registers.** Twelve blocks need their states, the round keys, and the counter's offsets in registers at once. AES-128
has 11 round keys and AES-256 15, so 11 + 12 or 15 + 12 (27) of the 32 vector registers hold keys and states if each
block has its own register (RESULTS.md "What the cores can do": "11 round keys and 12 states fit in 32 registers";
LESSONS.md: "12 states plus 15 keys fit with no spill"). The compiled loop does something slightly different, which the
listing shows: the twelve blocks are written one after another, each in `v8` (the first in `v31`), with the ten round
keys in `v0`–`v7`, `v16`, `v17`, the last key in `v19`, and the counter offsets in `v20` and up. The independence is still
there: block 2's `add.4s v8, v18, v21` does not read block 1's `v8`, so the core's **register renaming** gives each block
its own physical register and overlaps their chains (FOUNDATIONS [§1.3](FOUNDATIONS.md#register-renaming)). The loop has
no stack traffic (RESULTS.md 2026-11-27).

The key schedule needs no special instruction (ARM has no key-generation instruction for AES): `AES.init(key:)` computes
SubWord with `aese` (section [3.3](#33-aes-round-by-round-fips-197s-example)); the portable builds use the arithmetic S-box of
section [3.2](#32-gf2-another-field-behind-subbytes-and-mixcolumns).

### 8.3 `pmull` and GHASH

`pmull` multiplies the low 64-bit lanes of two registers **carry-less** (XOR in place of addition, section
[4.2](#42-gf2-and-ghash)) into a 128-bit result; `pmull2` does the same on the high lanes. BytesCrypto wraps them as
`bytes_pmull_low` and `bytes_pmull_high`. Both have 3 cycles of latency and issue four a cycle, the same throughput
as a vector `add` (table above).

One GHASH multiplication X·H in GF(2¹²⁸) (section 4.2) takes **three** of them by Karatsuba's trick: X₀·H₀ (`pmull`),
X₁·H₁ (`pmull2`), and (X₀ ⊕ X₁)·(H₀ ⊕ H₁) (`pmull` again), the middle term recovered by XORing the other two out. The
**reduction** modulo x¹²⁸ + x⁷ + x² + x + 1 takes **two** more, by the constant `0xC2…` (`reduceInVectors`). The GHASH
block arrives in GCM's byte order and must be reversed (`reverse16` in `AESGCM.swift`: `bytes_rev64` then `bytes_ext8`, a `rev64` then an `ext`), and the
two halves are swapped with `ext`; `eor3` (a three-way `^` in Swift) adds three terms in one instruction. Aggregation (section 4.2) needs only one
reduction for eight blocks: the stitched seal loop has 18 `pmull` and 8 `pmull2`, three per block for eight blocks and
two for the one reduction.

```asm
; AESGCM.sealBatches: one of the eight blocks' GHASH products (against its power of H in v7).
; v20 holds the block X being multiplied; v19, v17 and v18 accumulate the low, high and middle Karatsuba
; products; x20 and x21 are scratch general registers. Notation: "mov.d x20, v20[1]" reads lane 1 (the upper
; 64 bits) of a vector register, "fmov x21, d20" reads lane 0 (d20 is the low 64 bits of v20), "[sp, #0x30]" is
; the memory 48 bytes above the stack pointer, and ".1q" means the register is one 128-bit lane.
  rev64.16b v20, v20         ; reverse the bytes inside each 64-bit half: GCM's byte order …
  ext.16b   v20, v20, v20, #0x8   ; … then swap the halves: the block as one 128-bit integer
  mov.d     x20, v20[1]      ; X₁ (the upper half) to a general register,
  fmov      x21, d20         ; X₀ (the lower half) to another, for the middle term below
  pmull.1q  v21, v20, v7     ; X₀·H₀: carry-less product of the two lower halves, a 128-bit result
  eor.16b   v19, v19, v21    ; summed (XOR is carry-less addition) with the other blocks' low products
  pmull2.1q v20, v20, v7     ; X₁·H₁: carry-less product of the two upper halves
  eor.16b   v17, v17, v20    ; summed with the other blocks' high products
  eor       x20, x21, x20    ; X₀ ⊕ X₁ in a general register
  fmov      d20, x20         ; moved back into the low lane of v20 (its upper lane becomes zero)
  ldr       q1, [sp, #0x30]  ; load (H₀ ⊕ H₁) for this power of H from the stack
  pmull.1q  v20, v20, v1     ; the Karatsuba middle product (X₀ ⊕ X₁)·(H₀ ⊕ H₁)
  eor.16b   v18, v18, v20    ; summed with the other blocks' middle products
; … after the eight blocks, the reduction, mostly in general registers:
  extr      x23, x20, x22, #0x3f   ; x23 = the pair x20:x22 shifted right by 63 bits: this line and the next
  extr      x20, x21, x20, #0x3f   ;   shift the 256-bit product left by one (GCM's reflected bit order)
  …
  lsl       x19, x19, #1     ; the lowest word shifted left by one
  fmov      d17, x19         ; into the low lane of v17, ready for pmull
  fmov      d18, x7          ; the constant 0xC2… from x7, likewise
  pmull.1q  v17, v17, v18    ; first fold: multiply by the reduction constant
  …                          ; its halves XORed in general registers; v17 and v19 rebuilt
  pmull.1q  v17, v17, v18    ; second fold, by the same constant
  …                          ; v18 rebuilt from general registers
  eor3.16b  v1, v18, v17, v19     ; v1 = v18 ^ v17 ^ v19: the reduced 128-bit result
```
<!-- src: listings/aes-gcm-batches.txt AESGCM.sealBatches loop 1 (0xba38–0xc13c, 450 instructions; 18 pmull.1q, 8 pmull2.1q, 120 aese, 111 aesmc), lines 0xbb10–0xbb40 (one block) and 0xbce8–0xbd2c (the reduction: 0xbce8, 0xbcec, 0xbcf4, 0xbcf8, 0xbcfc, 0xbd00, 0xbd1c, 0xbd2c shown, the general-register instructions between them elided), abridged; release object of BytesCrypto (Xcode 27.3, Swift 6.4.4), Tools/loops … --body -->

The reduction itself runs mostly in general registers: the shift by one (`extr`, `lsl`) and the folding XORs, with only
the two `pmull`s by `0xC2…` and the final `eor3` in vectors. The middle term's X₀ ⊕ X₁ is computed in general registers
too, not in a vector: the compiler's choice, and the better one
here. Forcing it into vectors with `ext` made GCM open 18% slower, because the loop is bound by vector throughput and the
integer pipes are free capacity (LESSONS.md **"The compiler's scalarization can be the better code"**, M1 Max).

**Why the stitched loop is not waiting on a chain.** AES-GCM puts eight blocks' AES rounds and the previous eight
blocks' GHASH in one loop body (CRYPTO-OPTIMIZATION
[§3.2](CRYPTO-OPTIMIZATION.md#32-aes-gcm-stitching-aggregated-ghash-and-the-short-path)). The compiled loop is not
interleaved instruction by instruction: it does the eight GHASH products and their reduction first, then the AES rounds
(the listing above, then `rev32` and the `aese`s from `0xbd34` on), and the out-of-order core overlaps the two. It runs
about 65 cycles a 128-byte group against 32 for the AES chains alone, which looks like a chain that binds. It is not: the CPU counters show
67% of issue slots retiring useful work at 2.30 SIMD instructions a cycle (the CTR loop: 2.64), and shortening the GHASH
recurrence cut 6–8% of instructions and no time (M1 Max). The loop is busy, not waiting.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-27: … GCM measured and left" (about 65 cycles a group against 32; 67% of slots, 2.30 SIMD instructions a cycle, CTR's 12-block loop 2.64; instructions −6–8%, time unchanged; ext forcing slowed open 18%, 158 → 188 µs at 16 KB; M1 Max) -->

### 8.4 SHA instructions

SHA-256's compression (section [5.2](#52-sha-256-schedule-rounds-and-sha-512s-pairing)) is 64 rounds over eight 32-bit
state words a…h, with a message schedule of 64 words. ARM does four rounds in two instructions:

- `sha256h` takes ABCD (its first operand, which it overwrites), EFGH, and four words of W + K, and returns the new ABCD;
- `sha256h2` takes EFGH (overwritten), the *old* ABCD, and the same W + K, and returns the new EFGH;
- `sha256su0` and `sha256su1` compute the next four schedule words from the previous sixteen.

So a quad of rounds is `wk = w + k`, `abcd′ = sha256h(abcd, efgh, wk)`, `efgh′ = sha256h2(efgh, abcd, wk)`. Because
`sha256h` writes its own first operand, the old ABCD that `sha256h2` needs must be copied first
(`SHA256.compressWithInstructions`). The listing shows the copy:

```asm
; SHA256.compressWithInstructions, quads 1 and 2 (v1 = ABCD, v0 = EFGH at the block's start).
; v30, v29, v28, v27 hold the sixteen message words, four to a register (v30 the first four, v29 the
; next four), and v2, v3 the first round constants K. Notation: "q8" is the same register as v8, named as
; one 128-bit value. Instructions that overwrite their first operand (sha256h, sha256h2, sha256su0) are why
; the copies with mov are needed.
  add.4s     v31, v30, v2      ; W[0..3] + K[0..3], four 32-bit adds at once
  mov.16b    v8, v1            ; copy ABCD (sha256h will overwrite its first operand)
  sha256h.4s q8, q0, v31       ; four rounds: the new ABCD, into the copy
  mov.16b    v26, v0           ; copy EFGH (sha256h2 will overwrite its first operand)
  sha256h2.4s q26, q1, v31     ; the same four rounds: the new EFGH, from the old ABCD in v1
  sha256su0.4s v30, v29        ; schedule, first half (mixes W[0..3] with W[4..7])
  sha256su1.4s v30, v28, v27   ; schedule, second half: W[16..19]
  add.4s     v31, v29, v3      ; W[4..7] + K[4..7]
  mov.16b    v9, v8            ; copy ABCD again (the new ABCD from above is this quad's input)
  sha256h.4s q9, q26, v31      ; … and run sha256h on the fresh copy
  sha256h2.4s q26, q8, v31     ; the new EFGH, from the previous ABCD in v8
```
<!-- src: listings/sha-instructions.txt, specialized static SHA256.compressWithInstructions(_:blocks:), loop 1 (0xb9bd0–0xb9d5c, 100 instructions: 16 sha256h, 16 sha256h2, 12 sha256su0, 12 sha256su1, 18 add.4s, 17 mov.16b), lines 0xb9bec–0xb9c14; release object of BytesCrypto (Xcode 27.3, Swift 6.4.4); operand roles per Arm's SHA256H and SHA256H2 pages -->

`sha256h` has 4 cycles of latency and starts one every 2 cycles; `sha512h` 2 and one every 2; `sha1c` 4 and one every 4
(table above). A block of SHA-256 is 100 instructions in the listing's loop and took 92.8 cycles on the M1 Max against
the libraries' 82–83. The difference is the copy: LLVM runs each `sha256h` on a register that was *just* copied, where
BoringSSL copies ABCD for `sha256h2`'s operand and runs both in place:

```asm
; BoringSSL, sha256-armv8-apple.S (as swift-crypto ships it): one quad.
; v0 = ABCD, v1 = EFGH, v16 = W + K for these four rounds. This file uses LLVM's operand syntax, where the
; arrangement goes on each register ("v16.4s") instead of on the mnemonic ("sha256h.4s v0, v1, v16").
  orr  v2.16b, v0.16b, v0.16b   ; copy ABCD for sha256h2 (OR of a register with itself is a move)
  sha256h  v0, v1, v16.4s       ; ABCD updated in place (the copy is not its input)
  sha256h2 v1, v2, v16.4s       ; EFGH in place, from the copy of the old ABCD in v2
```
<!-- src: TestData/swift-crypto/Sources/CCryptoBoringSSL/gen/bcm/sha256-armv8-apple.S lines 1077–1079 (the file encodes the SHA instructions as .long words with the mnemonics in comments: "sha256h v0.16b,v1.16b,v16.4s", "sha256h2 v1.16b,v2.16b,v16.4s"); CRYPTO-OPTIMIZATION §3.5 quotes the same sequence -->

A C probe with BoringSSL's assignment pinned by
inline assembly ran 85.1 cycles a block against 93.4 for the same C without it, and no Swift source order changed LLVM's
choice (LESSONS.md **"A destructive instruction run on a just-copied register costs latency"**; CRYPTO-OPTIMIZATION
[§3.5](CRYPTO-OPTIMIZATION.md#35-sha-hardware-rounds-constants-and-the-register-assignment-limit)).
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 5, the hashes" (92.8 cycles a block, libraries ~82–83, 100 instructions a block; C probe 85.1 against 93.4; idle M1 Max per that file's header); listings/sha-instructions.txt (100 instructions); RESULTS.md "What the cores can do" (latencies, throughputs) -->

SHA-1 has `sha1c`, `sha1p`, and `sha1m` (four rounds each with the choose, parity, and majority functions), `sha1h` (a
rotation left by 30: `SHA1.compressWithInstructions` applies it to A to get the next group's E), and `sha1su0`/`sha1su1`; its loop is 107 instructions a block. SHA-512 and SHA-384 use `sha512h` and
`sha512h2` (two rounds each) and `sha512su0`/`sha512su1` (two schedule words): 40 of each round instruction for 80
rounds, 462 instructions in the listing's loop (the record from 2026-11-19 counted 489 a block, M3 Ultra). Every one of
these loops is a single chain through the state, one block after another: no instruction choice changes that, only
hashing several independent messages at once would (section 8.8). `cf-sha256`'s instruction view
([§5.2](#52-sha-256-schedule-rounds-and-sha-512s-pairing)) steps through one quad.
<!-- src: listings/sha-instructions.txt (SHA512Core.compressWithInstructions loop 1: 462 instructions, 40 sha512h, 40 sha512h2, 32 sha512su0, 32 sha512su1; SHA1.compressWithInstructions loop 1: 107 instructions, 5 sha1c, 10 sha1p, 5 sha1m, 20 sha1h); Bytes/Benchmarks/RESULTS.md "Crypto cleanup (2026-11-19)" ("489 instructions a block", M3 Ultra); Bytes/Sources/CBytesCrypto/include/CBytesCrypto.h SHA-1 and SHA-512 wrappers' doc comments -->

### 8.5 NEON for ARX: ChaCha20 across lanes

ChaCha20 (section [4.4](#44-chacha20-add-rotate-xor)) has no special instructions: it is **ARX**, additions, rotations,
and XORs on 32-bit words, which NEON's ordinary lanes do well. The trick is the layout. One SIMD register holds word i of
four *different* blocks (counters c, c + 1, c + 2, c + 3 in word 12), so every step of a quarter round is one vector
instruction for four blocks, and the 16 words of four blocks take 16 registers. Eight blocks use `SIMD8<UInt32>`, two
registers a word, all 32 vector registers (`ChaCha20.xor`). At the end, a 4 × 4 transpose turns "word i of each block"
back into "each block's 16 words" (`xorTransposed`). `cf-chacha` in section 4.4 draws the layout.

NEON has no rotate instruction. A rotation left by k is `shl` by k, then `usra` (unsigned shift right by 32 − k and
accumulate, which adds, and the two parts share no bits); the rotation by 16 is a single `rev32.8h`, which swaps the
halves of each word:

```asm
; ChaCha20Poly1305.seal, one quarter-round step on four blocks' words.
; Each register holds one state word (a, b, c or d of the quarter round) for four blocks, one block per
; 32-bit lane: v9 is a, v27 and v26 hold b, v24 is c, v29 holds d. The compiler renames them as it goes, so
; the same variable lives in different registers on different lines. Notation: ".4s" is four 32-bit lanes,
; ".8h" eight 16-bit lanes; "#0xc" is the constant 12 in hexadecimal.
  add.4s   v9, v9, v27          ; a += b, in all four lanes
  eor.16b  v29, v9, v29         ; d ^= a (XOR does not care about lane size)
  rev32.8h v29, v29             ; d <<<= 16: swap each word's halves
  add.4s   v24, v29, v24        ; c += d
  eor.16b  v26, v24, v27        ; b ^= c
  shl.4s   v27, v26, #0xc       ; b <<<= 12: shift left 12 …
  usra.4s  v27, v26, #0x14      ; … plus b >> 20 (shift right 20, added into v27: the two parts share no bits)
  add.4s   v9, v27, v9          ; a += b
  eor.16b  v26, v9, v29         ; d ^= a
  shl.4s   v29, v26, #0x8       ; d <<<= 8: shift left 8 …
  usra.4s  v29, v26, #0x18      ; … plus d >> 24
```
<!-- src: listings/chacha-seal.txt, ChaCha20Poly1305.seal(_:nonce:authenticating:), loop 5 (0x146b4–0x14898, 122 instructions: 32 add.4s, 32 eor.16b, 24 shl.4s, 24 usra.4s, 8 rev32.8h), lines 0x146c0–0x146f4 abridged; release object of BytesCrypto (Xcode 27.3, Swift 6.4.4) -->

**Rejected:** a rotation by 8 as a byte shuffle (`tbl`), one instruction instead of two. Its table needed a register,
and in a loop that uses all 32 that forced spills: the double round went from 264 to 323 instructions (RESULTS.md, M3
Ultra; reverted).
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-18, crypto in Swift, TLS 1.3, parallel sealing…" › "Tried and reverted" ("ChaCha20's rotate by 8 as a tbl (double round 264 → 323 instructions: the table's register forced spills)"), M3 Ultra -->

**Why eight blocks.** With four blocks, each quarter round's steps are four dependent chains of 2- and 3-cycle vector
instructions, which leave half the vector pipes idle; eight blocks are eight chains. Going from four to eight took
ChaCha20-Poly1305 at 1 MB from 1.00 to 1.34 GB/s in the harness of the time (M3 Ultra).
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-15…" › "ChaCha20-Poly1305 against CryptoKit" bullet ("ChaCha20 eight blocks at a time (SIMD8<UInt32>, all 32 NEON registers: four blocks are four dependent quarter-round chains and leave half the vector pipes idle) 1.00 → 1.34"), M3 Ultra -->

**When not to vectorize.** scrypt's Salsa20/8 (section [5.6](#56-scrypt)) is ARX too, but a single scrypt lane has one
block in flight: each Salsa20/8 starts from the previous one's output. Vectorizing *within* the block (four words a
register, Percival's layout) turns each step into four dependent vector instructions of 2–3 cycles, where the scalar step
is two 1-cycle ones (`add`, then `eor` with a rotated operand): 16.5 ms scalar against 49.2 ms vector for the ROMix kernel
at N = 2¹⁴, r = 8 (M3 Ultra). Lanes pay for independent work, not for one chain.
<!-- src: Bytes/Benchmarks/RESULTS-scrypt-x509.md "Salsa20/8: scalar beats vector here" (16.5 ms ~127 cycles per Salsa20/8 scalar; 49.2 ms ~380 cycles SIMD4<UInt32>; M3 Ultra) -->

### 8.6 Integer multiply, carries, and flags

Big-number arithmetic (RSA, the curves' fields, Poly1305) runs on scalar integer instructions:

- `mul x, a, b` gives the low 64 bits of a·b, `umulh x, a, b` the high 64 bits: together the 128-bit product
  (`multipliedFullWidth` in Swift). `mul` has 3 cycles of latency and issues two a cycle (table above; `umulh` was not
  measured).
- `adds` adds and sets the **carry flag** C; `adcs` adds two registers *and* C and sets C again; `adc` uses C without
  setting it; `subs`, `sbcs`, `sbc` are the same for subtraction, with C meaning "no borrow". `cinc x, y, hs` adds 1 when C
  is set; `cset w, hs` writes C into a register (FOUNDATIONS [§3.4](FOUNDATIONS.md#34-compare-branch-and-select)).

A column of a product scan (section [2.2](#22-big-integers-as-limbs)) adds many 128-bit products into a three-limb
accumulator, and every add must wait for the carry of the one before: a **carry chain**. Each `adcs` reads the flag the
previous instruction wrote, so a column of n products is a chain of about n links even when all the multiplications can
run at once. `RSAModulus.Column` splits the chain: consecutive products go to two accumulators (t and u), merged once per
column, so each chain is half as long. That took 3–5% fewer cycles at 2048 bits and 8–10% at 4096, for 2–3% more
instructions (M3 Ultra). Here is the compiled loop, four products an iteration; `x8`, `x9` are one accumulator, `x20`,
`x19` the other, and `x7` the carries out of both:

```asm
; RSAModulus.multiply (one specialization), loop 2: Σ x[k]·y[−k], two products of four shown.
; x8, x9 are one accumulator's low and middle limbs, x20, x19 the other's, x7 the limb above both
; (the carries out). Registers like x25 are reused for different values on different lines.
; Notation: "adds" is add and set the carry flag C; "adcs" adds the two registers plus C and sets C again;
; "hs" ("higher or same") is the condition "C is set". A multiplication's 128-bit product is two instructions:
; "umulh" (the high 64 bits) and "mul" (the low 64 bits).
  umulh x30, x27, x25      ; x30 = high 64 bits of x27 · x25: the high half of product k
  mul   x25, x27, x25      ; x25 = low 64 bits of the same product: the low half
  adds  x8, x25, x8        ; t₀ += low,  sets C
  adcs  x9, x30, x9        ; t₁ += high + C
  cset  w25, hs            ; w25 = 1 if C is set: keep t's carry out (a w register write zeroes x25's top half)
  umulh x27, x28, x26      ; product k + 1: high half …
  mul   x26, x28, x26      ; … and low half
  adds  x20, x26, x20      ; … into the other accumulator: u₀ += low
  adcs  x19, x27, x19      ; u₁ += high + C
  adc   x7, x7, x25        ; top += both carries: x25 (the first chain's) plus C (this chain's)
```
<!-- src: listings/rsa-multiply.txt, the first specialized static RSAModulus.multiply(_:_:_:_:_:into:), loop 2 (0xaa404–0xaa470, 28 instructions: 4 ldp, 4 mul, 4 umulh, 4 adds, 4 adcs, 2 cset, 2 adc), lines 0xaa40c–0xaa430; release object of BytesCrypto (Xcode 27.3, Swift 6.4.4); Bytes/Sources/BytesCrypto/RSA.swift RSAModulus.Column doc comment; Bytes/Benchmarks/RESULTS-rsa.md "v6 → v8, two carry chains" (3–5% fewer cycles at 2048 bits, 8–10% at 4096, 2–3% more instructions; M3 Ultra) -->

Poly1305 (section [4.5](#45-poly1305-the-field-2--5)) runs on these scalar instructions too, deliberately: in the
stitched ChaCha20-Poly1305 loop its `mul`/`umulh`/`adds` chain uses the integer pipes while ChaCha20 fills the vector
pipes (CRYPTO-OPTIMIZATION [§3.4](CRYPTO-OPTIMIZATION.md#34-poly1305-limbs-and-stitching-with-chacha20)).

<!-- viz: cf-carry-chain -->
One accumulator (`RSAModulus.multiply`'s remainder loop, one product an iteration): every product's `adds` waits for the
previous product's.

```asm
  umulh x26, x25, x24     ; x26 = high 64 bits of x25 · x24
  mul   x24, x25, x24     ; x24 = low 64 bits of the same product
  adds  x8, x24, x8       ; t₀ += low   (waits for the previous adds)
  adcs  x9, x26, x9       ; t₁ += high + C
  cinc  x7, x7, hs        ; top += C: x7 + 1 if the carry flag is set, else x7 unchanged
```

Two accumulators (loop 2): products alternate between (`x8`, `x9`) and (`x20`, `x19`), two chains of half the length,
merged once per column. In the figure's dependency model (`mul`, `umulh` 3 cycles; the adds 1, the scalar `add`
calibration; unlimited issue), a column of 16 products has its result ready at cycle 21 with one accumulator and 15 with
two.

A four-limb subtraction's borrows (probe `borrow.swift`, Swift 6.4.4 -O): through `UInt128`'s bit 127, 17 instructions,
a middle limb `subs`, `ngc`, `adds`, `adc`, `asr`; through two `subtractingReportingOverflow` calls combined with `|`,
`subs`, three `sbcs`, `cset`.
<!-- /viz -->
<!-- src: model results: probes/cf-c/figure-logic.mjs running viz/cf-c.js's program and dependency model (one accumulator: ready at 9, 13, 21 for 4, 8, 16 products; two: 9, 11, 15; every sum checked against BigInt); listings/rsa-multiply.txt loop 3 (0xaa4ac–0xaa4cc: ldr, ldr, umulh, mul, adds, adcs, cinc, subs, b.ne) and loop 2; probes/cf-c/borrow.swift and borrow.s (xcrun swiftc -O -parse-as-library -emit-assembly, Swift 6.4.4) -->

**The recorded surprises.** Section 2 gives the arithmetic; how Swift compiles it decided much of the speed (LESSONS.md
"Beating BoringSSL: what Swift can and can't reach", M1 Max):

- **"Borrows through UInt128's bit 127 compile badly"**: a subtract-with-borrow written as (a − b − borrow) >> 127 on
  `UInt128` became five instructions a limb (`subs`, `ngc`, `adds`, `adc`, `asr`); two `subtractingReportingOverflow`
  calls became one `sbcs`. P-256's ECDH lost 13% of its instructions to the first form alone. A probe for this document
  reproduces both forms (the figure's third view). Additions through `UInt128` compile fine to `adcs`.
- **"Interleaved carry chains make LLVM save the flags"**: there is one carry flag, and when two chains interleave, LLVM
  may save and restore it (`mrs`/`msr NZCV`). Folding a chain into its neighbour removed the saves (−10% instructions) and
  cost 3.5% of the cycles, because the rounds then waited on each other.
- clang's `__builtin_addcll` in an `always_inline` C function did better than the `UInt128` Swift form: −12% cycles a
  P-256 ECDH (`bytes_p256_multiply`, until 2026-12-12). The same intrinsics written through `Builtin` in Swift then
  matched the C's instructions and took 4% fewer cycles (LESSONS.md, 2026-12-12).
- **"Dedicated squares and fewer instructions can lose"**: P-256's square (10 products instead of 16) took fewer
  instructions and more cycles, in Swift and in C; its doubling shifts form one serial chain.

Where the C product ran (until 2026-12-12), it was inlined and fully unrolled: every specialized P-256 function
contained it as straight-line code (`JacobianPoint.doubled` for P-256 is about 1,240 instructions with no loop and no
call), and the −12% was measured with that code. What follows describes that C. The release object also held one
standalone copy, `listings/p256-multiply-c.txt`,
called (`bl _bytes_p256_multiply`) only from `P256Field`'s generic protocol witnesses for `*` and `squared`, the
unspecialized path. That copy has its loops rolled (a row loop over a counter to `0x20`, a reduction loop, a carry loop)
and its limbs in stack arrays, because the Release build compiles the header's code with `optsize` and LLVM doesn't
fully unroll under `optsize`; the inlined copies take their callers' attributes and unroll. In the standalone copy each
reduction round's m·p₃ appears as a `umulh` for the high half and a shift-and-subtract (`sub x16, x15, x15, lsl #32`)
for the low half: the compiler's strength reduction of the source's one full-width multiply.
<!-- src: LESSONS.md "Beating BoringSSL: what Swift can and can't reach (2026-11-28, later)" bullets as named (five instructions; 13%; −10% instructions, +3.5% cycles; __builtin_addcll −12% cycles an ECDH; dedicated squares); listings/README.md "bytes_p256_multiply: inlined and unrolled where it runs, rolled in its one out-of-line copy" (corrected 2026-11-29: JacobianPoint.doubled for P-256 about 1,240 straight-line instructions; the function's LLVM attributes alwaysinline … optsize); Tools/calls listings/BytesCrypto.o "JacobianPoint\.doubled" --callee bytes_p256 (no calls) and "P256Field" --callee bytes_p256_multiply (the witnesses for squared and *); listings/p256-multiply-c.txt (xcrun objdump --disassemble-symbols=_bytes_p256_multiply: L1 loop cmp x16, #0x20; L2; L3; stack arrays; umulh x15, x15, x12 and sub x16, x15, x15, lsl #32); Bytes/Sources/CBytesCrypto/include/CBytesCrypto.h bytes_p256_multiply -->

Instructions are not cycles in this code. A carry chain is latency-bound, so removing instructions from it often changes
nothing, and adding a few to split it can win (FOUNDATIONS [§5.1](FOUNDATIONS.md#51-instructions-cycles-and-time)). Judge
carry-chain changes by cycles.

### 8.7 What the portable builds do instead

BytesCrypto has three builds (CRYPTO-OPTIMIZATION
[§3.12](CRYPTO-OPTIMIZATION.md#312-the-portable-builds-bitsliced-aes-ghash-by-integer-products-renamed-rounds)). The
optimized build uses the instructions above. The two portable builds, the `Portable` trait and the build with default
traits off, compile the same Swift without them: `CBytesCrypto.h` defines nothing when `BYTES_PORTABLE` is set, and
with default traits off the C target is not linked at all (`Package.swift`). Each replacement had to be constant time
too, which rules out the fast table-driven code most textbooks show (section 9). The instructions are also a property of
the target CPU the compiler is told to build for: Linux's arm64 baseline (`armv8-a`) has no AES, CRC, or dot-product
instructions, which the Mac's `apple-m1` target has, so the header's feature guards left the wrappers out there until
the build passed `-Xswiftc -target-cpu -Xswiftc apple-m1 -Xcc -mcpu=apple-m1`.
<!-- src: LESSONS.md "Swift on Linux in Apple's `container` (2026-12-13)" ("Linux's arm64 baseline (armv8-a) lacks CRC, AES, and DotProd, which arm64 macOS's `apple-m1` has"; the flags quoted; the failure was in `CBytesCRC`'s header, whose `__ARM_FEATURE_CRC32` guard is the same kind as `CBytesCrypto.h`'s `__ARM_FEATURE_AES`) -->

- **AES without `aese`: bitslicing.** A table S-box indexes memory by a secret byte (section [3.2](#32-gf2-another-field-behind-subbytes-and-mixcolumns)).
  **Bitslicing** instead stores bit i of every byte in one word: four blocks' 64 bytes become eight 64-bit "planes", plane
  i holding bit i of all 64 bytes, and the S-box becomes a Boolean circuit of ANDs and XORs evaluated on all 64 bytes at
  once. `AESBitsliced.swift` is BearSSL's `aes_ct64` (after Käsper and Schwabe) with Boyar and Peralta's 113-gate S-box
  circuit. Every byte runs the same instructions, and nothing is indexed: constant time by construction.
- **GHASH without `pmull`: integer products.** Carry-less multiplication from ordinary multiplication: keep only every
  fourth bit of each operand (masks `0x1111…`, `0x2222…`, `0x4444…`, `0x8888…`), so the carries of an integer multiply
  land in the three bits between and never reach the next counted bit, then mask them away
  (`FieldElement.multiplyByIntegerProducts`, BearSSL's `ghash_ctmul64`). Integer multiplication is constant time on the
  CPUs this runs on (its doc comment).
- **SHA without `sha256h`: renamed rounds.** The rounds unrolled in Swift with the state variables renamed instead of
  shifted (section [5.2](#52-sha-256-schedule-rounds-and-sha-512s-pairing)). Hashing has no secret-dependent indexing to
  begin with.
<!-- src: Bytes/Sources/BytesCrypto/AESBitsliced.swift header (aes_ct64 after Käsper and Schwabe; Boyar and Peralta's 113-gate circuit; planes as a struct's eight fields); Bytes/Sources/BytesCrypto/AESGCM.swift FieldElement.multiplyByIntegerProducts (masks 0x1111…, 0x2222…, 0x4444…, 0x8888…; "Constant time (integer multiplication is, on the CPUs this runs on); the portable builds' GHASH"); Bytes/Sources/CBytesCrypto/include/CBytesCrypto.h (#if … !defined(BYTES_PORTABLE)); Bytes/Package.swift (CBytesCrypto only with the HardwareCrypto trait); CryptoComparison/RESULTS.md phase 9 ("Portable AES is BearSSL's aes_ct64 bitsliced cipher, GHASH its ghash_ctmul64") -->

| Instruction | Portable replacement | Optimized | Portable | M1 Max, 1 MB |
|---|---|---:|---:|---|
| `aese`, `aesmc` | bitsliced AES, four blocks a pass | 88 µs | 4.3 ms | AES-128-CTR: about 49× (arithmetic) |
| `aese`, `pmull` | bitsliced AES and integer-product GHASH | 177 µs | 5.7 ms | AES-128-GCM seal |
| `sha256h` family | unrolled rounds | 476 µs | 3,131 µs | SHA-256 |
<!-- src: Tools/bench-table CryptoComparison, baseline cmp-final-optimized (M1 Max, p50): AES-128-CTR 1 MB: Bytes 88 µs, AES-128-GCM seal 1 MB: Bytes 177 µs, SHA-256 1 MB: Bytes 476 µs; CryptoComparison/RESULTS.md "2026-11-28: phase 9, the portable builds" (baselines cmp-portable-noasm-aes2, -sha; M1 Max): AES-128-CTR 1 MB 4.3 ms, AES-128-GCM seal 1 MB 5.7 ms, SHA-256 1 MB 3,131 µs; 4.3 ms ÷ 88 µs = 48.9 is arithmetic on the two records (probes/cf-c/vectors.mjs) -->

The portable AES rows are ahead of BoringSSL's own portable C build on the same machine (AES-128-CTR 4.3 against 5.7 ms,
GCM seal 5.7 against 7.9 ms); portable SHA-256 is 1.08× behind it.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 9, the portable builds" (M1 Max): AES-128-CTR 1 MB 4.3 ms vs BoringSSL NoAsm 5.7 ms; AES-128-GCM seal 1 MB 5.7 vs 7.9 ms; SHA-256 1 MB ratio 1.08 -->

### 8.8 Chains, throughput, and the vocabulary of FOUNDATIONS §1.2

Every algorithm in this document reduces to the same question: what is independent, and what is a chain? A chain runs
at one link per latency, whatever the CPU's width; independent work fills the width. Little's law says how many
independent chains it takes: latency × throughput (section 8.2). The table puts BytesCrypto's algorithms side by side.

| Algorithm | Independent | A chain | Chains needed (latency × throughput) | What BytesCrypto does |
|---|---|---|---|---|
| AES-CTR | every block | one block's rounds | 11–12 (fused pair: 3 × 3.7–3.95) | twelve blocks in flight (`counterModeBatches12`) |
| AES-GCM | AES blocks; GHASH products against H¹…H⁸ | GHASH's running y, one reduction a group | AES 11–12, `pmull` 12 | eight blocks, AES stitched with GHASH, one reduction per eight |
| ChaCha20 | every block | one block's quarter-round steps | 2- and 3-cycle vector steps, 4 pipes | eight blocks in `SIMD8<UInt32>` |
| Poly1305 | nothing within a message | h ← (h + m)·r, block after block | one | scalar, hidden under ChaCha20's vector work |
| SHA-1/256/512 | separate messages only | the state through every block | `sha256h` 4 × 0.5 = 2 | one message at a time |
| HMAC, PBKDF2 | separate MACs only | each iteration's hash | as SHA | one chain; the keyed state reused |
| scrypt | the p lanes | ROMix: Salsa20/8 after Salsa20/8 | one per lane | scalar Salsa20/8; lanes on cores |
| EC field multiply | the products inside a multiplication | the reduction's carries | `mul` 3 × 2 = 6 | rows of independent products, carries in C |
| RSA | products in a column | the column's carries | | two accumulators per column |
<!-- src: rows from sections 8.2–8.6 and their sources; chains needed: arithmetic on Bytes/Benchmarks/RESULTS.md "What the cores can do" (M1 Max); Bytes/Sources/BytesCrypto/AES.swift counterModeBatches12, AESGCM.swift sealBatches, ChaCha20Poly1305.swift, Scrypt.swift, RSA.swift RSAModulus.Column; CRYPTO-OPTIMIZATION §3 for each -->

The pattern repeats: where the algorithm has independent work, BytesCrypto keeps enough of it in flight to cover the
latency (AES, GHASH, ChaCha20); where it has one chain, it keeps that chain short and puts it on whichever pipes are
otherwise idle (Poly1305 beside ChaCha20, the GCM middle term in general registers); and where a single chain is all
there is (SHA, scrypt's lane), only more messages or lanes would help, which the API offers as multi-core entry points
(CRYPTO-OPTIMIZATION [§6.6](CRYPTO-OPTIMIZATION.md#66-tls-records-and-scrypt)).

## 9. Constant time

A **side channel** is information a computation gives away besides its output: its time, its power draw, the cache
lines it leaves warm. A **timing attack** recovers a secret from how long operations take, and it needs nothing but a
clock: a network peer measuring responses, or another process on the same core. Code is **constant time** when nothing
an attacker can observe about its timing depends on a secret: not the instructions it runs, not the memory addresses it
touches, not the time any single instruction takes. This section says what can leak, the techniques that prevent it, what
the CPU's Data Independent Timing mode adds, what BytesCrypto leaves variable time on purpose, and how the repository
checks its claims, including what those checks cannot see. CRYPTO-OPTIMIZATION
[§4](CRYPTO-OPTIMIZATION.md#4-constant-time-in-practice) is the same material from the code's side.

### 9.1 What can leak

| Source | How it leaks | Where it would show up here |
|---|---|---|
| **Branches** on secret data | different instructions run; a mispredicted branch costs cycles (FOUNDATIONS [§1.5](FOUNDATIONS.md#15-branches-prediction-and-mispredicts)) | skipping work for zero bits of a private scalar; a short-circuit test on a borrow |
| **Memory addresses** from secret data | the cache lines touched; an attacker on the same core or cache evicts lines and times its own reloads (**Prime+Probe**) or flushes shared lines and times reloading them (**Flush+Reload**) | a table S-box; a precomputed table of points indexed by a key's digit |
| **Variable-time instructions** | an instruction may take longer for some operands than others; which ones, and by how much, is the CPU's business (section 9.3) | secret arithmetic on an instruction outside the CPU's data-independent set |
| **Early exits** | a comparison that stops at the first difference says how many leading bytes matched | comparing an authentication tag |

The attacker modeled here can run code on the same machine or measure time over a network. BytesCrypto claims nothing
against speculative execution attacks, power or electromagnetic analysis, or fault injection, though its hedged ECDSA
nonces (section [6.7](#67-ecdsa-and-its-nonces)) blunt fault attacks on the nonce.

### 9.2 Techniques

**Masks instead of branches.** A **mask** is a word of all ones or all zeros. Selecting with one costs the same
instructions whichever way it goes:

```text
select(a, b, m) = (a & ~m) | (b & m)       m = 0: a;   m = all ones: b
zeroMask(v)     = ((v | −v) >> 63) − 1      all ones exactly when v = 0
```

`zeroMask` (`ECField.swift`) has no branch: v | −v has its top bit set exactly when v ≠ 0. `P256Field.select` (for
P-256) and `Residue.select` (for P-384) apply a mask limb by limb, and `JacobianPoint.select` applies them to all three
coordinates of a point. The conditional subtraction after a Montgomery product subtracts p, then keeps the old value or
the difference by a mask built from the borrow (section [2.4](#24-constant-time-arithmetic-in-one-paragraph-forward-to-9)).
A probe shows that writing the mask out is what matters, not the words chosen: Swift compiles `a & ~mask | b & mask` to
`bic`, `and`, `orr`, and an `if` with work on one side to `mul`, `cmp`, `csel` (no branch either, here); but the same
four-limb borrow chain written with `o1 || o2` instead of `o1 | o2` compiles to **branches on the borrows**, nine
conditional branches for four limbs, where the `|` form is `subs`, three `sbcs`, and a `cset`. The short-circuit `||`
promises not to evaluate its right side, and the compiler kept the promise with branches. The figure runs both. Neither form is a promise: the compiler decides, and only the machine code says what
it decided (section 9.5).

The same trap appears in a form the probe doesn't show. BytesCrypto's `subtractWithBorrow` is two
`subtractingReportingOverflow` calls ORed, one `sbcs` a limb where the differences are used. In `Residue.init(canonicalWords:)`,
which compares a scalar with the curve's order (RFC 6979's nonce candidates, imported private keys: secrets), only the
borrow out is kept, and LLVM turns that chain into a limb-by-limb comparison with an early `b.lo`, a branch on the value
compared. So the comparison takes the borrow through bit 64 of a `UInt128`
(`borrowOut`): bit 127, the same value, still leaves a branch on P-384's order, whose top three limbs are all ones, and bit 64
leaves one test of the final borrow. A `nobranch` row of `Bytes/codegen-gates.tsv` asserts it ([§9.5](#95-how-this-repository-checks-it-and-what-the-checks-cannot-see)).
<!-- src: Bytes/Sources/BytesCrypto/ECField.swift borrowOut doc comment, Residue.init(canonicalWords:); LESSONS.md "A benchmark pass on the M3 Ultra" (Constant time); CryptoComparison/RESULTS.md "2026-12-05" ("A review found the borrow rewrite had put a secret-dependent `b.lo` into the scalar range check") -->
<!-- src: Bytes/Sources/BytesCrypto/ECField.swift zeroMask ("`value | −value` has its top bit set exactly when value ≠ 0"), Residue.select; P256Field.swift select, reduceOnce; ECCurve.swift JacobianPoint.select; probes/cf-c/select.swift → select.s (selectByMask: bic, and, orr; selectByBranch: mul, cmp, csel) and probes/cf-c/borrow.swift → borrow.s (subtractReporting with ||: nine conditional branches, b.hs, tbnz, b.hs, cbz, tbnz, tbnz, b.lo, tbnz, cbz; subtractReportingOr with |: subs, sbcs ×3, cset), xcrun swiftc -O -parse-as-library -emit-assembly, Swift 6.4.4 -->

**Scanning instead of indexing.** A table read whose index is secret touches a secret-dependent cache line. So
BytesCrypto reads *every* entry and keeps the wanted one with a mask. The variable-point ladder (`JacobianPoint.multiply`,
section [6.4](#64-scalar-multiplication)) visits all 16 entries of its table 1P…16P for each window, `select(entry,
table[index], mask: zeroMask(index ^ digit))`; the generator's comb (`combSelect`) visits all 64 entries of a window,
128-bit loads ANDed with a mask from a vector compare and ORed into the sum:

```asm
; JacobianPoint.combSelect (P-256): one of the 64 entries, every time.
; v2 is the running index and v1 its step (1), v0 the wanted digit (all in two 64-bit lanes), x8 points at the
; table's entries (64 bytes each: x and y), and v16, v7, v17, v6 accumulate the selected entry (zero from
; every entry but the wanted one). x9 counts the entries left.
; Notation: "[x8, #-0x20]" is the memory 32 bytes below x8; "[x8], #0x40" loads from x8 and then adds 64 to x8
; (post-increment); "ldp q4, q5" loads two 128-bit registers from consecutive memory; "subs" subtracts and
; sets the flags, and "b.ne" branches if the result was not zero ("ne": not equal).
  add.2d  v2, v2, v1          ; the running index, + 1 (in both 64-bit lanes)
  cmeq.2d v3, v2, v0          ; mask: all ones where index = digit, else all zeros, per lane
  ldp     q4, q5, [x8, #-0x20]     ; load 32 bytes of the table, just below x8
  and.16b v4, v3, v4          ; entry & mask: the entry itself if selected, else zeros
  orr.16b v16, v16, v4        ; into the sum
  and.16b v4, v3, v5          ; the same for the next 16 bytes
  orr.16b v7, v7, v4
  ldp     q4, q5, [x8], #0x40      ; load the next 32 bytes at x8, then advance x8 by 64
  and.16b v4, v3, v4          ; entry & mask
  orr.16b v17, v17, v4        ; into the sum
  and.16b v3, v3, v5          ; the last 16 bytes & mask
  orr.16b v6, v6, v3          ; into the sum
  subs    x9, x9, #0x1        ; the loop counter: the loop's only branch
  b.ne    <the top>
```
<!-- src: listings/p256-comb-select.txt (Tools/loops BytesCrypto.o combSelect --body: specialized static JacobianPoint.combSelect(_:digit:), 14 instructions, 4 and.16b, 4 orr.16b, 2 ldp, add.2d, cmeq.2d, subs, b.ne); release object of BytesCrypto (Xcode 27.3, Swift 6.4.4); Bytes/Sources/BytesCrypto/ECCurve.swift multiply (the 1…16 select loop), combSelect -->

The cost is work: 16 compares and selects of a point instead of one load, or 64 entries × 14 instructions per comb window.
It is paid on every window of every private-key operation.

**A fixed instruction sequence per scalar.** The ladder (`JacobianPoint.multiply`) runs the same steps whatever the
digits: for P-256, 52 windows, five doublings before every window but the top one (255 doublings) and one addition per
window (52), after a table of 1P…16P that costs 8 doublings and 7 additions; in the lowest window, the case where the
addition would have to be a doubling is computed and selected (P-384: 77 windows, the same pattern). The comb
(`combMultiply`, P-256's generator) has 37 windows, no doublings between them, and 37 mixed additions, plus one doubling
computed and selected in the last window: defensive, since a review's exhaustive check found that case unreachable for
P-256 (the `multiplyGenerator` doc comment). The special cases of point addition (the accumulator still at the identity, a zero digit, the doubling case) are computed and
selected by mask rather than branched on (`JacobianPoint.multiply`, `combMultiply` doc comments; section
[6.3](#63-coordinates-affine-projective-jacobian)).

**No secret-indexed tables anywhere.** The symmetric primitives are built to need none: ChaCha20 and Salsa20 are ARX;
AES runs on `aese` or bitsliced; GHASH on `pmull` or integer products (section 8.7). The arithmetic S-box of section 3.2
appears only in the portable builds' key schedule and in a test differential.

**Public data may branch.** Verification (ECDSA, RSA), parsing, and the bits of a public exponent are public: branching on
them leaks nothing secret (section 9.4).

**Secrets are wiped.** Memory that held a secret is cleared before it is released. A plain store of zeros to memory that is
about to be freed or go out of scope is a **dead store**, which the optimizer may delete, so `secureZero` calls
`memset_s` (C11, which may not be elided) on Darwin and `explicit_bzero` with glibc (`Secrets.swift`). It clears scrypt's
own scratch buffer (a scratch buffer the caller passes is the caller's to clear), `SecretBytes`, `withRawRepresentation`'s stack buffer, and HMAC's padded key. Wiping one copy is only as good as
the copies on the way: a key read from a file is also in the file's bytes and in PEM's decoded DER, and a `String` cannot
be cleared at all (LESSONS.md **"Wiping one copy is only as good as the copies on the way"**; CRYPTO-OPTIMIZATION
[§4.6](CRYPTO-OPTIMIZATION.md#46-wiping-secrets)). The same holds for a cache of derived keys: binding a cached array
to a variable and clearing that shares the storage, so `secureZero` copies it, clears the copy, and the write-back frees
the original uncleared; and removing an entry from an array leaves its bytes in the buffer's tail. BytesCrypto's
`KeyDerivationCache` therefore wipes through the slot itself (an in-place access), reuses a dropped slot rather than
shifting the others, and keeps no second copy for waiters.
<!-- src: Bytes/Sources/BytesCrypto/KeyDerivationCache.swift (header: "wiped with the `wipe` given at `init`, in place"; slots "reused in place, never shifted"; waiters "look them up again"); LESSONS.md "Four small fixes, and the tests that had to fail first (2026-12-13)" (the bullet "Wiping a cached key in place takes care with copy-on-write and arrays"); Bytes/Sources/BytesCrypto/Secrets.swift secureZero (memset_s on Darwin, explicit_bzero with glibc or musl); LESSONS.md "Clear with memset_s/explicit_bzero, not a store" (scrypt's scratch, SecretBytes, withRawRepresentation's stack buffer) and "Wiping one copy…"; Bytes/Benchmarks/RESULTS.md "2026-11-28, latest" ("HMAC clears its padded key") -->

<!-- viz: cf-ct -->
Branch against mask: one four-limb subtraction with borrow, compiled by Swift 6.4.4 two ways (probe `borrow.swift`),
run on three inputs.

| Secret (a − b) | With `o1 \|\| o2` | With `o1 \| o2` |
|---|---|---|
| no borrows | 15 instructions, 3 branches taken | 9 instructions, no branch |
| a borrow out of limb 0 | 17 instructions, 1 branch taken | 9 instructions, no branch |
| borrows through every limb | 25 instructions, 2 branches taken | 9 instructions, no branch |

Indexed load against scan (schematic: 128-byte lines, the table starting on a line boundary). The ladder's table holds
17 points of 96 bytes (entries 1…16 read), 13 lines: reading entry d directly touches one or two lines that depend on d;
the scan touches all 13 for every d, at the cost of 16 compares and 16 masked selects. The comb's window holds 64 points
of 64 bytes, 32 lines, all touched by the scan.
<!-- /viz -->
<!-- src: panel 1 counts: probes/cf-c/figure-logic.mjs (interpret over borrow.s's two functions: none 15 executed with b.hs taken, cbz taken, b.hs taken; one 17 with b.hs taken; all 25 with tbnz taken twice; | form 9 each; both forms' results checked against BigInt); panel 2: entry sizes from P256Field (four limbs) and JacobianPoint (three coordinates) and the comb's affine (x, y); 128-byte lines: FOUNDATIONS.md §1.4 -->

### 9.3 Data Independent Timing

The techniques above control which instructions run and which addresses they touch. They cannot control how long one
instruction takes for given operands; that is the CPU's business. **FEAT_DIT** (ARMv8.4) gives code a way to ask: while
the **PSTATE.DIT** bit is set, the instructions on Arm's list of data-independent-timing instructions take a time that
does not depend on their operands. The list names particular instructions; it is not "every data-processing
instruction", and DIT says nothing about branches or about the addresses of loads and stores, which remain the code's job
([Arm, DIT register](https://developer.arm.com/documentation/ddi0601/latest/AArch64-Registers/DIT--Data-Independent-Timing)).

Apple's guidance ("Writing ARM64 code for Apple platforms", section "Enable DIT for constant-time cryptographic
operations", <https://developer.apple.com/documentation/xcode/writing-arm64-code-for-apple-platforms>) says: "With DIT
enabled, the processor uses the longer, worst-case amount of time to complete the instruction, regardless of the input
data", for "certain instructions on ARM64, including but not limited to" Arm's list, and "you need additional
programming practices": no branches or memory addresses that depend on secrets. It names a preferred API from macOS 15.2
and iOS 18.2, `timingsafe_enable_if_supported()` and `timingsafe_restore_if_supported(_:)` in `<timingsafe.h>`, and a
manual route: check `hw.optional.arm.FEAT_DIT`, set DIT (`msr dit, #1`), then issue a **speculation barrier** (`sb`, or
`dsb nsh; isb sy` on CPUs without FEAT_SB), and restore the previous value afterwards; the bit is per thread. Apple's own
cryptography in the operating system, which CryptoKit uses, enables DIT internally.
<!-- src: Apple, "Writing ARM64 code for Apple platforms", section "Enable DIT for constant-time cryptographic operations", https://developer.apple.com/documentation/xcode/writing-arm64-code-for-apple-platforms (the quotations and API names above); Arm, AArch64 register DIT, https://developer.arm.com/documentation/ddi0601/latest/AArch64-Registers/DIT--Data-Independent-Timing -->

**BytesCrypto.** `withDataIndependentTiming` (internal) does what Apple describes. It calls
`timingsafe_enable_if_supported()` and `timingsafe_restore_if_supported(_:)` through two C wrappers in
`CBytesCrypto.h` (`bytes_timingsafe_enable`, `bytes_timingsafe_restore`), because Swift's `Darwin` module doesn't export
them. So the CPU check, the speculation barrier after the write, and the per-thread nesting are Apple's: an inner scope's
restore leaves an outer scope's DIT set. Bytes targets macOS and iOS 27, so the API is always there. The test
`dataIndependentTimingIsSetAndNests` checks that DIT is set inside a scope, still set after a nested scope ends, and back
to its old state afterwards. The API cannot be used from async code; every caller is synchronous.

`withDataIndependentTiming` wraps the operations that handle a private key or a nonce: ECDSA signing, deriving a public
key from a private scalar, and ECDH. It does **not** wrap the AEADs, the hashes, or HMAC. An enable and restore cost about
38 ns on the M1 Max (20 ns for the bare `msr` pair used before), noise on a signature of about 20 µs but 30–37% of an
empty AEAD message; DIT around the symmetric ciphers is left as a decision for the user. On signing the cost is not
measurable: a P-256 signature took 61,638–61,659 cycles before the change and 61,602–61,846 after (M1 Max, CryptoTiming,
two runs each). DIT is per thread, so work that moves to other threads must set it there.

`CBytesCrypto.h` keeps the bare register access (`bytes_dit_read`, an `mrs`, and `bytes_dit_write`, an `msr`), by the
register's generic name `S3_3_C4_C2_5` so it assembles for any ARM64 target, only for reading the state
(`DataIndependentTiming.isSet`, used by the tests) and for `CryptoTiming`'s `--dit` flag. Writing it traps on a CPU without FEAT_DIT, which is why `DataIndependentTiming.isAvailable` checks
`hw.optional.arm.FEAT_DIT` first.
<!-- src: Bytes/Sources/BytesCrypto/DataIndependentTiming.swift (withDataIndependentTiming: bytes_timingsafe_enable / bytes_timingsafe_restore; "check the CPU, put a speculation barrier after the write, and nest"; "Not from async code"; statesInScopes); Bytes/Sources/CBytesCrypto/include/CBytesCrypto.h "MARK: Data-independent timing" (#include <timingsafe.h>, the wrappers; "Swift's Darwin module doesn't export them"; "about 38 ns on an M1 Max, against 20 for the bare msr pair"; the bare register access kept for reading the state and CryptoTiming's --dit); Bytes/Tests/BytesCryptoTests/ECDSASigningTests.swift dataIndependentTimingIsSetAndNests; CryptoComparison/RESULTS.md "Round 2 in detail" (step 4: "An enable/restore pair costs 37.7 ns, against 20.2 ns for the old inline `msr` pair … 30–37% of a 0-byte AEAD"; the CryptoTiming table's row "p256-sign (DIT by timingsafe, 5,000 iterations, two runs each)" 61,638–61,659 → 61,602–61,846 cycles; Step 4; M1 Max, idle); call sites: ECDSASigning.swift (three), ECKeys.swift (key derivation, ECDH); the deployment targets: Bytes/Package.swift (`platforms`: `.macOS(.v27)`, `.iOS(.v27)`, …) -->

Two lessons from setting it up. Set DIT around the whole computation that touches secrets, nonce generation and
conversions included, and check the compiled code for secret arithmetic scheduled after the restore: when DIT was set by
a bare `msr`, the volatile instruction ordered memory accesses, not register arithmetic (LESSONS.md **"DIT set around the
computation, not part of it"**). And on
Apple's cores it is nearly free (LESSONS.md **"PSTATE.DIT is nearly free on Apple's cores"**), so there is no
performance reason to leave it off where it applies.

### 9.4 What is deliberately variable time

Constant time costs work, so BytesCrypto spends it only where a secret is involved. Everything below handles only public
values, or values whose only secret is whether they are well formed:

| Operation | Why variable time is safe |
|---|---|
| ECDSA verification, RSA verification (PKCS #1 v1.5 and PSS) | the key, signature, and message are public (`ECKeys.swift` header, `RSA.swift` header) |
| Binary extended Euclid inversion (`invertedVariableTime`) | used where the value inverted is public, as in verification (section [6.5](#65-field-inversion-and-square-roots)) |
| Building tables of a public point's multiples (`JacobianPoint.multiples`) | the point is public; the table is read later by scanning |
| scrypt | ROMix's reads depend on the data by design (section [5.6](#56-scrypt)): a password's memory access pattern can leak; the price of memory-hardness |
| Parsing a private key's range, comparing an embedded public key with the derived one | they only say whether a key is well formed (`ECKeys.swift` header) |
| PEM's Base64, DER parsing | the encodings are parsed as public structure; no constant-time claim is made for decoding a private key's PEM or DER |
| The point addition `+` and `adding(_:)` with branches on special cases | used for public points (verification, table building), not by the constant-time ladder |
<!-- src: Bytes/Sources/BytesCrypto/ECKeys.swift header ("Parsing a private key checks its range with ordinary comparisons, and comparing an embedded public key with the derived one isn't constant-time either: both only say whether a key is well formed. Verification handles nothing secret and isn't constant-time."); RSA.swift header ("Variable time"); ECCurve.swift (multiples: "For making tables (variable-time)"; + and adding(_:) branch on h.zeroMask); ECField.swift invertedVariableTime; Scrypt.swift ROMix -->

For scrypt the trade is in its design: Argon2id's first half reads memory in an order that does not depend on the password
([RFC 9106](https://www.rfc-editor.org/rfc/rfc9106) §3.4.1.3), which is the remedy where that leak matters; BytesCrypto
does not implement Argon2.

### 9.5 How this repository checks it, and what the checks cannot see

No single check proves code constant time. The repository combines three, each blind where another sees.

**By counts.** `Tools/ct-check` runs an operation many times with one secret, then with another, and compares the
instructions retired. The driver is `Benchmarks/CryptoTiming`: it runs one operation (`p256-sign` with a given nonce,
`p256-sign-key`, `p256-ecdh`, `p256-public-key`, the P-384 forms, and others) a thousand times by default after an
unmeasured warm-up pass, and prints the instructions and cycles `proc_pid_rusage` reports for the process. Constant-time
code retires the same instructions for every secret; a path of different length shows up as a difference. The counts
carry noise, because the kernel's work for the process is included: about 170 instructions an operation between
identical runs, 1,400 before a warm-up pass took the page faults and first-use costs (LESSONS.md **"Instruction counts
from `proc_pid_rusage` include the kernel's work for the process"**). So `ct-check` takes each secret's **minimum** over
repeats (noise only adds), measures the noise as the gap between a secret's two smallest runs, and calls a difference
real only above max(tolerance, 3 × noise). It once used the widest spread as the noise, and one interrupted run hid a
real 500-instruction difference behind it (LESSONS.md **"Noise as the widest spread lets one outlier hide the
signal"**).
<!-- src: Tools/README.md ct-check entry (minimum over repeats; noise the largest gap between a variant's two smallest runs; same within max(T, 3 × noise); exit 1 on differs); Bytes/Benchmarks/CryptoTiming/CryptoTiming.swift (operations, iterations default 1000, warm-up pass, proc_pid_rusage instructions and cycles); LESSONS.md "Signing, constant time by counts, and partial specialization" bullets as named (170 instructions, 1,400 before warm-up; the 500-instruction difference) -->

The recorded run (M1 Max) used eight secrets from `CryptoTiming`'s menu: 1, 2, n − 1, n − 2, 2^(bits−1) − 1,
2^(bits−1), and two random. P-256 and P-384 ECDH, signing with a given nonce, signing with RFC 6979's nonce per key, and
key derivation all retired the same instructions across secrets: spreads of 92–221 instructions against noise of 55–315,
per operation of 1.9–8.3 million instructions. A check that never fails proves nothing, so the run includes a **positive
control**: ECDSA verification over different digests, variable time by design, differs by 3,459 instructions against noise
63, and `ct-check` reports it as differing. Per-secret counts are not in the record.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-28, latest: ECDSA signing, RSA-PSS, SHA-224, and constant time checked (M1 Max)" ("5 repeats, 8 secrets: 1, 2, n−1, n−2, 2^(bits−1)−1, 2^(bits−1), two random"; "spreads 92–221 instructions against noise of 55–315 per 1.9–8.3 M"; "the positive control … differs by 3,459 against noise 63"); Bytes/Benchmarks/CryptoTiming/CryptoTiming.swift secret menu (1, 2, n-1, n-2, low-ones, top, random:SEED, hex) -->

**Statically.** `Tools/calls --branches` lists every conditional branch of a function in the compiled object with its
direction (backward, a loop's, or forward). Each must test a public value (a loop counter, a bounds trap, the stack guard,
a public exponent's bit) or it is a leak; the review traces each forward branch to its compare. The review lists for
`JacobianPoint.multiply`, `multiplyGenerator`, `combSelect`, `constantTimeEquals`, and the AEADs' `open` forms are in
`listings/branches.tsv`; the record's conclusion for the curves: `multiply`, the scalar inversion, and the signing step
branch only on loop counters, the first window, bounds traps, the stack guard, the public exponent's bits, and the
checks x(kG) ≥ n, r = 0, s = 0, which are public once the signature is. Reading these lists has its own trap:
disassembler operands are not positional by kind, so in `tbz w0, #0x3, 0x38` the target is the last operand, not the
second hex number (LESSONS.md **"Disassembler operands aren't positional by kind"**).
<!-- src: Tools/README.md calls --branches; listings/branches.tsv (Tools/calls BytesCrypto.o PATTERN --branches); Bytes/Benchmarks/RESULTS.md "2026-11-28, latest" ("Statically (Tools/calls --branches, each forward branch traced to its compare): …"); LESSONS.md bullet as named -->

**`constantTimeEquals`.** Comparing a tag with `==` on arrays stops at the first difference. `constantTimeEquals` is
written without an early exit: it XORs the two inputs and ORs the differences together, then tests the result once. The
standalone function in the release object (`listings/constant-time-equals.txt`) has no data-dependent branch: every
conditional branch tests the length (`cmp x1, x3`, `cbz x1`, `cmp x1, #0x8`, `#0x40`) or a loop counter, the differences
are ORed 64 bytes a pass in vectors, then 8, then 1, and the result is `tst w9, #0xff; cset w0, eq`. It is `@inlinable`,
and its inlined copies inside the `open` functions were not inspected one by one.
<!-- src: listings/constant-time-equals.txt (xcrun objdump --disassemble-symbols of $s11BytesCrypto18constantTimeEqualsySbs7RawSpanV_ADtF, release object of BytesCrypto, Xcode 27.3, Swift 6.4.4); listings/README.md "constantTimeEquals standalone" -->

**Codegen as an aid.** `Bytes/codegen-gates.tsv` (`Tools/codegen-gates Bytes`; `CryptoComparison/codegen.txt` until
2026-12-21) lists what the hot loops' machine code must hold, checked after each phase of work: the comb's scan must contain `cmeq.2d`, `and.16b`, `orr.16b` and no calls, and the hot functions must
call none of `_checkIndex`, `swift_allocObject`, or `swift_once`. A `nobranch` line goes further than a required
instruction: it fails if a function has a conditional branch of the listed kinds, and the scalar range check
`Residue.init(canonicalWords:)` carries one for `b.lo`, `b.hs`, and their kin. It guards against the compiler quietly
changing what a review approved.

| Check | What it sees | What it cannot see |
|---|---|---|
| `ct-check` (counts) | a secret-dependent loop or path of different length | branches of equal length; addresses; per-instruction timing; anything below its noise |
| `calls --branches` (static) | every conditional branch, whatever the path lengths | memory addresses; instruction timing; code reached through calls it does not list |
| `constantTimeEquals` listing | the standalone function's branches | its inlined copies |
| `codegen-gates.tsv` | required instructions present, forbidden calls and branches absent | anything not listed |
| DIT | operand-dependent instruction timing, for the instructions it covers | branches, addresses, speculation |
<!-- src: Tools/README.md (ct-check: "The exact check is static (Tools/calls --branches); this one catches a secret-dependent loop or path of different length"); LESSONS.md "Instruction counts from proc_pid_rusage…" ("Counts catch paths of different length; equal-length secret branches need the static list"); CryptoComparison/codegen.txt -->

What none of them sees: **cache effects** (instruction counts know nothing of addresses; the scans are there by
construction, not because a check measured them), **microarchitectural timing** of individual instructions beyond what
DIT covers, and **speculation**, where a mispredicted path may touch secret-dependent addresses before it is undone.
These are the limits of the claim: BytesCrypto's private-key operations run the same instructions and branch only on
public values for every secret the checks tried, they read tables by scanning, and they run with DIT set; nothing here is
an independent audit.

## Glossary

Each term is bold where the text first defines it; this list collects them alphabetically. Terms about the CPU and the
compiler (latency, throughput, dependency chain, register renaming, speculation) are in
[FOUNDATIONS.md's glossary](FOUNDATIONS.md#glossary), and BytesCrypto's APIs and the techniques that make them fast in
[CRYPTO-OPTIMIZATION.md's glossary](CRYPTO-OPTIMIZATION.md#glossary).

- **Additional data (k′), hedged signature**: bytes that RFC 6979 §3.6 lets a signer mix into the nonce's derivation;
  with random k′ the signature is hedged: k is random if the random generator works, and still RFC 6979's,
  unpredictable without the private key, if it fails ([§6.7](#67-ecdsa-and-its-nonces)).
- **Addition chain**: a fixed sequence of squarings and products that computes one fixed power; P-256's inversion is one
  for p − 2, 255 squarings and 12 products, where a 4-bit window would take 252 squarings and 46 products
  ([§6.5](#65-field-inversion-and-square-roots)).
- **AddRoundKey**: the AES step that XORs the round key into the state; the only step that involves the key
  ([§3.1](#31-the-structure-of-aes)).
- **`adds`, `adcs`, `adc`**: ARM64's additions that set the carry flag, that add the carry flag and set it again, and
  that add it without setting it; `subs`, `sbcs`, and `sbc` are the same for subtraction, with C meaning "no borrow"
  ([§8.6](#86-integer-multiply-carries-and-flags)).
- **AEAD (authenticated encryption with associated data)**: encryption and a MAC designed together under one key, which
  protect the confidentiality and integrity of a message and the integrity of its associated data
  ([§1.3](#13-integrity-hashes-macs-aead)).
- **`aese`, `aesmc`**: ARMv8's AES instructions: `aese` XORs a round key into a block, then does SubBytes and ShiftRows;
  `aesmc` does MixColumns. AES-128 is nine pairs, one more `aese`, and an XOR
  ([§8.2](#82-aes-aese-aesmc-and-why-twelve-blocks)).
- **Affine, projective, Jacobian coordinates**: a curve point as (x, y); as three numbers whose ratios give x and y, so
  that the formulas only multiply; the projective form BytesCrypto uses, (X : Y : Z) with x = X/Z² and y = Y/Z³, Z = 0
  for ∞ ([§6.3](#63-coordinates-affine-projective-jacobian)).
- **Aggregated GHASH**: hashing n blocks as n independent products against Hⁿ … H¹, XORed unreduced and reduced once,
  instead of n dependent multiply-and-reduce steps; BytesCrypto does eight at a time ([§4.2](#42-gf2-and-ghash)).
- **Architecture extension (FEAT_AES, FEAT_PMULL, FEAT_SHA256, FEAT_SHA512, FEAT_SHA3, FEAT_DIT)**: a feature of the
  Arm architecture that a CPU has or lacks, each bringing its instructions; every Apple silicon Mac has these
  ([§8.1](#81-what-the-cpu-provides-and-how-code-asks)).
- **ARX**: a cipher built only from 32-bit addition modulo 2³², rotation by constants, and XOR (ChaCha20, Salsa20): no
  table lookups and no data-dependent branches ([§4.4](#44-chacha20-add-rotate-xor)).
- **ASN.1**: a notation that describes data structures abstractly; DER writes them as bytes
  ([§7.5](#75-der-pem-and-x509)).
- **Associated data (AAD)**: data the tag covers but the cipher leaves readable, such as a record header
  ([§1.1](#11-primitives-keys-and-nonces)).
- **Attacker levels**: the four strengths this document's promises are stated against: an attacker who sees ciphertext,
  who chooses plaintext for you to encrypt, who modifies messages, or who times your code
  ([§1.1](#11-primitives-keys-and-nonces)).
- **Binary extended Euclidean algorithm**: inversion by shifts and subtractions whose sequence follows the value's bits;
  faster than Fermat's but variable time, so used only for public values such as ECDSA verification's s
  ([§6.5](#65-field-inversion-and-square-roots)).
- **Birthday bound**: among about 2^(n/2) random inputs to an n-bit hash, two probably collide, so a 256-bit hash offers
  about 2¹²⁸ work against collisions ([§1.3](#13-integrity-hashes-macs-aead)).
- **Bitslicing**: storing bit i of many bytes in one word, so that a function such as the S-box becomes a Boolean
  circuit evaluated on all of them at once; the portable builds' AES holds four blocks as eight 64-bit planes
  ([§8.7](#87-what-the-portable-builds-do-instead)).
- **Block cipher**: a family of permutations of fixed-size blocks, one per key, indistinguishable from a random
  permutation without the key; AES's blocks are 16 bytes
  ([§1.2](#12-confidentiality-block-ciphers-stream-ciphers-modes)).
- **BlockMix**: scrypt's mixing of a 128·r-byte block: its 2r parts of 64 bytes chained through Salsa20/8, the outputs
  interleaved even ones first ([§5.6](#56-scrypt)).
- **Cache effects, microarchitectural timing**: what none of the repository's constant-time checks sees: which cache
  lines a computation touches, and how long single instructions take beyond what DIT covers
  ([§9.5](#95-how-this-repository-checks-it-and-what-the-checks-cannot-see)).
- **Carry, borrow**: the bit an addition of two limbs passes into the next limb's sum; the bit a subtraction takes from
  the next limb ([§2.2](#22-big-integers-as-limbs)).
- **Carry chain**: additions that each wait for the carry of the one before, a dependency chain of one link per `adcs`;
  splitting a column over two accumulators halves it ([§8.6](#86-integer-multiply-carries-and-flags)).
- **Carry flag (C)**: the condition flag that `adds` sets and `adcs` reads; there is one, so the compiler may save and
  restore it when two carry chains interleave ([§8.6](#86-integer-multiply-carries-and-flags)).
- **Carry-less multiplication**: long multiplication of polynomials over GF(2), with XOR in place of addition; `pmull`
  does 64 × 64 bits in one instruction ([§4.2](#42-gf2-and-ghash)).
- **Certificate**: a public key bound to a name by an issuer's signature, trusted through a chain of issuers up to a
  root ([§1.5](#15-public-keys-agreement-signatures-encryption-certificates)).
- **Chains needed, Little's law**: the independent chains it takes to keep an instruction's units busy, latency ×
  throughput: about 11 to 12 for the fused AES pair on the M1 Max ([§8.2](#82-aes-aese-aesmc-and-why-twelve-blocks),
  [§8.8](#88-chains-throughput-and-the-vocabulary-of-foundations-12)).
- **Clamping**: clearing fixed bits of Poly1305's r (the top four of bytes 3, 7, 11, and 15, the bottom two of bytes
  4, 8, and 12), which leaves 106 free bits and makes the limb products fold exactly
  ([§4.5](#45-poly1305-the-field-2--5)).
- **Cofactor**: a curve's order divided by its generator's order; 1 for P-256 and P-384, so a public key needs only to
  be other than ∞, have coordinates below p, and lie on the curve ([§6.1](#61-the-group-law)).
- **Column round, diagonal round, double round**: ChaCha20's quarter round applied to each column of its 4 × 4 state; to
  each diagonal; one of each, of which ChaCha20 runs ten ([§4.4](#44-chacha20-add-rotate-xor)).
- **Comb (fixed-base)**: scalar multiplication of the fixed generator from one precomputed table per window: P-256's has
  37 windows of 7 bits with 64 affine points each, so k·G is 37 mixed additions with no doublings between windows, plus
  one doubling computed and selected in the last window as a defensive measure ([§6.4](#64-scalar-multiplication)).
- **Compile time, run time (feature detection)**: choosing instructions when the code is compiled, as BytesCrypto does
  for everything but DIT, or when it runs, as it does for DIT ([§8.1](#81-what-the-cpu-provides-and-how-code-asks)).
- **Complete formulas**: point-addition formulas with no special cases (Renes, Costello, and Batina), branch-free by
  construction but costlier than Jacobian ones ([§6.3](#63-coordinates-affine-projective-jacobian)).
- **Compression function, chaining state**: f(state, block) → state, from a fixed-size state and one fixed-size message
  block; the state carried from block to block ([§5.1](#51-the-merkledamgård-construction)).
- **Congruence, residue**: a ≡ b (mod n) when n divides a − b; the representatives 0, 1, …, n − 1 that arithmetic modulo
  n works on ([§2.1](#21-modular-arithmetic-groups-and-fields)).
- **Constant time**: code is constant time when nothing an attacker can observe about its timing depends on a secret:
  not the instructions it runs, the memory addresses it touches, or the time any instruction takes
  ([§9](#9-constant-time)).
- **Constant-time comparison**: comparing without an early exit, so the time does not reveal how many leading bytes
  matched; `constantTimeEquals` ORs every byte's difference together and tests the result once
  ([§1.3](#13-integrity-hashes-macs-aead)).
- **Constructed (DER)**: an element whose value holds other elements, marked by a bit of the identifier octet; a
  SEQUENCE is one ([§7.5](#75-der-pem-and-x509)).
- **Counter block, inc₃₂**: the block counter mode encrypts for each block of keystream; GCM's increment of a counter
  block's last 32 bits modulo 2³² ([§3.4](#34-counter-mode-and-its-three-layouts), [§4.3](#43-aes-gcm-assembled)).
- **Counter mode (CTR)**: a mode that encrypts a sequence of counter blocks and XORs the result, the keystream, with the
  message; encryption and decryption are one operation, and every block is independent
  ([§1.2](#12-confidentiality-block-ciphers-stream-ciphers-modes)).
- **Cyclic group, generator, base point**: a group whose elements are all powers of one element; that element; on a
  curve, the fixed generator G from which public keys d·G are made ([§2.1](#21-modular-arithmetic-groups-and-fields),
  [§6.2](#62-p-256-and-p-384)).
- **Dead store, `secureZero`**: a store to memory about to be freed or go out of scope, which the optimizer may delete;
  BytesCrypto wipes secrets with `secureZero`, which calls `memset_s` or `explicit_bzero` ([§9.2](#92-techniques)).
- **Decompression**: recovering a point's y from x and y's parity, as a square root of x³ − 3x + b
  ([§6.2](#62-p-256-and-p-384)).
- **DER, BER**: ASN.1's Distinguished Encoding Rules, which give every value exactly one encoding, and the Basic
  Encoding Rules, which allow more than one (indefinite lengths among them) ([§7.5](#75-der-pem-and-x509)).
- **Derive-Secret**: TLS 1.3's HKDF-Expand-Label of a secret with a label and the transcript hash, one digest long
  ([§7.6](#76-tls-13-the-key-schedule-and-the-record-layer)).
- **DHKEM**: HPKE's KEM built on Diffie–Hellman: ECDH with an ephemeral key pair whose public key is sent as `enc`, the
  result put through a labeled extract and expand ([§7.4](#74-hpke-rfc-9180-base-mode)).
- **DigestInfo**: the DER structure naming a hash by its OID, with a NULL parameter, followed by the digest; the tail of
  a PKCS #1 v1.5 encoded message ([§7.2](#72-padding-pkcs-1-v15-and-pss)).
- **Discrete logarithm, elliptic-curve discrete logarithm problem**: finding k from g and y = gᵏ in a group; on a curve,
  finding k from P and k·P, about √n group operations (2¹²⁸ for P-256) by the best known methods
  ([§2.1](#21-modular-arithmetic-groups-and-fields), [§6.1](#61-the-group-law)).
- **Double-and-add**: scalar multiplication reading k's bits from the top, doubling for every bit and adding P for every
  1 bit; its operations reveal k, so it is unusable for secrets ([§6.4](#64-scalar-multiplication)).
- **ECB (electronic codebook)**: encrypting each block separately; equal plaintext blocks give equal ciphertext blocks,
  so the ciphertext shows the plaintext's repetitions ([§1.2](#12-confidentiality-block-ciphers-stream-ciphers-modes)).
- **ECDH (elliptic-curve Diffie–Hellman)**: key agreement on a curve: A computes d_A·Q_B, B computes d_B·Q_A, and the
  shared secret is the x-coordinate of d_A·d_B·G, input to a KDF and never a key itself ([§6.6](#66-ecdh)).
- **ECDSA**: signatures on a curve: r = x(k·G) mod n and s = k⁻¹·(e + r·d) mod n for a nonce k and digest e, verified by
  checking that x(u₁·G + u₂·Q) mod n = r ([§6.7](#67-ecdsa-and-its-nonces)).
- **Elliptic curve, short Weierstrass form**: the points (x, y) over GF(p) with y² = x³ + a·x + b and
  4a³ + 27b² ≢ 0 (mod p), plus the point at infinity; both NIST curves have a = −3 ([§6.1](#61-the-group-law)).
- **EMSA-PKCS1-v1_5 (PKCS #1 v1.5)**: RSA's deterministic signature encoding, 00 01 ‖ FF … FF ‖ 00 ‖ DigestInfo;
  BytesCrypto builds it from the digest and compares, parsing nothing ([§7.2](#72-padding-pkcs-1-v15-and-pss)).
- **EMSA-PSS (probabilistic signature scheme)**: RSA's salted signature encoding, with a proof (in the random-oracle
  model) that reduces forging to inverting RSA; the salt prevents rebuilding it, so it is decoded and checked step by
  step ([§7.2](#72-padding-pkcs-1-v15-and-pss)).
- **Encapsulated key (`enc`)**: what a KEM gives the sender to send, from which only the recipient can recover the
  shared secret; in DHKEM, the sender's ephemeral public key ([§7.4](#74-hpke-rfc-9180-base-mode)).
- **Encoded message (EM)**: the block of the modulus's size that RSA signs, built from the message's digest
  ([§7.1](#71-rsa), [§7.2](#72-padding-pkcs-1-v15-and-pss)).
- **`eor3`**: a three-way XOR in one instruction, from FEAT_SHA3; AES-CTR uses it for plaintext ⊕ keystream ⊕ the last
  round key ([§8.1](#81-what-the-cpu-provides-and-how-code-asks)).
- **Extended Euclidean algorithm**: Euclid's repeated divisions, tracking each remainder as a multiple of a modulo n,
  which yields a⁻¹; its sequence of steps depends on a ([§2.1](#21-modular-arithmetic-groups-and-fields)).
- **Extract, expand (HKDF)**: HKDF's two steps: PRK = HMAC(salt, IKM) condenses a nonuniform secret into one
  pseudorandom key; expand stretches a PRK into outputs, each bound to its use by an info string ([§5.4](#54-hkdf)).
- **FEAT_DIT, PSTATE.DIT**: Arm's Data Independent Timing extension (ARMv8.4) and the per-thread bit that turns it on:
  while set, the instructions on Arm's list take a time independent of their operands; branches and addresses remain
  the code's job ([§9.3](#93-data-independent-timing)).
- **Fermat inversion**: a⁻¹ = aᵖ⁻² mod p for a prime p; the exponent is public and fixed, so every input takes the same
  operations ([§2.1](#21-modular-arithmetic-groups-and-fields), [§6.5](#65-field-inversion-and-square-roots)).
- **Field, GF(p)**: a set with addition and multiplication, each with an identity and inverses (0 has no multiplicative
  one), linked by the distributive law; the integers modulo a prime p
  ([§2.1](#21-modular-arithmetic-groups-and-fields)).
- **Fixed window**: scalar multiplication reading k w bits at a time: w doublings, then one addition of the table entry
  for the window's value; the operations no longer depend on k, but the table index does
  ([§6.4](#64-scalar-multiplication)).
- **Flush+Reload, Prime+Probe**: cache attacks by code on the same core or cache: flushing shared lines and timing their
  reload; evicting lines and timing its own reloads ([§9.1](#91-what-can-leak)).
- **Forgery**: a valid tag for a message the key's holders did not tag ([§1.3](#13-integrity-hashes-macs-aead)).
- **Fusion**: Apple's cores issuing an `aese` and the `aesmc` right after it, on the same register, as one operation:
  3 cycles of latency and 3.7–3.95 pairs a cycle on the M1 Max ([§8.2](#82-aes-aese-aesmc-and-why-twelve-blocks)).
- **Generalized Mersenne prime**: a prime that is a sum and difference of a few powers of two, as P-256's and P-384's
  are, which makes reduction cheap ([§6.2](#62-p-256-and-p-384)).
- **GF(2), GF(2⁸), irreducible polynomial**: the field {0, 1}, where 1 + 1 = 0 and addition is XOR; AES's field, bytes
  as polynomials of degree below 8 over GF(2) multiplied modulo the irreducible (unfactorable) x⁸ + x⁴ + x³ + x + 1
  ([§3.2](#32-gf2-another-field-behind-subbytes-and-mixcolumns)).
- **GF(2¹²⁸), reduction polynomial**: GCM's field, polynomials of degree below 128 over GF(2), one per 16-byte block;
  the modulus of its products, x¹²⁸ + x⁷ + x² + x + 1 ([§4.2](#42-gf2-and-ghash)).
- **GHASH**: GCM's MAC: the polynomial of §4.1 over GF(2¹²⁸), evaluated at the hash key by Y ← (Y ⊕ Xᵢ)·H over the
  associated data, the ciphertext, and a block of their lengths ([§4.2](#42-gf2-and-ghash)).
- **Group law**: chord-and-tangent addition of curve points: the line through P and Q meets the curve in a third point,
  reflected to give P + Q; with ∞ the points form an abelian group ([§6.1](#61-the-group-law)).
- **Group, subgroup**: a set with one operation that is associative, has an identity, and gives every element an
  inverse; the powers of one element, whose order divides the group's
  ([§2.1](#21-modular-arithmetic-groups-and-fields)).
- **Hash function, digest**: a keyless function from any input to a fixed-size output; that output, 32 bytes for
  SHA-256 ([§1.3](#13-integrity-hashes-macs-aead)).
- **Hash key (H)**: GCM's H = AES(K, 0¹²⁸), the point at which GHASH evaluates, fixed for the key; a repeated nonce
  reveals it ([§4.2](#42-gf2-and-ghash)).
- **HKDF**: the KDF of RFC 5869, built on HMAC in two steps, extract and expand ([§5.4](#54-hkdf)).
- **HKDF-Expand-Label**: TLS 1.3's HKDF-Expand with the output length, "tls13 " + label, and a context as its info
  ([§7.6](#76-tls-13-the-key-schedule-and-the-record-layer)).
- **HMAC**: H((K′ ⊕ opad) ‖ H((K′ ⊕ ipad) ‖ m)), a MAC from any hash; the outer hash hides the inner state, so length
  extension does not apply, and its security does not rest on collision resistance ([§5.3](#53-hmac)).
- **HMAC_DRBG**: the deterministic random bit generator built on HMAC that RFC 6979 runs over the private key and the
  digest to make an ECDSA nonce ([§6.7](#67-ecdsa-and-its-nonces)).
- **Horner's rule**: evaluating a polynomial with one multiplication per coefficient, Y ← (Y + Xᵢ)·H; the form of GHASH
  and Poly1305, and a chain ([§4.1](#41-authenticating-with-a-polynomial-universal-hashing)).
- **HPKE, base mode**: hybrid public-key encryption (RFC 9180), a KEM, a KDF, and an AEAD; its mode 0, with no
  pre-shared key and no sender authentication ([§7.4](#74-hpke-rfc-9180-base-mode)).
- **Hybrid encryption**: encrypting to a public key without public-key arithmetic on the message: a fresh key pair, a
  key agreement, a KDF, and an AEAD ([§1.5](#15-public-keys-agreement-signatures-encryption-certificates)).
- **Identifier octet**: a DER element's first byte: two class bits, the constructed bit, and a five-bit tag number
  ([§7.5](#75-der-pem-and-x509)).
- **INTEGER, BIT STRING (DER)**: two's complement, big-endian, in the fewest bytes, with a leading `00` exactly when the
  top bit would otherwise be set; bytes preceded by a count of unused bits in the last ([§7.5](#75-der-pem-and-x509)).
- **Integerify**: scrypt's source of indices: the first 8 bytes of a block's last 64-byte part, read as a little-endian
  integer ([§5.6](#56-scrypt)).
- **Invalid-curve attack, small-subgroup attack**: learning a secret d modulo a small order by having it multiply a
  point of that order; why a public key must be validated when it is parsed ([§6.1](#61-the-group-law)).
- **ipad, opad**: the bytes `0x36` and `0x5c`, repeated to a block, XORed into HMAC's padded key for the inner and the
  outer hash ([§5.3](#53-hmac)).
- **Iteration count**: PBKDF2's c, the number of chained HMACs per output block ([§5.5](#55-pbkdf2)).
- **IV (initialization vector)**: the older name for a mode's per-message input, sometimes a nonce, sometimes required
  to be random; in TLS 1.3, the 12 bytes from a traffic secret that each record's sequence number is XORed into to
  make its nonce ([§1.1](#11-primitives-keys-and-nonces), [§7.6](#76-tls-13-the-key-schedule-and-the-record-layer)).
- **J₀**: GCM's pre-counter block, nonce ‖ 0³¹ ‖ 1 for a 96-bit nonce; AES(K, J₀) masks the tag, and the message's
  counter blocks start at J₀ + 1 ([§4.3](#43-aes-gcm-assembled)).
- **Karatsuba**: a product from three half-size products instead of four; over GF(2) the cross terms are
  (x₀ ⊕ x₁)(h₀ ⊕ h₁) ⊕ x₀h₀ ⊕ x₁h₁ ([§4.2](#42-gf2-and-ghash)).
- **KDF (key derivation function)**: a function that turns a secret that is not a uniform key, such as a shared secret
  or a handshake secret, into keys ([§1.4](#14-keys-from-other-keys-kdfs-and-password-hashing)).
- **KEM (key encapsulation mechanism)**: gives the sender a fresh shared secret and an encapsulated key to send, from
  which only the recipient can recover the same secret ([§7.4](#74-hpke-rfc-9180-base-mode)).
- **Key agreement**: each party combines its own private key with the other's public key, and both reach the same
  shared secret, which an eavesdropper cannot compute
  ([§1.5](#15-public-keys-agreement-signatures-encryption-certificates), [§6.6](#66-ecdh)).
- **Keyed state**: a hash state after absorbing HMAC's padded-key block, computed once per key and copied for each MAC
  ([§5.3](#53-hmac)).
- **Key expansion, RotWord, SubWord, Rcon**: deriving AES's round keys from the key, four words per round key (the text
  also calls it AES's key schedule); a word rotated by one byte; each byte through the S-box; the round constant XORed
  into the first byte ([§3.3](#33-aes-round-by-round-fips-197s-example)).
- **Key schedule (HPKE, TLS 1.3)**: a protocol's derivation of its keys from its shared secret by labeled extracts and
  expands; TLS 1.3's is a ladder of HKDF-Extract steps (early, handshake, and master secret) with labeled expansions
  branching off ([§7.4](#74-hpke-rfc-9180-base-mode), [§7.6](#76-tls-13-the-key-schedule-and-the-record-layer)).
- **Key (secret, private, public)**: the secret that makes output depend on who computes it: a secret (symmetric) key
  both ends share, or a private key one party holds, with a matching public key anyone may hold
  ([§1.1](#11-primitives-keys-and-nonces)).
- **Keystream, keystream block**: the pseudorandom bytes a stream cipher XORs with the data; the 64 bytes ChaCha20 makes
  for one counter value
  ([§1.2](#12-confidentiality-block-ciphers-stream-ciphers-modes), [§4.4](#44-chacha20-add-rotate-xor)).
- **KeyUpdate**: TLS 1.3's move to the next traffic secret (label "traffic upd"); a sealer made from a traffic secret
  sends one before the record limit ([§7.6](#76-tls-13-the-key-schedule-and-the-record-layer)).
- **Labeled extract, labeled expand, suite_id**: HPKE's HKDF calls, with "HPKE-v1", the suite's identifier, and a label
  prefixed to their input (expand prefixes the output length too), so values derived for different roles or suites
  never coincide ([§7.4](#74-hpke-rfc-9180-base-mode)).
- **Length extension**: computing H(m ‖ pad(m) ‖ m′) from H(m) and m's length without knowing m; why H(key ‖ message)
  is not a MAC ([§5.1](#51-the-merkledamgård-construction)).
- **Limb, radix**: one 64-bit word of a multi-word integer, least significant first; the base one limb represents,
  2⁶⁴ here ([§2.2](#22-big-integers-as-limbs)).
- **Long division (into Montgomery form)**: how RSA computes s·R mod n without R² mod n: L times, multiply by 2⁶⁴ and
  reduce modulo n, each quotient digit estimated with a reciprocal
  ([§7.3](#73-rsa-in-montgomery-form-and-entering-it-by-division)).
- **MAC (message authentication code)**: a keyed tag; nobody without the key can make a valid tag for a message the
  key's holders did not tag ([§1.3](#13-integrity-hashes-macs-aead)).
- **Mask, select**: a word of all ones or all zeros made from a condition without a branch; (a & ~mask) | (b & mask),
  which picks a or b at the same cost either way ([§2.4](#24-constant-time-arithmetic-in-one-paragraph-forward-to-9),
  [§9.2](#92-techniques)).
- **Memory-hard**: needing a large memory for the whole computation, so that memory times time stays of the order of N²
  whatever trade an attacker makes; scrypt's property ([§5.6](#56-scrypt)).
- **Merkle–Damgård construction, padding**: a hash from a compression function: pad the message, start from a fixed
  state, and feed the blocks through one at a time; the padding is a 1 bit, zero bytes, and the length in bits
  ([§5.1](#51-the-merkledamgård-construction)).
- **Message schedule**: SHA's expansion of a block's 16 words into one word per round, 64 for SHA-256 and 80 for
  SHA-512 ([§5.2](#52-sha-256-schedule-rounds-and-sha-512s-pairing)).
- **MGF1**: PSS's mask generation function, Hash(seed ‖ counter) for counters 0, 1, …, concatenated and truncated
  ([§7.2](#72-padding-pkcs-1-v15-and-pss)).
- **MixColumns**: the AES step that multiplies each column of the state, as four GF(2⁸) elements, by the circulant
  matrix with first row {02 03 01 01} ([§3.2](#32-gf2-another-field-behind-subbytes-and-mixcolumns)).
- **Mixed addition**: adding an affine point (Z = 1) to a Jacobian one, 7M + 4S instead of 11M + 5S; why precomputed
  tables are stored affine ([§6.3](#63-coordinates-affine-projective-jacobian)).
- **Mode of operation**: a way to use a block cipher on messages of any length
  ([§1.2](#12-confidentiality-block-ciphers-stream-ciphers-modes)).
- **Modular inverse**: a⁻¹ with a·a⁻¹ ≡ 1 (mod n), which exists exactly when gcd(a, n) = 1
  ([§2.1](#21-modular-arithmetic-groups-and-fields)).
- **Montgomery form, REDC**: a held as a·R mod n, R a power of two above n; REDC(t) = (t + m·n)/R with
  m = (t mod R)·n′ mod R, less n if it is at least n: t·R⁻¹ mod n with no division by n ([§2.3](#23-montgomery-form)).
- **M, S**: the costs of curve formulas in field multiplications and field squarings, as in 3M + 5S for a doubling
  ([§6.3](#63-coordinates-affine-projective-jacobian)).
- **`mul`, `umulh`**: the low and the high 64 bits of a 64 × 64-bit product, together the 128-bit product
  ([§8.6](#86-integer-multiply-carries-and-flags)).
- **NAF (non-adjacent form), width**: k written in digits that are odd or zero, every nonzero digit followed by at least
  w zeros, for public scalars; "width w" here (BoringSSL's convention) means digits below 2ʷ in magnitude, which
  textbooks call width w + 1 ([§6.4](#64-scalar-multiplication)).
- **n′, Newton's iteration**: −n⁻¹ mod R, the constant REDC multiplies by; computed for odd n by x ← x·(2 − n·x) from
  x₀ = n, each step doubling the correct low bits ([§2.3](#23-montgomery-form)).
- **Nonce**: "number used once", a public value that must never repeat under one key; 12 bytes for both AEADs
  ([§1.1](#11-primitives-keys-and-nonces)).
- **Nonce (ECDSA), k**: ECDSA's per-signature scalar; unlike an AEAD's nonce it must be secret and uniform as well as
  never reused, since a repeated or biased k reveals the private key ([§6.7](#67-ecdsa-and-its-nonces)).
- **Normalized, reciprocal**: a divisor shifted left until its top bit is set; ⌊(2¹²⁸ − 1)/d⌋ − 2⁶⁴ for its top limb
  d, computed once, which turns each division by d into two multiplications and a few corrections (Möller and
  Granlund) ([§7.3](#73-rsa-in-montgomery-form-and-entering-it-by-division)).
- **OBJECT IDENTIFIER (OID)**: a path of numbers naming an algorithm or attribute, each in base-128 digits, the first
  two packed as 40·a + b ([§7.5](#75-der-pem-and-x509)).
- **Operand scanning, CIOS**: multiplying limbs row by row, each row a·bᵢ added to the sum at offset i, two carry chains
  a row; coarsely integrated operand scanning, which interleaves each row of the product with a row of Montgomery
  reduction ([§2.2](#22-big-integers-as-limbs)).
- **Order**: of a group, its number of elements (on a curve, its points with ∞, n); of an element, the smallest k > 0
  with gᵏ = 1, or with k·P = ∞ for a point, which divides the group's order
  ([§2.1](#21-modular-arithmetic-groups-and-fields), [§6.1](#61-the-group-law)).
- **Partial products**: the n² limb products aⱼ·bᵢ of a schoolbook product, each two limbs wide, belonging at limb
  position i + j ([§2.2](#22-big-integers-as-limbs)).
- **Partly reduced**: kept congruent to the true value modulo p but not always below p, with the full reduction left to
  the end, as Poly1305's h is ([§4.5](#45-poly1305-the-field-2--5)).
- **Password hash**: a deliberately expensive derivation of a key from a password, which cannot add entropy but makes
  each offline guess costly ([§1.4](#14-keys-from-other-keys-kdfs-and-password-hashing), [§5.5](#55-pbkdf2)).
- **PBKDF2**: a password hash that XORs c chained HMACs of the password and salt into each output block
  ([§5.5](#55-pbkdf2)).
- **PEM**: DER in Base64 between `-----BEGIN label-----` and `-----END label-----` lines ([§7.5](#75-der-pem-and-x509)).
- **Plaintext, ciphertext**: the message to protect; what an encryption makes of it
  ([§1.1](#11-primitives-keys-and-nonces)).
- **`pmull`, `pmull2`**: ARMv8's carry-less multiplications of the low or the high 64-bit lanes of two registers into
  128 bits; three per GHASH product and two per reduction ([§8.3](#83-pmull-and-ghash)).
- **Point at infinity (∞)**: the extra point of an elliptic curve, the identity of its group
  ([§6.1](#61-the-group-law)).
- **Poly1305, one-time key**: the polynomial MAC over the integers modulo 2¹³⁰ − 5, h ← (h + block)·r and tag
  (h + s) mod 2¹²⁸; its key (r, s), which may authenticate only one message, and which ChaCha20-Poly1305 takes from
  ChaCha20's block 0 ([§4.5](#45-poly1305-the-field-2--5)).
- **Positive control**: a case known to differ, run with a check to show that the check can fail; for `ct-check`, ECDSA
  verification over different digests ([§9.5](#95-how-this-repository-checks-it-and-what-the-checks-cannot-see)).
- **Preimage, second-preimage, collision resistance**: nobody can find an input with a given digest; another input with
  a given input's digest; any two inputs with one digest ([§1.3](#13-integrity-hashes-macs-aead)).
- **Primitive**: a function with a security promise stated against an attacker, such as a cipher, a hash, or a
  signature ([§1.1](#11-primitives-keys-and-nonces)).
- **Product scanning**: multiplying limbs column by column, every product of result limb k added into a three-limb
  accumulator, one carry chain; how BytesCrypto's RSA multiplies ([§2.2](#22-big-integers-as-limbs)).
- **R² mod n**: the per-modulus constant whose Montgomery product with a gives a's Montgomery form, REDC(a·R²) = a·R
  ([§2.3](#23-montgomery-form)).
- **Record, inner plaintext, sequence number (TLS 1.3)**: the unit the record layer protects, up to 2¹⁴ bytes; the
  content followed by its type and zero padding, which the AEAD seals; the 64-bit count of records XORed into the IV
  to make each record's nonce ([§7.6](#76-tls-13-the-key-schedule-and-the-record-layer)).
- **Reflected bit order**: GCM's mapping of a block to a polynomial, the top bit of byte 0 the coefficient of x⁰, so
  that in the block read as a big-endian 128-bit integer the coefficient of xⁱ is bit 127 − i
  ([§4.2](#42-gf2-and-ghash)).
- **Renamed rounds**: unrolled hash rounds that rotate the variables' names from round to round instead of moving their
  values ([§5.2](#52-sha-256-schedule-rounds-and-sha-512s-pairing)).
- **RFC 6979**: deterministic ECDSA nonces: k derived from the private key and the digest by HMAC_DRBG, so equal inputs
  give the same k and different messages independent-looking ones ([§6.7](#67-ecdsa-and-its-nonces)).
- **ROMix**: scrypt's core: fill a table V with N BlockMix steps, then read it N times at indices the data chooses
  ([§5.6](#56-scrypt)).
- **Round, round key (AES)**: one of AES's 10, 12, or 14 repetitions of SubBytes, ShiftRows, MixColumns, and
  AddRoundKey; the 16 bytes of expanded key each round mixes in ([§3.1](#31-the-structure-of-aes)).
- **RSA, public exponent, private exponent**: signatures modulo n = p·q, s = mᵈ mod n checked by computing sᵉ mod n; the
  e and d with e·d ≡ 1 (mod φ(n)), e usually 65537 ([§7.1](#71-rsa)).
- **Salsa20/8**: Salsa20's core reduced to eight rounds, ChaCha20's predecessor with rotations 7, 9, 13, and 18;
  scrypt's BlockMix runs it ([§5.6](#56-scrypt)).
- **Salt**: an input that makes one derivation or signature differ from another: HKDF's optional extract key, PBKDF2's
  per-user input, and PSS's random bytes per signature ([§5.4](#54-hkdf), [§5.5](#55-pbkdf2),
  [§7.2](#72-padding-pkcs-1-v15-and-pss)).
- **S-box**: AES's byte substitution: the inverse in GF(2⁸), 0 mapping to 0, then an affine map over GF(2)
  ([§3.2](#32-gf2-another-field-behind-subbytes-and-mixcolumns)).
- **Scalar multiplication**: k·P, the point P added to itself k times; public keys, ECDH, signing, and verification are
  each one or two ([§6.4](#64-scalar-multiplication)).
- **Scanning (a table)**: reading every entry and keeping the wanted one with a mask, so the memory touched does not
  depend on a secret index ([§9.2](#92-techniques)).
- **scrypt**: a memory-hard password hash: PBKDF2, then ROMix on each of p blocks of 128·r bytes with a table of N
  blocks, then PBKDF2 again ([§5.6](#56-scrypt)).
- **Seal, open**: an AEAD's two operations: encrypt and return a tag over the ciphertext and the associated data;
  recompute the tag, compare, and decrypt only a message whose tag matches ([§1.3](#13-integrity-hashes-macs-aead)).
- **SEC 1**: SECG's standard for elliptic-curve keys and their encodings, ECDH, and ECDSA ([§6](#6-elliptic-curves)).
- **`sha256h`, `sha256h2`, `sha256su0`, `sha256su1`**: ARMv8's SHA-256 instructions: four rounds giving the new ABCD;
  the same four rounds giving the new EFGH; the two halves of the next four schedule words. `sha512h` and its kin do two
  rounds of SHA-512 ([§8.4](#84-sha-instructions)).
- **Shamir's trick**: computing u₁·G + u₂·Q with one shared chain of doublings, adding from either table where either
  NAF has a digit ([§6.4](#64-scalar-multiplication)).
- **ShiftRows**: the AES step that rotates row r of the state left by r bytes ([§3.1](#31-the-structure-of-aes)).
- **Side channel**: information a computation gives away besides its output: its time, its power draw, the cache lines
  it leaves warm ([§9](#9-constant-time)).
- **Signature**: a value over a message that only the private key's holder can compute and anyone with the public key
  can check ([§1.5](#15-public-keys-agreement-signatures-encryption-certificates)).
- **Signed window (Booth recoding)**: k recoded into signed digits, so that a table of 1·P … 16·P serves digits −16 … 16
  because negating a point is cheap; BytesCrypto's ladder uses 52 windows of 5 bits for P-256: 255 doublings (the top
  window skips its five) and 52 additions ([§6.4](#64-scalar-multiplication)).
- **Special cases (point addition)**: the inputs Jacobian formulas cannot add directly: a point and itself, a point and
  its negative, and ∞; BytesCrypto computes those that can occur and selects by mask
  ([§6.3](#63-coordinates-affine-projective-jacobian)).
- **Speculation barrier**: an instruction (`sb`, or `dsb nsh; isb sy`) that Apple's guidance issues after setting
  PSTATE.DIT; `timingsafe_enable_if_supported()`, which BytesCrypto calls, issues it ([§9.3](#93-data-independent-timing)).
- **SPKI (SubjectPublicKeyInfo)**: the DER structure holding a public key with its algorithm identifier, in
  certificates and in PEM "PUBLIC KEY" files ([§7.5](#75-der-pem-and-x509)).
- **Square-and-multiply**: exponentiation reading the exponent's bits from the top, squaring for each bit after the
  first and multiplying by the base for each 1 bit ([§2.1](#21-modular-arithmetic-groups-and-fields)).
- **State (AES)**: the 16-byte block as a 4 × 4 grid of bytes, filled column by column
  ([§3.1](#31-the-structure-of-aes)).
- **Stream cipher**: a generator of keystream XORed with the data; counter mode makes one from a block cipher, and
  ChaCha20 is one without ([§1.2](#12-confidentiality-block-ciphers-stream-ciphers-modes)).
- **Strict parsing**: rejecting every encoding DER forbids rather than accepting what BER would allow, so that no two
  parsers can disagree about what was signed ([§7.5](#75-der-pem-and-x509)).
- **SubBytes**: the AES step that puts every byte of the state through the S-box; AES's only nonlinear step
  ([§3.1](#31-the-structure-of-aes)).
- **Tag**: a short value computed over a message with a key, which lets the receiver check that the message is the one
  that was sent ([§1.1](#11-primitives-keys-and-nonces)).
- **TBSCertificate**: the part of an X.509 certificate the issuer signs, its tag and length included
  ([§7.5](#75-der-pem-and-x509)).
- **Timing attack**: recovering a secret from how long operations take, by a network peer measuring responses or
  another process on the same core ([§9](#9-constant-time)).
- **TLV**: tag, length, value, the shape of every DER element; DER's length is definite and in its shortest form, one
  byte below 128 ([§7.5](#75-der-pem-and-x509)).
- **Traffic secret**: one of TLS 1.3's secrets for one direction and stage (handshake or application), expanded into an
  AEAD key and IV and replaced at a KeyUpdate ([§7.6](#76-tls-13-the-key-schedule-and-the-record-layer)).
- **Transcript hash**: the hash of the handshake messages so far, to which Derive-Secret binds each secret
  ([§7.6](#76-tls-13-the-key-schedule-and-the-record-layer)).
- **Two-time pad**: one keystream used for two messages, so that the XOR of the ciphertexts is the XOR of the
  plaintexts ([§1.2](#12-confidentiality-block-ciphers-stream-ciphers-modes)).
- **Universal hash**: a keyed hash under which any two different messages collide for few keys, such as a polynomial
  evaluated at a secret point ([§4.1](#41-authenticating-with-a-polynomial-universal-hashing)).
- **Variable-time instruction, early exit**: an instruction that takes longer for some operands (division on many
  CPUs); a comparison that stops at the first difference ([§9.1](#91-what-can-leak)).
- **X.509**: the DER format of certificates (RFC 5280): a TBSCertificate, its signature algorithm, and the signature
  ([§7.5](#75-der-pem-and-x509)).
- **X9.63 representation**: a public point's uncompressed encoding, `04` ‖ x ‖ y; the compressed form is `02` or `03`
  (y's parity) ‖ x ([§6.2](#62-p-256-and-p-384)).
- **xtime**: multiplication by x in GF(2⁸): a shift left by one bit, then an XOR with `0x1B` if bit 7 was set
  ([§3.2](#32-gf2-another-field-behind-subbytes-and-mixcolumns)).
