# From bits to ciphertext: the mathematics and hardware behind BytesCrypto

Encryption hides a message, a signature proves who approved it, and a hash gives it a fingerprint that no other message
can be made to match. Each is a small function with a precisely stated promise, and the promise rests on mathematics
that can be followed in small numbers: remainders, polynomials, points on a curve. This page explains the promises, the
mathematics, and the ARMv8 instructions that compute it at gigabytes a second. It ends with what correct code can still
give away: its key, through the time it takes.

**What BytesCrypto is.** The cryptography module of Bytes, our Swift package for reading and writing binary data. All of
its algorithms are written in Swift. It is not independently audited. This page designs no protocols and proves nothing:
security notions appear only as far as they explain a design choice.
<!-- src: Bytes/Sources/BytesCrypto/ChaCha20Poly1305.swift, the type's documentation ("not independently audited") -->

**How to read it.** Remainders and powers are all the mathematics you need to begin. [§1](#1-what-each-primitive-is-for)
says what each primitive is for, [§2](#2-arithmetic-groups-fields-limbs-and-montgomery) builds the arithmetic, and §3 to
§7 take the primitives one at a time, each with an example in small numbers or a published one to check against.
[§8](#8-the-hardware-armv8s-cryptography-instructions) is about the instructions, and [§9](#9-constant-time) about time
as a leak. A new word is bold where it first appears, and the [Glossary](#glossary) has them all. Two other pages belong
to this subject: [Swift to Silicon](FOUNDATIONS.md) explains pipelines, vector registers, and how to read ARM64
assembly, and [Fast, Safe Cryptography in Swift](CRYPTO-OPTIMIZATION.md) has the APIs, the fast code, and the
comparisons with other libraries.

**The machines.** Times and cycles are those of one performance core of an Apple M3 Ultra (24 performance and 8
efficiency cores, about 4.05 GHz) with macOS 27.3.1 and Swift 6.4.4, in release builds. A few experiments were only made
on an Apple M1 Max (8 performance and 2 efficiency cores, about 3.23 GHz). They say so, and no sentence compares one
machine's number with the other's. Unless a listing says otherwise, its assembly is what that compiler emits for
BytesCrypto's default build, printed by `xcrun objdump -d --no-show-raw-insn --symbolize-operands`.
<!-- src: Tools/machine, 2026-12-31: Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4; Tools/probes/results/M3-Ultra-2026-12-30/machine.tsv; before: Tools/probes/results/M3-Ultra-2026-12-16/machine.tsv (macos 27.3 (26C62); xcode 27.3 (27C47); swift 6.4.4) and insn-clock.tsv (median 4.055 GHz); insn.tsv of that set against 2026-11-29 (every instruction row this document quotes within noise; the `aese`+`aesmc` pair reads 2.67 cycles, not 2.70); sysctl 2026-12-20: Apple M3 Ultra, 24 performance and 8 efficiency cores; Bytes/FOUNDATIONS.md "The machines"; Bytes/Benchmarks/RESULTS.md lines 10–11 (M3 Ultra except the sections marked M1 Max); CryptoComparison/RESULTS.md header (M1 Max); Tools/probes/results/M3-Ultra-2026-11-29/machine.tsv (macos 27.2.1 (26B131), xcode 27.3, swift 6.4.4) and insn-clock.tsv (median 4.050 GHz) -->

## Contents

- [Results in brief](#results-in-brief)
- [1. What each primitive is for](#1-what-each-primitive-is-for)
  - [1.1 Primitives, keys, and nonces](#11-primitives-keys-and-nonces)
  - [1.2 Confidentiality: block ciphers, stream ciphers, modes](#12-confidentiality-block-ciphers-stream-ciphers-modes)
  - [1.3 Integrity: hashes, MACs, AEAD](#13-integrity-hashes-macs-aead)
  - [1.4 Keys from other keys: KDFs and password hashing](#14-keys-from-other-keys-kdfs-and-password-hashing)
  - [1.5 Public keys: agreement, signatures, encryption,
    certificates](#15-public-keys-agreement-signatures-encryption-certificates)
  - [1.6 Where each primitive sits, and what is not here](#16-where-each-primitive-sits-and-what-is-not-here)
- [2. Arithmetic: groups, fields, limbs, and Montgomery](#2-arithmetic-groups-fields-limbs-and-montgomery)
  - [2.1 Modular arithmetic, groups, and fields](#21-modular-arithmetic-groups-and-fields)
  - [2.2 Big integers as limbs](#22-big-integers-as-limbs)
  - [2.3 Montgomery form](#23-montgomery-form)
  - [2.4 Constant-time arithmetic, in one paragraph (forward to
    §9)](#24-constant-time-arithmetic-in-one-paragraph-forward-to-9)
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
  - [5.7 SHA-3 and the sponge](#57-sha-3-and-the-sponge)
- [6. Elliptic curves](#6-elliptic-curves)
  - [6.1 The group law](#61-the-group-law)
  - [6.2 P-256 and P-384](#62-p-256-and-p-384)
  - [6.3 Coordinates: affine, projective, Jacobian](#63-coordinates-affine-projective-jacobian)
  - [6.4 Scalar multiplication](#64-scalar-multiplication)
  - [6.5 Field inversion and square roots](#65-field-inversion-and-square-roots)
  - [6.6 ECDH](#66-ecdh)
  - [6.7 ECDSA and its nonces](#67-ecdsa-and-its-nonces)
  - [6.8 Curve25519 and X25519](#68-curve25519-and-x25519)
  - [6.9 Edwards curves and Ed25519](#69-edwards-curves-and-ed25519)
  - [6.10 P-521](#610-p-521)
- [7. RSA, HPKE, certificates, and TLS 1.3](#7-rsa-hpke-certificates-and-tls-13)
  - [7.1 RSA](#71-rsa)
  - [7.2 Padding: PKCS #1 v1.5 and PSS](#72-padding-pkcs-1-v15-and-pss)
  - [7.3 RSA in Montgomery form, and entering it by division](#73-rsa-in-montgomery-form-and-entering-it-by-division)
  - [7.4 HPKE (RFC 9180), base mode](#74-hpke-rfc-9180-base-mode)
  - [7.5 DER, PEM, and X.509](#75-der-pem-and-x509)
  - [7.6 TLS 1.3: the key schedule and the record layer](#76-tls-13-the-key-schedule-and-the-record-layer)
  - [7.7 RSA signing and the Chinese remainder theorem](#77-rsa-signing-and-the-chinese-remainder-theorem)
  - [7.8 ML-KEM: key encapsulation on lattices](#78-ml-kem-key-encapsulation-on-lattices)
  - [7.9 QUIC packet and header protection](#79-quic-packet-and-header-protection)
  - [7.10 RSA encryption and padding oracles](#710-rsa-encryption-and-padding-oracles)
- [8. The hardware: ARMv8's cryptography instructions](#8-the-hardware-armv8s-cryptography-instructions)
  - [8.1 What the CPU provides, and how code asks](#81-what-the-cpu-provides-and-how-code-asks)
  - [8.2 AES: `aese`, `aesmc`, and why twelve blocks](#82-aes-aese-aesmc-and-why-twelve-blocks)
  - [8.3 `pmull` and GHASH](#83-pmull-and-ghash)
  - [8.4 SHA instructions](#84-sha-instructions)
  - [8.5 NEON for ARX: ChaCha20 across lanes](#85-neon-for-arx-chacha20-across-lanes)
  - [8.6 Integer multiply, carries, and flags](#86-integer-multiply-carries-and-flags)
  - [8.7 What the portable builds do instead](#87-what-the-portable-builds-do-instead)
  - [8.8 Chains and throughput, side by side](#88-chains-and-throughput-side-by-side)
- [9. Constant time](#9-constant-time)
  - [9.1 What can leak](#91-what-can-leak)
  - [9.2 Techniques](#92-techniques)
  - [9.3 Data Independent Timing](#93-data-independent-timing)
  - [9.4 What is deliberately variable time](#94-what-is-deliberately-variable-time)
  - [9.5 How we check it, and what the checks cannot see](#95-how-we-check-it-and-what-the-checks-cannot-see)
- [Standards](#standards)
- [Glossary](#glossary)
- [Further reading](#further-reading)

## Results in brief

What does all of this cost? The table has one job for each kind of primitive, on one core of an M3 Ultra, beside the
fastest of the other libraries on the same machine: CryptoKit, Security, CommonCrypto, BoringSSL, AWS-LC, and
swift-crypto. Read it by orders of magnitude first. Encrypting and hashing run at gigabytes a second, an operation with
a public key takes microseconds, and turning a password into a key takes milliseconds on purpose.

| Job | BytesCrypto | Fastest other | Explained in |
|---|---:|---|---|
| AES-128 in counter mode, 1 MB | 51.7 µs (20 GB/s) | 56.4 µs, CommonCrypto | [§3](#3-block-ciphers-aes-and-counter-mode) |
| AES-128-GCM, sealing 1 MB | 77.1 µs (14 GB/s) | 88.7 µs, AWS-LC | [§4](#4-authenticated-encryption-gcm-chacha20-poly1305) |
| ChaCha20-Poly1305, sealing 1 MB | 356 µs (2.9 GB/s) | 500 µs, AWS-LC | [§4](#4-authenticated-encryption-gcm-chacha20-poly1305) |
| SHA-256, 1 MB | 336 µs (3.1 GB/s) | 336 µs, BoringSSL | [§5.2](#52-sha-256-schedule-rounds-and-sha-512s-pairing) |
| scrypt, N = 2¹⁴, r = 8 | 14.4 ms | 14.7 ms, swift-crypto | [§5.6](#56-scrypt) |
| P-256, signing | 7.8 µs | 11.1 µs, BoringSSL | [§6.7](#67-ecdsa-and-its-nonces) |
| P-256, checking a signature | 27.3 µs | 28.0 µs, BoringSSL | [§6.7](#67-ecdsa-and-its-nonces) |
| X25519, a shared secret | 15.9 µs | 14.2 µs, AWS-LC | [§6.8](#68-curve25519-and-x25519) |
| Ed25519, signing 64 bytes | 4.3 µs | 4.6 µs, AWS-LC | [§6.9](#69-edwards-curves-and-ed25519) |
| RSA-2048, signing | 347 µs | 327 µs, AWS-LC | [§7.7](#77-rsa-signing-and-the-chinese-remainder-theorem) |
| RSA-2048, checking a signature | 8.6 µs | 9.4 µs, AWS-LC | [§7.1](#71-rsa) |
| ML-KEM-768, decapsulating | 2.9 µs | 7.0 µs, BoringSSL | [§7.8](#78-ml-kem-key-encapsulation-on-lattices) |
<!-- src: CryptoComparison/RESULTS.md "2026-12-31, evening: every row on the final code (Apple M3 Ultra …)", raw rows (comparisons-1231.noindex/first/crypto.out), times: AES-128-CTR 1 MB 51,679 ns (CommonCrypto 56,351); AES-128-GCM seal 1 MB 77,055 (AWS-LC 88,703); ChaCha20-Poly1305 seal 1 MB 356,095 (AWS-LC 499,711); SHA-256 1 MB 336,383 (BoringSSL 336,383); scrypt N=2^14 r=8 p=1 14,442,495 (swift-crypto 14,712,831); P-256 sign digest 7,770,111 a thousand (BoringSSL 11,141,119), verify digest 27,262,975 (27,951,103); X25519 shared secret 15,859,711 (AWS-LC 14,213,119); Ed25519 sign 64 B 4,345,855 (AWS-LC 4,587,519); RSA-2048 sign PKCS #1 v1.5 346,879 ns (AWS-LC 327,423), verify 8,601,599 a thousand (AWS-LC 9,363,455); ML-KEM-768 decapsulate 2,877,439 (BoringSSL 7,049,215); 1 MB is 2²⁰ bytes; rates are 2²⁰ ÷ the time -->

(1 MB is 2²⁰ bytes.) A signature on P-256 costs as much as encrypting a hundred kilobytes with AES-GCM, which is why
protocols agree on a key once and then encrypt with it. Others are faster in two of these rows: AWS-LC's assembly
computes X25519's shared secret and RSA's signature in less time.

## 1. What each primitive is for

Cryptography arrives as a list of names: AES, GCM, SHA-256, HMAC, HKDF, ECDSA. Each name is a small function with a
precisely stated promise, and the promise decides how the function may be used and how it must be written. Two examples.
A certain number that goes into an encryption must never be used twice, because the promise of hiding the message
depends on it. And a check of sixteen bytes must not stop at the first wrong one, because the time it takes would tell a
forger how many were right. This section defines the words that the rest of the page uses, and ties each to the
BytesCrypto type that implements it. The mathematics starts in [§2](#2-arithmetic-groups-fields-limbs-and-montgomery).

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

BytesCrypto's authenticated ciphers show all of these in one call. The example is `AESGCM`:

```swift
// AESGCM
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
| Block cipher | a keyed permutation of 16-byte blocks that looks random without the key | `AES` | [§3](#3-block-ciphers-aes-and-counter-mode) |
| Mode of operation | turns the block cipher into a cipher for messages of any length | `AES.Counter`, `AES.counterMode(_:into:counter:)` | [§3.4](#34-counter-mode-and-its-three-layouts) |
| Stream cipher | a keystream that looks random, XORed with the message | ChaCha20 (internal, inside the AEAD) | [§4.4](#44-chacha20-add-rotate-xor) |
| AEAD | confidentiality and integrity of a message and its associated data | `AESGCM`, `ChaCha20Poly1305` | [§4](#4-authenticated-encryption-gcm-chacha20-poly1305) |
| Hash | a fixed-size fingerprint nobody can make collide | `SHA1`, `SHA224`, `SHA256`, `SHA384`, `SHA512`, `SHA3_224` to `SHA3_512`, `BLAKE2sp`; `MD5` for formats that require it | [§5](#5-hashes-macs-and-key-derivation), [§5.7](#57-sha-3-and-the-sponge) |
| Extendable-output function | as many unpredictable bytes of output as asked for | `SHAKE128`, `SHAKE256` | [§5.7](#57-sha-3-and-the-sponge) |
| MAC | a tag nobody without the key can forge | `HMAC`; GHASH and Poly1305 inside the AEADs | [§5.3](#53-hmac), [§4.1](#41-authenticating-with-a-polynomial-universal-hashing) |
| KDF | keys from a secret that is not yet a uniform key | `HKDF` | [§5.4](#54-hkdf) |
| Password hash | keys from a password, made expensive to guess | `PBKDF2`, `Scrypt` | [§5.5](#55-pbkdf2), [§5.6](#56-scrypt) |
| Key agreement | a shared secret from each side's public key | `P256.PrivateKey.sharedSecret(with:)`, `P384`'s, `P521`'s, `X25519`'s; HPKE | [§6.6](#66-ecdh), [§6.8](#68-curve25519-and-x25519) |
| Key encapsulation | a fresh shared secret, sent to a public key, that quantum computers are not known to recover | `MLKEM768` | [§7.8](#78-ml-kem-key-encapsulation-on-lattices) |
| Signature | proof that the holder of a private key approved a message | ECDSA (`P256`, `P384`, `P521`); RSA PKCS #1 v1.5 and PSS; `Ed25519` (all sign and verify) | [§6.7](#67-ecdsa-and-its-nonces), [§6.9](#69-edwards-curves-and-ed25519), [§6.10](#610-p-521), [§7.1](#71-rsa), [§7.7](#77-rsa-signing-and-the-chinese-remainder-theorem) |
| Public-key encryption | encrypt to a public key | `HPKE`; `RSA.PublicKey.encrypt` | [§7.4](#74-hpke-rfc-9180-base-mode), [§7.10](#710-rsa-encryption-and-padding-oracles) |
| Certificate | a public key bound to a name by a signature | `X509Certificate`, `isSigned(by:)` | [§7.5](#75-der-pem-and-x509) |
<!-- src: Bytes/Sources/BytesCrypto: MD5.swift, BLAKE2.swift, AESDecryption.swift (AES.decrypt, AES.CBCDecryptor), ChaCha20Poly1305.swift (`enum ChaCha20` has no access modifier: internal), SHA.swift (public SHA1, SHA224, SHA256, SHA384, SHA512), KeyDerivation.swift (public HMAC, PBKDF2, HKDF), Scrypt.swift, NISTCurves.swift (sharedSecret(with:), signature(for:), isValidSignature), RSA.swift, RSASigning.swift, RSAEncryption.swift, HPKE.swift, X509Certificate.swift -->

### 1.2 Confidentiality: block ciphers, stream ciphers, modes

Start with a cipher small enough to write down. On blocks of two bits there are four possible blocks, and a key can
stand for one way to shuffle them: 00 becomes 10, 01 becomes 00, 10 becomes 11, and 11 becomes 01, say. There are 4 · 3
· 2 · 1 = 24 such shuffles. To encrypt a block, look it up; to decrypt, look it up backwards.

A **block cipher** is the same with blocks far too large for a table: a family of **permutations** (mappings that can be
undone) of fixed-size blocks, one permutation for each key. AES's blocks are 16 bytes: `AES.encrypt(_:)` maps a
`SIMD16<UInt8>` to another. Its promise can be put as a game. A box holds either AES with a key you don't know, or a
permutation drawn at random from all there are. You may send it as many blocks as you like, and then have to say which
of the two it is. If nobody can do noticeably better than by tossing a coin, the cipher is **indistinguishable** from a
random permutation, and its output says nothing about its input. Most promises on this page have this shape.

A block cipher alone encrypts exactly 16 bytes. A **mode of operation** extends it to messages.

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

That makes a block cipher into a **stream cipher**: a generator of keystream XORed with the data. Three properties
follow, and BytesCrypto relies on each. There is no padding: a 37-byte message is 37 bytes of ciphertext. Encryption and
decryption are one function (`AES.counterMode(_:into:counter:)` does both). And every block is independent of the
others: block 1000's keystream needs only its counter, which is why AES-CTR can keep twelve blocks in the cipher's
pipeline at once ([§8.2](#82-aes-aese-aesmc-and-why-twelve-blocks)) and split a message across cores ([Fast, Safe
Cryptography in Swift, §6.2](CRYPTO-OPTIMIZATION.md#62-counter-mode-advance-by-the-chunks-start)). ChaCha20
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
agree (the zero byte: both messages have `L` third). This failure is the **two-time pad**. For AES-GCM a repeated nonce
is worse: the two tags together give an equation whose roots include the hash key H
([§4.1](#41-authenticating-with-a-polynomial-universal-hashing)), and with H the attacker can forge tags for any message
under that key. Joux described the attack in his comments to NIST, "Authentication failures in NIST version of GCM"
(2006, [PDF](https://csrc.nist.gov/csrc/media/projects/block-cipher-techniques/documents/bcm/joux_comments.pdf)); Böck,
Zauner, Devlin, Somorovsky, and Jovanovic found TLS servers on the Internet repeating GCM nonces and forged content on
them ("Nonce-Disrespecting Adversaries", WOOT 2016, [ePrint 2016/475](https://eprint.iacr.org/2016/475)).

BytesCrypto's counter mode counts in three layouts, because three formats count differently;
[§3.4](#34-counter-mode-and-its-three-layouts) shows them.

### 1.3 Integrity: hashes, MACs, AEAD

Encryption alone hides a message without protecting it: flip a ciphertext bit under counter mode and the same plaintext
bit flips ([§3.5](#35-what-aes-alone-does-not-give)). Integrity needs a second kind of primitive.

Everybody knows one kind of fingerprint of a message: a checksum. The sum of its bytes modulo 256 notices most
accidents, but “AB” and “BA” have the same sum, and anybody can append a byte that gives a message whatever sum they
want. Against somebody who tries, it protects nothing.

A **hash function** maps any input to a fixed-size **digest** (32 bytes for SHA-256) with three promises, from weakest
to strongest attacker goal. **Preimage resistance:** given a digest, nobody can find an input that hashes to it.
**Second-preimage resistance:** given an input, nobody can find another with the same digest. **Collision resistance:**
nobody can find any two inputs with the same digest. Collisions are the easiest to find. Among 23 people two probably
share one of the 365 birthdays, because there are 253 pairs of them. In the same way, among about 2^(n/2) random inputs
to an n-bit hash two probably collide (the **birthday bound**), so a 256-bit hash offers about 2¹²⁸ work against
collisions. SHA-1 (160 bits) has had practical collisions since 2017; BytesCrypto keeps it because formats require
HMAC-SHA1 and PBKDF2-HMAC-SHA1 (WinZip AES, TOTP), and HMAC does not depend on collision resistance.
<!-- src: Bytes/Sources/BytesCrypto/SHA.swift, SHA1 doc comment ("Broken for collision resistance, but still what HMAC-SHA1 and PBKDF2-HMAC-SHA1 use where formats require them (WinZip AES, TOTP); HMAC doesn't depend on collision resistance"); the 2017 collision: Stevens, Bursztein, Karpman, Albertini, Markov, "The first collision for full SHA-1" (CRYPTO 2017, https://shattered.io) -->

A hash has no key, so anyone can recompute it: a hash sent next to a message protects nothing against an attacker who
changes both. A **MAC** (message authentication code) is a keyed tag: computing it needs the key, and the promise is
that nobody without the key can produce a valid tag for a message the key's holders did not tag (a **forgery**).
BytesCrypto's general-purpose MAC is `HMAC` ([§5.3](#53-hmac)); the AEADs carry their own, GHASH and Poly1305
([§4.1](#41-authenticating-with-a-polynomial-universal-hashing)).

Checking a tag has a trap. The obvious comparison stops at the first differing byte, so it returns sooner the earlier
the difference is. An attacker who can time it learns how many leading bytes of a guessed tag were right, and finds a
valid tag a byte at a time: at most 256 guesses per byte, 16 × 256 for a 16-byte tag (times the measurements each guess
needs), instead of 2¹²⁸. BytesCrypto compares tags with `constantTimeEquals(_:_:)`, which ORs the differences of every
byte together and looks at the result once:

```swift
// constantTimeEquals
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
depends on the bytes ([§9.5](#95-how-we-check-it-and-what-the-checks-cannot-see) has the listing).
<!-- src: listings/README.md "constantTimeEquals standalone" and listings/constant-time-equals.txt (the release object of BytesCrypto, Xcode 27.3, Swift 6.4.4): every conditional branch tests the length or a loop counter; the result is cset -->

An **AEAD** (authenticated encryption with associated data) is encryption and a MAC designed together under one key:
`seal` encrypts the message and returns a tag over the ciphertext and the associated data; `open` recomputes the tag,
compares, and decrypts only a message whose tag matches. BytesCrypto's two AEADs, `AESGCM` and `ChaCha20Poly1305`, make
one contract: the message is encrypted and decrypted in place, the nonce is 12 bytes, the tag 16 bytes, and a message
that fails its check throws `BytesError.mismatch` and is left holding the ciphertext it was given. The order matters:
plaintext from a forged message must never reach the caller, because what a program does with garbage it believed
authentic (an error message, a crash, a different response time) can itself leak. [§4.3](#43-aes-gcm-assembled) shows
how the hardware AES-GCM path decrypts while it hashes and still keeps the contract.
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
derivation runs. A **password hash** makes each guess expensive. PBKDF2 ([RFC
8018](https://www.rfc-editor.org/rfc/rfc8018) §5.2) iterates HMAC thousands of times, which costs time but almost no
memory, so a GPU runs thousands of guesses side by side. scrypt ([RFC 7914](https://www.rfc-editor.org/rfc/rfc7914))
also needs a large table in memory for each guess (16 MiB at N = 2¹⁴, r = 8), so parallel guessing needs parallel
memory. A random key needs neither: it is already uniform, and there is nothing to guess.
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

In BytesCrypto that is `P256.PrivateKey.sharedSecret(with:)` (32 bytes, the x-coordinate), P-384's (48 bytes), P-521's
(66 bytes), and X25519's (32 bytes, [§6.8](#68-curve25519-and-x25519)). The shared secret is input to a KDF, never a key
by itself ([§6.6](#66-ecdh)).

A **signature** reverses the roles: the private key's holder computes a value over a message that anyone with the public
key can check, and nobody without the private key can produce one for a new message. BytesCrypto signs and verifies
ECDSA on P-256, P-384, and P-521 ([§6.7](#67-ecdsa-and-its-nonces)), Ed25519
([§6.9](#69-edwards-curves-and-ed25519)), and RSA in the PKCS #1 v1.5 and PSS encodings ([§7.1](#71-rsa),
[§7.7](#77-rsa-signing-and-the-chinese-remainder-theorem)).

**Hybrid encryption** encrypts to a public key without encrypting the message with public-key arithmetic: the sender
makes a fresh key pair, agrees a secret with the recipient's public key, derives an AEAD key from it, and seals the
message; the recipient repeats the agreement with its private key. HPKE ([RFC
9180](https://www.rfc-editor.org/rfc/rfc9180)) standardizes this, and `HPKE.Sender`/`HPKE.Recipient` implement its base
mode over P-256 ([§7.4](#74-hpke-rfc-9180-base-mode)).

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
  EC["P256, P384, P521"] --> ECDSA["ECDSA"]
  EC --> ECDH["ECDH"]
  ECDH --> HPKE
  X["X25519"] --> TLS
  ECDH --> TLS
  KECCAK["SHA3, SHAKE"] --> MLKEM["MLKEM768"]
  MLKEM -- "with X25519" --> TLS
  ED["Ed25519"] --> X509["X509Certificate.isSigned(by:)"]
  RSA["RSA"] --> X509
  ECDSA --> X509
```

What BytesCrypto does not implement, so that you do not look for it:

- **HPKE over X25519.** `HPKE` uses P-256 only.
- **X.509 path validation.** `isSigned(by:)` checks one link. `CertificateVerifier`, in the package's BytesTLS module,
  validates a server's chain to a trust store. It checks revocation only when you ask, against revocation lists you give
  it or a status response the server sent ([§7.5](#75-der-pem-and-x509)).
- **Fetching revocation data.** Nothing downloads a revocation list or asks a status responder, and certificate
  transparency is not looked at.
- **TLS handshake messages.** BytesCrypto has the key schedule, traffic keys, and the record layer. BytesTLS builds and
  parses a client's handshake on top of them, for TLS 1.3 and 1.2; there is no server.
- **CBC encryption.** `AES.CBCDecryptor` decrypts CBC, which some archive formats and encrypted key files use; nothing
  writes it.
- **Writing key files, and single DES.** `PrivateKeyPEM` and `PKCS12` only read; PBES1, the old scheme with single DES,
  is not implemented; triple DES and RC2 are there only to decrypt, inside those two types.
- **Argon2.**
- **ML-KEM-512 and ML-KEM-1024, and post-quantum signatures.** `MLKEM768` is the only post-quantum primitive.
<!-- src: Bytes/Sources/BytesCrypto/AESDecryption.swift header (CBC decryption only); HPKE.swift header (DHKEM(P-256) only); TLS.swift; BytesTLS/CertificateVerifier.swift doc comment and revocationLists; BytesTLS/CertificateStatus.swift verifyStatus; BytesTLS/TLS12ClientConnection.swift; BytesCrypto/PrivateKeyPEM.swift, PKCS12.swift, PasswordEncryption.swift header, LegacyCiphers.swift; MLKEM.swift (only MLKEM768); CryptoComparison/RESULTS.md "2026-12-24" ("ML-KEM-1024 isn't there"); no Argon2 in BytesCrypto -->

[Fast, Safe Cryptography in Swift, §2](CRYPTO-OPTIMIZATION.md#2-the-apis-one-primitive-at-a-time) documents each API
with examples and the code it replaces.

## 2. Arithmetic: groups, fields, limbs, and Montgomery

RSA, the elliptic curves, ECDSA's scalars, and Poly1305 all compute with integers far wider than a register, modulo a
large number. This section builds that arithmetic from the definitions: residues and inverses, the two algebraic
structures every later section names (groups and fields), numbers as arrays of 64-bit limbs, and Montgomery's way of
reducing without dividing. Each idea comes with a small example you can check by hand.

### 2.1 Modular arithmetic, groups, and fields

A clock counts modulo 12: five hours after nine it shows two, because 9 + 5 = 14 and 14 leaves the remainder 2. Two
integers are **congruent** modulo n, written a ≡ b (mod n), when n divides a − b: 14 ≡ 2 (mod 12). Arithmetic modulo n
works on the **residues** 0, 1, …, n − 1: add or multiply as usual, then take the remainder. A **modular inverse** of a
is a number a⁻¹ with a · a⁻¹ ≡ 1 (mod n). It exists exactly when gcd(a, n) = 1. Modulo 17: 5 · 7 = 35 = 2 · 17 + 1, so
5⁻¹ ≡ 7 (mod 17).

**Groups.** Multiply by 3 again and again, modulo 17. All sixteen nonzero residues appear before the 1 comes back:

| k | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 | 11 | 12 | 13 | 14 | 15 | 16 |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 3ᵏ mod 17 | 3 | 9 | 10 | 13 | 5 | 15 | 11 | 16 | 14 | 8 | 7 | 4 | 12 | 2 | 6 | 1 |
<!-- src: probes/cf-a/check-model.mjs, "3^k mod 17" line (node) -->

Look at these sixteen numbers and their multiplication. The product of two of them is always one of them. The 1 changes
nothing. Each has an inverse, a number that takes it back to 1: 3 · 6 = 18 ≡ 1. And it doesn't matter how a product of
three is bracketed. A set with an operation of which all of this is true is a **group**, and its 1 is the **identity**.
The nonzero residues modulo any prime are one, but the elements needn't be numbers: in [§6](#6-elliptic-curves) they are
points on a curve, and the operation is written as an addition.

Here every element is a power of 3. Such a group is **cyclic**, and 3 is a **generator** of it. The **order** of an
element is the number of steps until it returns to 1: 16 for the 3, and 2 for 16 = 3⁸, since 16 · 16 = 256 ≡ 1. The
order of a group is its number of elements. The powers of any one element are a group within the group, a **subgroup**,
whose order divides the large one's: the powers of 4 are 4, 16, 13, and 1, and 4 divides 16.

Now read the table backwards. Given 13, which power of 3 is it? That is the **discrete logarithm** problem. Here it is a
lookup: 3⁴. In a well-chosen group of 2²⁵⁶ elements nobody knows a fast way, while the forward direction, the power, is
quick. Everything in §6 rests on that difference.

**Fields.** Modulo 17 you can also divide. 3/5 means 3 · 5⁻¹ = 3 · 7 = 21 ≡ 4, and indeed 4 · 5 = 20 ≡ 3. Modulo 16 you
can't always: 2 has no inverse, because 2 · x is even for every x and never leaves the remainder 1. A set in which you
can add, subtract, multiply, and divide by everything but 0, with the rules you know from fractions, is a **field**. The
integers modulo a prime p are one, written **GF(p)**: gcd(a, p) = 1 for every nonzero residue, so each has an inverse.
The curves' coordinates live in GF(p) for a 256- or 384-bit p.
[§3.2](#32-gf2-another-field-behind-subbytes-and-mixcolumns) builds a field of 256 elements that is not the integers mod
anything (AES's), and [§4.2](#42-gf2-and-ghash) one of 2¹²⁸ elements (GCM's).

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
input takes the same operations. A form of Euclid can be given the same property by fixing the number of steps and
making every choice with a mask. BytesCrypto uses that form, **safegcd**, to invert secrets modulo the primes and orders
of its curves ([§6.5](#65-field-inversion-and-square-roots)). Public values, such as the s of an ECDSA signature being
verified, may take a faster form that branches on the value.
<!-- src: Bytes/Sources/BytesCrypto/SafeGCD.swift header; P256Field.swift, P256Scalar.swift, Curve25519Field.swift `inverted`; ECField.swift `Residue.inverted`, `invertedVariableTime` -->

Square-and-multiply is also how RSA verification raises a signature to the public exponent. The usual exponent e = 65537 =
2¹⁶ + 1 is a 1 followed by fifteen 0s and a 1: sixteen squarings and one multiplication (`RSAModulus.power`, which may
branch on e's bits because e is public).
<!-- src: Bytes/Sources/BytesCrypto/RSA.swift RSAModulus.power (left to right from bit 62 − leadingZeroBitCount, a square per bit, a multiply where the bit is 1); probes/cf-a/check-model.mjs "65537: 16 squarings, 1 multiplication"; CryptoComparison/RESULTS.md "2026-11-28: phase 4, RSA" ("e = 65537 is 16 squarings and one multiplication") -->

### 2.2 Big integers as limbs

A 256-bit number does not fit a register, so it is stored as an array of 64-bit **limbs**, least significant first: x =
x₀ + x₁·2⁶⁴ + x₂·2¹²⁸ + x₃·2¹⁹². The limb size is the **radix**, 2⁶⁴ here. BytesCrypto uses four limbs for P-256 (the
field `P256Field` and the scalars modulo the group order, `P256Scalar`, each store four as properties) and six for P-384
(`P384Field`, `P384Scalar`). RSA uses 16 to 64 limbs, 1024 to 4096 bits.
<!-- src: Bytes/Sources/BytesCrypto/P256Field.swift (var w0, w1, w2, w3); ECCurve.swift (P256Curve Scalar = Residue<4, P256OrderModulus>, P384 Residue<6, P384OrderModulus>; P256FieldModulus.modulus [p0, p1, 0, p3, 0, 0]); ECField.swift MontgomeryModulus ("six of them, of which a 4-limb modulus uses the first four"); RSA.swift header ("specialized for 16, 24, 32, 48, and 64 limbs (1024 to 4096 bits") -->

Adding limbs needs a **carry**: the sum of two 64-bit limbs and a carry in can be 65 bits, and the 65th bit goes into
the next limb's sum. ARM64 has instructions for exactly this: `adds` adds and sets the carry flag, `adcs` adds two
registers and the carry flag and sets the flag again. Subtraction is the mirror, with a **borrow** (`subs`, `sbcs`).
Multiplying two limbs gives a 128-bit product in two instructions: `mul` for the low 64 bits and `umulh` for the high 64.

Multiplying two n-limb numbers by schoolbook makes n² **partial products** aⱼ·bᵢ, each two limbs wide; product aⱼ·bᵢ
belongs at limb position i + j (its low limb) and i + j + 1 (its high limb). There are two orders in which to add them
up.

- **Operand scanning** goes row by row: for each bᵢ, form the whole row a·bᵢ, then add it to the running sum at offset
  i. Each row has two carry chains: one combining its products' high and low limbs into the row, one adding the row to
  the sum. P-256's product, `WideProduct.multiply`, is written that way, `ECField.montgomeryRow` and `P256Scalar.row`
  interleave a row of the product with a row of the reduction (CIOS, "coarsely integrated operand scanning"), and
  `RSAModulus` adds rows four limbs wide into a window held in registers.
- **Product scanning** goes column by column: for result limb k, add every aⱼ·bₖ₋ⱼ into a three-limb accumulator, emit
  the accumulator's low limb as result limb k, shift the accumulator down a limb, and go on. One carry chain runs
  through the accumulator.
<!-- src: Bytes/Sources/BytesCrypto/P256Field.swift `*` and row; ECField.swift montgomeryRow; P256Scalar.swift row; RSA.swift RSAModulus.multiply -->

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
has that many links. Row i's two chains have three and four links. <!-- web -->(The figure does a 4 × 4 product, with 8-bit or
64-bit limbs you type.)<!-- /web -->
<!-- /viz -->
<!-- src: probes/cf-a/check-model.mjs, "3-limb" lines (node; the same model the figure runs, checked against BigInt multiplication on 400 random 4-limb pairs) -->

The order matters to the machine. A straightforward product scan costs five instructions a product (`mul`, `umulh`,
`adds`, `adcs`, `cinc`) and runs one carry chain through the accumulator. RSA instead works in blocks of four limbs: a
row of four products is summed in one chain and added to the window in a second, so a block of 16 products keeps the
window in registers. The window loops take 5.3 instructions a product, and the whole functions 5.6–5.9, where product
scanning takes 7.9–9.5. The block form runs at 1.05–1.13 cycles a product, the bound of the two multipliers.
<!-- src: Bytes/Sources/BytesCrypto/RSA.swift RSAModulus doc comment; CryptoComparison/RESULTS.md "2026-12-21: RSA Montgomery products" -->

A carry chain is also a dependency chain ([Swift to Silicon,
§1.2](FOUNDATIONS.md#12-latency-throughput-and-dependency-chains)): each `adcs` reads the flag the previous one wrote,
and no amount of issue width runs one chain faster than a link at a time. Splitting a long chain into shorter
independent ones lets them overlap. [§8.6](#86-integer-multiply-carries-and-flags) shows the instructions and what the
compiler does with interleaved chains.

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

The idea in small numbers: 3420 isn't divisible by 128. But modulo 97 we may add any multiple of 97 without changing
anything, and 3420 + 36 · 97 = 6912 = 54 · 128. So modulo 97, 3420 divided by 128 is 54, and no division by 97 was
needed. The rest of this section says how to find the 36, and what to do about the 128.

**Montgomery form.** Choose R, a power of two with **R > n and gcd(R, n) = 1**; for R = 2ʲ the second condition means n
is odd, which every modulus here is (primes and RSA moduli). BytesCrypto takes R = 2⁶⁴ᵏ for a modulus of k limbs: 2²⁵⁶
for P-256, 2³⁸⁴ for P-384. Instead of a, hold ā = a·R mod n, a's **Montgomery form**. The reduction **REDC** takes a t <
n·R and returns t·R⁻¹ mod n:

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
// RSALimbs.negativeInverse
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
carry chain, with no subtraction:

```swift
// P256Field.reductionRound: clears the lowest of four limbs, and returns the one that comes in above them
static func reductionRound(_ m: UInt64, _ s1: inout UInt64, _ s2: inout UInt64, _ s3: inout UInt64) -> UInt64 {
    let (high, low) = m.multipliedFullWidth(by: p3)
    var c: UInt64 = 0
    s1 = adc(s1, m &<< 32, &c)
    s2 = adc(s2, m &>> 32, &c)
    s3 = adc(s3, low, &c)
    return high &+ c
}
```

The rounds look at a **window** of four limbs that moves up the product by one limb a round. The last carry goes into
the limb that is returned, where it always fits: m·p₃'s high half is at most 2⁶⁴ − 2³². The upper four limbs of the
product wait until the end, and are added once, in one chain. In the textbook's form each round's carry runs through all
the limbs above it; the window saves 7 instructions a product, and five doublings of a point
([§6.3](#63-coordinates-affine-projective-jacobian)) take 1,168 cycles in place of 1,245.
<!-- src: Bytes/Sources/BytesCrypto/P256Field.swift reduce and reductionRound (doc comments); Bytes/Benchmarks/RESULTS-ecc.md "2026-12-31: every curve's inversion, P-256's reduction, and a comb for Ed25519" ("P-256's reduction in a window of four words": 7 instructions fewer a product; five doublings 1,245 → 1,168 cycles; M3 Ultra) -->

The carries are written as LLVM's overflow intrinsics through Swift's `Builtin` module (`addWithCarry`,
`subtractWithBorrow`), which compile to one `adcs` or `sbcs` chain. Carries written through `UInt128` compile to longer
chains that save and restore the flags between interleaved additions. [Fast, Safe Cryptography in Swift,
§3.8](CRYPTO-OPTIMIZATION.md#38-p-256-a-field-written-for-p-a-comb-masked-selection-signed-windows) has the
measurements. P-384's prime has −p⁻¹ mod 2⁶⁴ = `0x0000_0001_0000_0001` (its low limb is 2³² − 1, and (2³² − 1)(2³² + 1) =
2⁶⁴ − 1 ≡ −1), so m would take a shift and an addition; but its six rounds would each wait for the one before, and
BytesCrypto reduces P-384's products without Montgomery form ([§6.2](#62-p-256-and-p-384)).
<!-- src: Bytes/Sources/BytesCrypto/P256Field.swift header comment; LESSONS.md "Carry chains as clang writes them" -->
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
| P-256 field (coordinates) | p | 4 | `P256Field` |
| ECDSA scalars: s = k⁻¹(e + r·d) mod n | the group order n | 4 or 6 | `P256Scalar`, `Residue<6, P384OrderModulus>` |
| RSA verification: sᵉ mod n | the key's modulus | 16, 24, 32, 48, or 64 | `RSAModulus<limbs>` |
| RSA signing ([§7.7](#77-rsa-signing-and-the-chinese-remainder-theorem)) | each prime | 16, 24, or 32 | `RSAModulus<limbs>` |
| Ed25519 scalars ([§6.9](#69-edwards-curves-and-ed25519)) | the base point's order | 4 | `Residue<4, Ed25519OrderModulus>` |
<!-- src: Bytes/Sources/BytesCrypto/P256Field.swift; ECCurve.swift (Scalar typealiases); RSA.swift header; RSASigning.swift; Ed25519.swift `Scalar` -->

Two primes need no Montgomery form because their shape makes plain reduction cheap: 2²⁵⁵ − 19
([§6.8](#68-curve25519-and-x25519)) and 2⁵²¹ − 1 ([§6.10](#610-p-521)). Poly1305 is another such exception: its modulus
2¹³⁰ − 5 is so close to a power of two that reducing directly is cheaper ([§4.5](#45-poly1305-the-field-2--5)).

### 2.4 Constant-time arithmetic, in one paragraph (forward to §9)

Every operation on a secret in this arithmetic takes the same instructions for any value. Carries and borrows are
arithmetic, never tests. Where a result must be chosen (subtract the modulus or not; take a table entry or not), the
code makes a **mask**, a word of all ones or all zeros, from the condition without a branch, and selects with it:
`select(a, b, mask)` = (a & ~mask) | (b & mask). `zeroMask` makes the mask for "is this zero":

```swift
// zeroMask
/// All ones if `value` is zero, else zero, without a branch.
@inline(__always)
func zeroMask(_ value: UInt64) -> UInt64 {
    // `value | −value` has its top bit set exactly when value ≠ 0.
    ((value | (0 &- value)) &>> 63) &- 1
}
```

`P256Field.select`, `P384Field.select`, and the scalars' own `select` apply a mask limb by limb, and the compiler emits
`csel` or bitwise selects. Exponentiations may branch on the exponent's bits when the exponent is public (p − 2 for
inversion, e for RSA). [§9](#9-constant-time) covers what else can leak and how we check it.
<!-- src: Bytes/Sources/BytesCrypto/ECField.swift header ("Carries and borrows are arithmetic, and the conditional subtraction after each operation picks its result with masks, not branches. The exponentiations … branch only on bits of their exponent, a public constant"), zeroMask, Residue.select, subtractModulusIfAbove; P256Field.swift select and reduceOnce -->

## 3. Block ciphers: AES and counter mode

AES is the block cipher under AES-GCM, WinZip's encryption, and Apple Encrypted Archives. It is a short recipe, repeated
ten times: replace every byte by another, move bytes around, mix them, and add a piece of the key. This section says
what each of these steps is for, builds the arithmetic on bytes that two of them need, and runs the standard's own
example through them. Then it turns AES into a stream cipher with counter mode, in the three layouts BytesCrypto
supports.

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
inverse steps in reverse. Counter mode and GCM only ever encrypt; BytesCrypto implements decryption (`AES.decrypt`,
`AES.CBCDecryptor`) for the archive formats that use CBC.
<!-- src: Bytes/Sources/BytesCrypto/AES.swift AES.init(key:) (rounds = wordCount &+ 6), encryptPortably (the steps in FIPS 197's order, no MixColumns in the last round); AESDecryption.swift -->

### 3.2 GF(2⁸): another field, behind SubBytes and MixColumns

SubBytes and MixColumns need to divide bytes, so they need a field of 256 elements, one for each byte. The integers
modulo 256 are not one: 2 has no inverse there, as it has none modulo 16
([§2.1](#21-modular-arithmetic-groups-and-fields)). So the elements are something else: polynomials whose coefficients
are bits.

Read a byte's bits as the coefficients of a polynomial of degree below 8 over **GF(2)**, the field of two elements where
1 + 1 = 0. Bit k is the coefficient of xᵏ: `0x57` = `0101 0111` is x⁶ + x⁴ + x² + x + 1. **Addition** adds coefficients
modulo 2, which is XOR. **Multiplication** multiplies the polynomials and takes the remainder modulo the **irreducible
polynomial** x⁸ + x⁴ + x³ + x + 1 (`0x11B`), which cannot be factored and plays the role a prime plays for GF(p). The
result is the field **GF(2⁸)**.

Multiplying by x is a shift left by one bit. If bit 7 was set, the result has an x⁸ term, and x⁸ ≡ x⁴ + x³ + x + 1, so
XOR `0x1B` (the low eight bits of `0x11B`). FIPS 197 calls this **xtime**; BytesCrypto's `AES.double` computes it
without a branch, the top bit turned into a mask:

```swift
// AES.double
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
affine map over GF(2): b ⊕ rotl(b, 1) ⊕ rotl(b, 2) ⊕ rotl(b, 3) ⊕ rotl(b, 4) ⊕ `0x63` (FIPS 197 §5.1.1). The nonzero
bytes form a multiplicative group of order 255, so b²⁵⁵ = 1 and b²⁵⁴ = b⁻¹, which is also 0 for b = 0. `AES.substitute`
computes x²⁵⁴ on sixteen bytes at once with eleven field multiplications, then the affine map:

```swift
// AES.substitute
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
byte. `AES.mixColumns` writes exactly that, with the column neighbors as lane rotations r1, r2, r3:

```swift
// AES.mixColumns (the rotations r1, r2, r3 built above it)
let sum = s ^ r1
return doubled(sum) ^ r1 ^ r2 ^ r3
```

**Why not a table.** The fast textbook AES looks up S(b), or whole rounds, in tables indexed by bytes of the state.
Those bytes depend on the key, and which cache lines a table lookup touches is visible to an attacker who shares the
CPU's cache or times the cipher: Bernstein recovered AES keys from a server's timing this way ("Cache-timing attacks on
AES", 2005, [PDF](https://cr.yp.to/antiforgery/cachetiming-20050414.pdf)). BytesCrypto has no AES tables. On Apple
silicon the `aese` instruction does SubBytes in hardware ([§8.2](#82-aes-aese-aesmc-and-why-twelve-blocks)). The
portable builds' cipher is **bitsliced** ([§8.7](#87-what-the-portable-builds-do-instead)), and the arithmetic S-box
above runs only in the portable builds' key schedule (`subWord`; with the instructions it is an `aese`,
[§3.3](#33-aes-round-by-round-fips-197s-example)) and in `encryptPortably`, a `package` reference the tests compare
against. [§9.2](#92-techniques) generalizes the rule.
<!-- src: Bytes/Sources/BytesCrypto/AES.swift header ("Elsewhere, and in Portable builds, the cipher is bitsliced (AESBitsliced …) … The arithmetic S-box below … runs only in the portable builds' key schedule and in encryptPortably, the tests' second reference; with the instructions the key schedule's SubWord is an `aese`"), subWord, encryptPortably (package) -->

### 3.3 AES round by round: FIPS 197's example

**Key expansion** (FIPS 197 §5.2) turns the key into 4·(rounds + 1) 32-bit words W[i], four per round key. The first Nk
words (4, 6, or 8) are the key itself. Each later word is W[i − Nk] ⊕ temp, where temp is W[i − 1], except at every
Nk-th word, where temp is W[i − 1] rotated by one byte (**RotWord**), each byte through the S-box (**SubWord**), and
XORed with a round constant **Rcon** in its first byte (1, 2, 4, 8, …, doubled in GF(2⁸) each time). AES-256 also
applies SubWord at i mod 8 = 4. For a 192-bit key, and for every key in the portable builds, `AES.init(key:)` follows
the standard line for line, the words little-endian in memory order:

```swift
// AES.init(key:)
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

(With byte 0 in the low bits, FIPS 197's left rotation of the word's bytes is `rotatedRight(by: 8)`.) ARM has no
instruction for key expansion. But `aese` can do its SubWord: put the word in all four columns of a register, and run
`aese` with a round key of zeros. That is SubBytes on every byte, and ShiftRows, which moves bytes between columns that
are all the same and so changes nothing. It is about ten instructions a word, against about 600 for the arithmetic S-box
of §3.2, which the portable builds use.
<!-- src: Bytes/Sources/BytesCrypto/AES.swift subWord doc comment ("About ten instructions a word; the arithmetic S-box below took about 600") -->

**A round key at a time.** Word after word, the loop is a chain: each word waits for the one before it, and goes through
memory. For keys of 128 and 256 bits BytesCrypto makes all four words of a round key at once. Write the last round key
as the words a, b, c, d, and t for the last one after RotWord, SubWord, and the constant. Then the next key of AES-128
is

```text
a ⊕ t     a ⊕ b ⊕ t     a ⊕ b ⊕ c ⊕ t     a ⊕ b ⊕ c ⊕ d ⊕ t
```

Each word is t and the XOR of all the words up to its own place: a running sum. A running sum over four places takes two
steps, whatever is summed. Add to each word its left neighbor, and then to each the one two places to the left:

```swift
// AES.nextRoundKey, abridged: `word` is the last word, rotated where the standard says so, in all four columns
let sums = key ^ bytes_ext12(.zero, key)                                                      // a, a⊕b, b⊕c, c⊕d
return sums ^ bytes_ext8(.zero, sums) ^ bytes_aese(word, .zero) ^ constant
```

`bytes_ext12` and `bytes_ext8` are one `ext` each, which moves the register's words up by one and by two places and lets
zeros in below. AES-256 does the same with the round key before the last in place of a, b, c, d, because its key is two
round keys long.
<!-- src: Bytes/Sources/BytesCrypto/AES.swift expand128, expand256, nextRoundKey (without `whole`, the empty asm statements that keep LLVM from taking the shuffles apart), lastWordRotated -->

<!-- viz: cf-key-expansion -->
Round key 1 of FIPS 197's Appendix A.1 from round key 0, a row for each register (hex, a word in each column):

| register | word 0 | word 1 | word 2 | word 3 | made by |
|---|---|---|---|---|---|
| round key 0 | `2b7e1516` | `28aed2a6` | `abf71588` | `09cf4f3c` | |
| RotWord | `cf4f3c09` | `cf4f3c09` | `cf4f3c09` | `cf4f3c09` | `tbl` |
| SubWord | `8a84eb01` | `8a84eb01` | `8a84eb01` | `8a84eb01` | `aese` |
| moved by one word | `00000000` | `2b7e1516` | `28aed2a6` | `abf71588` | `ext` |
| XORed with round key 0 | `2b7e1516` | `03d0c7b0` | `8359c72e` | `a2385ab4` | `eor` |
| that, moved by two words | `00000000` | `00000000` | `2b7e1516` | `03d0c7b0` | `ext` |
| XORed: the running sums | `2b7e1516` | `03d0c7b0` | `a827d238` | `a1e89d04` | `eor` |
| constant | `01000000` | `01000000` | `01000000` | `01000000` | |
| round key 1 | `a0fafe17` | `88542cb1` | `23a33939` | `2a6c7605` | `eor` |

The last row is the standard's. <!-- web -->(The figure makes any of the ten round keys, from a key you type.)<!-- /web -->
<!-- /viz -->
<!-- src: FIPS 197 (2001) Appendix A.1 (w4…w7 = a0fafe17 88542cb1 23a33939 2a6c7605); the rows computed by the figure's own model -->

An AES-128 key takes 74 cycles this way, and an AES-256 key 98. Word by word they took 276 and 930. It matters for short
messages: to encrypt 1 KB under AES-128 takes 236 cycles.
<!-- src: CryptoComparison/RESULTS.md "2026-12-31: AES key schedules in vector registers" (276 → 74, 930 → 98 cycles a key); "2026-12-31, evening: every row on the final code", raw row AES-128-CTR 1 KB: 236,031 cycles a thousand (M3 Ultra) -->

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

<!-- web -->Click a byte in the figure to see where it came from: one byte for SubBytes, another position for ShiftRows, a whole
column for MixColumns.<!-- /web --><!-- book: Each output byte comes from one byte for SubBytes, another position for ShiftRows, and a whole column for MixColumns. --> After two rounds, every byte of the state depends on every byte of the input.

**ARM's formulation.** The ARMv8 instructions group the steps differently. `aese` XORs a round key **first**, then does
SubBytes and ShiftRows; `aesmc` is MixColumns. So `aese` with round key r − 1 followed by `aesmc` is FIPS 197's
AddRoundKey of round r − 1 followed by round r's first three steps, and the cipher is nine such pairs (for AES-128), one
more `aese` for round 10 (which has no MixColumns), and a final XOR with round key 10. `AES.encrypt` is that sentence in
code. The source writes the rounds out with each round key read at a constant index; as a loop it is:

```swift
// The hardware path of AES.encrypt, written as a loop
var state = block
for round in 0..<(rounds &- 1) {
    state = aesRound(state, roundKeys[round])   // aese then aesmc
}
return bytes_aese(state, roundKeys[rounds &- 1]) ^ roundKeys[rounds]
```

<!-- web -->The figure's second tab steps through the same encryption<!-- /web --><!-- book: The figure also gives the same encryption --> in this order; the state after `aese` with round key 0 is the
state after round 1's ShiftRows above. [§8.2](#82-aes-aese-aesmc-and-why-twelve-blocks) covers the instructions'
latency, their fusion, and why twelve blocks are kept in flight.
<!-- src: Bytes/Sources/CBytesCrypto/include/CBytesCrypto.h bytes_aese (vaeseq_u8), bytes_aesmc (vaesmcq_u8); AES.swift `aesRound` (`bytes_aesmc(bytes_aese(…))`) and AES.encrypt (`encryptOne`, through `encryptBlocks`, whose rounds are written out); probes/cf-a/check-model.mjs "aese(in, k0) = FIPS round 1 after ShiftRows" and "ARM order … gives App. B" -->

Our known-answer test for AES is FIPS 197 Appendix C, one key of each size.
<!-- src: Bytes/Tests/BytesCryptoTests/PrimitiveTests.swift -->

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

The difference shows only at a wrap. CommonCrypto's documentation does not say what its counter does there, so we
checked from an IV at 2⁶⁴ − 1: a 128-bit counter would have carried. Near each wrap:

<!-- viz: cf-ctr-layouts -->
| Layout | Counter block k | k + 1 | k + 2 |
|---|---|---|---|
| `bigEndian32` (nonce `cafebabefacedbaddecaf888`) | `cafebabefacedbaddecaf888fffffffe` | `…f888ffffffff` | `…f88800000000` |
| `bigEndian64` (first half `a0a1a2a3a4a5a6a7`) | `a0a1a2a3a4a5a6a7fffffffffffffffe` | `…a6a7ffffffffffffffff` | `…a6a70000000000000000` |
| `littleEndian128` (value 2⁶⁴ − 2) | `feffffffffffffff0000000000000000` | `ffffffffffffffff0000000000000000` | `00000000000000000100000000000000` |

Each block's keystream is AES of that block; the ciphertext is the data XORed with it. <!-- web -->The figure does this for up to
six blocks, from a counter you type, with a row for the counter block, its keystream, the text, and the ciphertext. The bytes of
the counter that changed are outlined.<!-- /web --><!-- book: One block at a time, the counter block goes into AES under the key, and the keystream that comes out is XORed with sixteen bytes of text. --> The counter then advances in the layout's way.
<!-- /viz -->
<!-- src: probes/cf-a/check-model.mjs "near the wrap" lines (node; the model's nextCounter mirrors AES.Counter.next() and its CTR matches SP 800-38A F.5.1's first two blocks); the nonce is GCM test case 3's -->

`Counter.next()` returns the current block and advances it in the layout's way:

```swift
// AES.Counter.next()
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
its own core ([Fast, Safe Cryptography in Swift,
§6.2](CRYPTO-OPTIMIZATION.md#62-counter-mode-advance-by-the-chunks-start)). Inside one block the ten rounds are a
dependency chain; across blocks there is none, which is what lets the hardware path keep twelve blocks in flight
([§8.2](#82-aes-aese-aesmc-and-why-twelve-blocks), [Fast, Safe Cryptography in Swift,
§3.1](CRYPTO-OPTIMIZATION.md#31-aes-counter-mode-twelve-chains-in-flight)).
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

BytesCrypto ships two AEADs, the two that TLS 1.3 defines: AES-GCM and ChaCha20-Poly1305. Each pairs a stream cipher
with a MAC of one particular kind: a polynomial evaluated at a secret point. This section builds the idea
([§4.1](#41-authenticating-with-a-polynomial-universal-hashing)), then GCM's side: the field GF(2¹²⁸) and GHASH
([§4.2](#42-gf2-and-ghash)), and AES-GCM assembled ([§4.3](#43-aes-gcm-assembled)). ChaCha20, Poly1305, and their
combination follow from [§4.4](#44-chacha20-add-rotate-xor) on, and [§4.7](#47-the-aead-interface-as-a-contract) states
the interface both share.

### 4.1 Authenticating with a polynomial: universal hashing

In small numbers first. Sender and receiver share a secret H, a number modulo 97; say it is 30. A message is two
numbers, 5 and 20, and the sender computes 5 · H² + 20 · H = 4500 + 600 = 5100 ≡ 56 (mod 97). Somebody in between
changes the message to 6 and 10, and would like it to give the same value. For that, H² − 10 · H = H · (H − 10) has to
be 0, which is true only if H is 0 or 10: two of 97 possible secrets. Longer messages give polynomials of higher degree,
with more roots, but never more than their degree. In a field of 2¹²⁸ elements that leaves a forger next to nothing.

In general: split the data to authenticate into blocks X₁, X₂, …, Xₙ, each read as an element of a finite field, and
evaluate the polynomial with those coefficients at a secret point H of the same field:

```text
tag part = X₁·Hⁿ + X₂·Hⁿ⁻¹ + … + Xₙ·H
```

By **Horner's rule** that is one multiplication per block, Y ← (Y + Xᵢ)·H, starting from Y = 0. Such a keyed function is
a **universal hash**: for any two different messages, few keys make them collide. The argument is the one above. If a
forger finds a message X′ ≠ X with the same value, then H is a root of the difference of the two polynomials, a nonzero
polynomial of degree at most ℓ (the longer message's block count). A nonzero polynomial of degree ℓ over a field has at
most ℓ roots, so for a random H the forgery works with probability at most ℓ divided by the field's size: ℓ/2¹²⁸ for
GHASH's field. Poly1305's guarantee is weaker per tag bit: its key r is restricted ("clamped") to 2¹⁰⁶ values, and [RFC
8439 §4](https://www.rfc-editor.org/rfc/rfc8439#section-4) states that forged messages are rejected with probability 1 −
(n/2¹⁰²) for a 16n-byte message, even after 2⁶⁴ legitimate messages: a forgery succeeds with probability at most n/2¹⁰².
Both are far below any practical forgery rate.

The polynomial alone is linear in its key, so it must not be sent bare: the value is hidden by adding a one-time
pseudorandom mask, and the rules about what may be reused differ between the two AEADs. **GCM's H is reused across all
messages** under a key: H = AES(K, 0¹²⁸) is computed once, and what is fresh per message is the mask AES(K, J₀), from
the nonce ([§4.3](#43-aes-gcm-assembled)). That is why a repeated GCM nonce reveals H: two tags with the same mask,
XORed, cancel the mask and leave a polynomial equation in H with known coefficients, whose roots an attacker can find.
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
reads a block as one 128-bit integer, byte 0 most significant, so **the coefficient of xⁱ is bit 127 − i** of the
integer (`FieldElement`). In this order, the polynomial 1 is the block `80 00 … 00`, and multiplying by x moves bits
toward the integer's low end.
<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift FieldElement doc comment ("a block's bytes read big-endian (byte 0 most significant), so the coefficient of xⁱ is bit 127 − i") -->

**The definition.** SP 800-38D §6.3 (its algorithm 1) multiplies bit by bit: for each of X's 128 bits, most significant
first, XOR V into the result if the bit is set, then multiply V by x, which in this order is a shift right with the
reduction folded in as an XOR of `0xE1` into the top byte when a bit falls off. BytesCrypto keeps that form as
`FieldElement.multiplyPortably`, written with masks, as the tests' reference; neither build uses it for data
(the portable builds multiply by integer products, [§8.7](#87-what-the-portable-builds-do-instead)).

```swift
// FieldElement.multiplyPortably's loop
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
place of addition: a **carry-less multiplication**, which ARM's `pmull` does for 64 × 64 bits in one instruction ([Swift
to Silicon, §2.9](FOUNDATIONS.md#29-carry-less-multiply-crc-aes-and-sha-instructions) shows it on four bits). A 128 ×
128-bit product from 64-bit halves x = x₁·2⁶⁴ ⊕ x₀ and h = h₁·2⁶⁴ ⊕ h₀ would take four products: x₀h₀, x₁h₁, and the
cross terms x₀h₁ ⊕ x₁h₀. **Karatsuba**'s trick gets the cross terms from one product, because over GF(2) addition and
subtraction are both XOR:

```text
(x₀ ⊕ x₁)(h₀ ⊕ h₁) = x₀h₀ ⊕ x₀h₁ ⊕ x₁h₀ ⊕ x₁h₁
x₀h₁ ⊕ x₁h₀       = (x₀ ⊕ x₁)(h₀ ⊕ h₁) ⊕ x₀h₀ ⊕ x₁h₁
```

BoringSSL's assembly multiplies that way. BytesCrypto's `HashSums` makes all **four** products, `pmull` and `pmull2` of
the block with a power of H and again with that power's halves swapped. On Apple's cores a `pmull` and an `eor` right
after it into the same register run as one operation, so a product and its sum cost no more than the product, and
Karatsuba saves a product only to spend more on XORs ([Fast, Safe Cryptography in Swift,
§3.2.2](CRYPTO-OPTIMIZATION.md#322-ghash-by-pmull-four-products-eight-blocks-one-reduction)). The portable builds, whose
products are integer multiplications, use Karatsuba.
<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift HashSums.add, FieldElement.multiplyByIntegerProducts -->

**The shift by one.** Each operand's integer holds its polynomial reflected in 128 bits: coefficient i at bit 127 − i.
In the integer product, bit k collects the products of bits j and k − j, which are the coefficients of x^(127 − j) and
x^(127 − k + j): their product is a term of x^(254 − k). A 256-bit value reflected the same way would hold x^(254 − k)
at bit 255 − (254 − k) = k + 1. So the carry-less product of two reflected elements is the reflected product shifted
right by one, and has to be shifted back left by one. BytesCrypto does that once for each key: its powers of H are
stored already multiplied by x (`AESGCM.shiftedPower`), so no product needs it.

**The reduction.** After the shift, the low 128 bits L of the 256-bit value hold the coefficients of x²⁵⁵ … x¹²⁸, the
part above the field, and the high 128 bits G hold x¹²⁷ … x⁰. The identity x¹²⁸ ≡ x⁷ + x² + x + 1 folds a term x^(128 +
k) down to x^(k + 7) + x^(k + 2) + x^(k + 1) + x^k. In the reflected order, raising a degree moves a bit toward the
integer's low end, so folding all of L is L ⊕ (L ≫ 1) ⊕ (L ≫ 2) ⊕ (L ≫ 7) moved into G's position, and the bits that
those right shifts push off L's low end land back in L's range and need a second, much smaller fold. Shifts and XORs do
this in the portable builds. The hardware path, `HashSums.fold` and `folded`, does each fold as one more carry-less
product by the constant c = `0xC2` ≪ 56 = 2⁶³ + 2⁶² + 2⁵⁷: for a 64-bit limb l, the 128-bit product l·c has low half (l
≪ 63) ⊕ (l ≪ 62) ⊕ (l ≪ 57) and high half (l ≫ 1) ⊕ (l ≫ 2) ⊕ (l ≫ 7), the two pieces the scalar form computes with six
shifts. Folding twice, swapping the halves between:

```swift
// AESGCM.HashSums.fold() and folded(), abridged. The sums are low, high, and the two middle products'.
let folded = bytes_eor_into(bytes_pmull_low(low, SIMD2(0xC200_0000_0000_0000, 0)), middle)
middle = bytes_in_register(xor3(folded, otherMiddle, ext8(low, low)))
let sum = bytes_eor_into(bytes_pmull_low(middle, SIMD2(0xC200_0000_0000_0000, 0)), high)
return ext8(sum, sum) ^ middle
```

`xor3` is one `eor3` where the CPU has it, `ext8` one `ext`, and `bytes_eor_into` one `eor` into its first operand's
register. Every hardware GHASH path ends with it: `multiply`, `absorbAggregated`, and the stitched loops `sealBatches`
and `openBatches`. The tests compare it with SP 800-38D's bit-serial product. The method is Gueron and Kounavis's
reflected reduction; [§8.3](#83-pmull-and-ghash) has the instructions' costs and [Fast, Safe Cryptography in Swift,
§3.2](CRYPTO-OPTIMIZATION.md#32-aes-gcm-stitching-aggregated-ghash-and-the-short-path) the loops that use them.
<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift header ("Gueron and Kounavis's reflected method, its folds two more `pmull`s by 0xC2…"), HashSums.fold, HashSums.folded -->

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

(Shown by Karatsuba, with the shift by one after the product; the code's four products and shifted powers give the same
X₁, as does the bit-serial algorithm.) With the lengths block (0 bits of AAD, 128 bits of ciphertext): GHASH = (X₁ ⊕
`00…0080`)·H = `f38cbb1ad69223dcc3457ae5b6b0f885`, as the specification prints.
<!-- /viz -->
<!-- src: McGrew and Viega, GCM specification (2005 revision), Appendix B, test case 2 (H, C, X1 = 5e2ec746917062882c85b0685353deb7, GHASH = f38cbb1ad69223dcc3457ae5b6b0f885); every stage from probes/cf-a/ghash-stages.mjs (node), the figure's own model; Bytes/Tests/BytesCryptoTests/AESGCMTests.swift specificationVectors checks test case 2's C and T -->

**Aggregated GHASH.** Horner's form is a chain: block i's multiplication cannot start until block i − 1's product is
reduced. Unrolled, the result after n blocks is

```text
Yₙ = (Y₀ ⊕ X₁)·Hⁿ ⊕ X₂·Hⁿ⁻¹ ⊕ … ⊕ Xₙ·H
```

and reduction is linear (the reduction of a sum is the sum of the reductions), so the n products can be computed
independently against a table of powers of H, XORed together unreduced (256 bits each), and reduced once. The hardware
path does this eight blocks at a time in `sealBatches`, `openBatches`, and `absorbBatches`, and for up to nine blocks in
`absorbAggregated`, against the powers H¹ … H⁹ made when the key is set up (`crossPowers` and `directPowers`; nine,
because a short message's last eight blocks and the lengths block are hashed together). The
chain shrinks from eight multiply-and-reduce steps to one product, a tree of XORs, and one reduction; the pipes see 32
independent `pmull`s and two dependent ones where they saw a chain.
<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift AESGCM.crossPowers doc comment, absorbAggregated; the pmull counts are arithmetic on four per product and two per reduction -->

<!-- viz: cf-ghash-aggregate -->
| n | serial (Horner) | aggregated |
|---|---|---|
| 1 | 1 product, 1 reduction | 1 product, 1 reduction |
| 2 | 2 products and 2 reductions, each waiting for the last | 2 independent products, 1 reduction |
| 4 | 4 products and 4 reductions in a chain | 4 independent products, 1 reduction |
| 8 | 8 products and 8 reductions in a chain: 48 `pmull`s, three of them per step one after another | 8 independent products (32 `pmull`s), 1 reduction (2 more) |

Both give the same Yₙ<!-- web --> (the figure checks it on random blocks)<!-- /web -->; aggregation needs the powers H¹ … Hⁿ. <!-- web -->The figure animates
both as a data flow.<!-- /web --> Serial: the blocks wait while one running Y passes through n multiply-and-reduce steps, one after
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
   of the two lengths in bits, len(A) as 64 bits then len(C) as 64 bits (`finishTag`; `absorbTail` on the hardware
   path).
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
`ab6e47d42cec13bdf53a67b21257bddf`, the specification's T and the value our tests check.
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
// AESGCM.open (the hardware path)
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

In every case a forged message leaves `open` throwing `BytesError.mismatch` with the buffer as it was given.

TLS records use an internal form that opens from one buffer into another, so there the ciphertext is never written and
needs no restoring. From 128 bytes up, what was decrypted into the second buffer is overwritten with zeros if the tag
fails. A shorter message is copied into it and opened there in place, checked before it is decrypted, so a forgery
leaves only its ciphertext. Neither leaves any plaintext.
<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift open(copying:to:nonce:authenticating:tag:), doc comment and the under-128 branch -->

The rule for callers: don't read the buffer from another thread while `open` runs.
[§4.7](#47-the-aead-interface-as-a-contract) states the rest of the interface, including ChaCha20-Poly1305's threshold,
and [Fast, Safe Cryptography in Swift, §2.1](CRYPTO-OPTIMIZATION.md#21-aeads-aesgcm-and-chacha20poly1305) the same
contract for the multi-core `lanes:` forms.
<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift AESGCM doc comment ("Messages of 128 bytes or more are hashed and decrypted in one pass, so during the call the buffer may hold a forged message's decryption, which is encrypted back before open throws; don't read the buffer from elsewhere while open runs (shorter messages are checked before anything is decrypted)"); open: `message.byteCount < 128 ? 0 : … openBatches`, the restore, and the #else (portable) branch: absorb, finishTag, constantTimeEquals, then counterMode -->

### 4.4 ChaCha20: add, rotate, XOR

A cipher needs at least one step that no system of linear equations describes, or solving equations would break it. AES
builds that nonlinearity from a field inversion (the S-box of
[§3.2](#32-gf2-another-field-behind-subbytes-and-mixcolumns)), and fast software AES either indexes a table by secret
bytes or needs dedicated instructions. ChaCha20 (RFC 8439,
<https://www.rfc-editor.org/rfc/rfc8439>, §2.1–2.4) takes the other road: its only operations are 32-bit **a**ddition
modulo 2³², **r**otation by a constant, and e**X**clusive or. A cipher built from these three is called **ARX**.
Addition is nonlinear when bits are viewed as elements of GF(2), because of its carries; XOR is nonlinear when words are
viewed as integers mod 2³²; rotation moves bits between positions, so the carries' effects keep spreading. Alternating
the three leaves no algebraic structure an attacker can work in. None of the three looks anything up in memory and none
branches, so the cipher has no table indexed by the key or the data and no data-dependent branch. BytesCrypto's
implementation (the internal `ChaCha20` type) is that and nothing more; §9 says what "constant time" can and cannot
promise beyond it.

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

Here += is addition mod 2³² and <<<= is a left rotation. BytesCrypto's scalar form, `ChaCha20.quarterRounds`, runs four
quarter rounds at once, step by step. Written for one, as in the RFC, it is:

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

**Rounds.** A **column round** applies the quarter round to each column of the matrix: words (0, 4, 8, 12), (1, 5, 9,
13), (2, 6, 10, 14), (3, 7, 11, 15). A **diagonal round** applies it to the diagonals: (0, 5, 10, 15), (1, 6, 11, 12),
(2, 7, 8, 13), (3, 4, 9, 14). A **double round** is one of each, and ChaCha20 runs ten double rounds, 20 rounds in all
(`for _ in 0..<10` in `keyBlock`, two `quarterRounds` calls inside, a column round and a diagonal round). Then it adds
the input state to the result, word by word. Without that final addition the rounds could be run backwards from the
output to the key, since every step is invertible; with it, the output is the sum of an unknown input and a permutation
of that input. The 64 bytes of the 16 words, each written little-endian, are one block of **keystream**. RFC 8439 §2.3.2
runs this on the key `00 01 … 1f`, nonce `00 00 00 09 00 00 00 4a 00 00 00 00`, and counter 1; its state after the
addition starts `e4e7f110 15593bd1 1fdd0f50 c47120a3`, and the figure reproduces all 16 words.

**Encryption.** ChaCha20 is a stream cipher in the shape of counter mode
([§3.4](#34-counter-mode-and-its-three-layouts)): the block counter counts blocks of 64 bytes, the keystream is
block(counter) ‖ block(counter + 1) ‖ …, and ciphertext = plaintext ⊕ keystream (RFC 8439 §2.4). Encryption and
decryption are the same operation. The nonce must not repeat under one key, for the reason §1.2 gives for any stream
cipher: two messages under one keystream XOR to the XOR of their plaintexts.

In the AEAD, **block 0 makes Poly1305's one-time key**: the first 32 bytes of the keystream block with counter 0 become
(r, s) (§4.5), and the message is encrypted from counter 1 (RFC 8439 §2.6 and §2.8). Since blocks are made several at a
time anyway, block 0 costs a short message almost nothing. On Apple silicon `ChaCha20Poly1305.seal` makes it in one pass
with the first 192 or 256 bytes of keystream, and what is left of the message goes through a loop that encrypts it and
runs Poly1305 over the ciphertext at once (`sealPairs`).
<!-- src: Bytes/Sources/BytesCrypto/ChaCha20Pairs.swift sealPairs and its doc comment (firstPass, pairs) -->

**The dependency structure**, which decides how fast this runs (the hardware view is
[§8.5](#85-neon-for-arx-chacha20-across-lanes)):

- Inside a quarter round, the twelve steps form one chain: every step reads the word the step before wrote.
- Inside a column round, the four quarter rounds touch disjoint words, so they are four independent chains; the
  diagonal round reshuffles which words meet. One block therefore offers four chains of twelve steps per round.
- Across blocks, everything is independent: block 7 never waits for block 6. The only difference between two blocks'
  inputs is word 12, the counter.

So the fast form runs many blocks at once, **one block per SIMD lane**: register w holds word w of every block, and the
step `x0 &+= x4` is one vector addition for all of them. Where the CPU has the SHA-3 instructions, `seal` and `open` use
a variant of this layout with each word twice in a lane, two blocks to a register, so that one instruction can XOR and
rotate ([§8.5](#85-neon-for-arx-chacha20-across-lanes)). The other builds' `ChaCha20.xor` runs **eight blocks** (512
bytes) at a time with each word in a `SIMD8<UInt32>` (two 128-bit registers, so the 16 words fill all 32 vector
registers), then **four blocks** (256 bytes) with `SIMD4<UInt32>`, then the rest with one four-block pass. The counter
row is the only row that differs across lanes: `SIMD8(repeating: blockCounter) &+ SIMD8(0, 1, …, 7)`. After the rounds,
lane b of the 16 registers is block b's keystream, spread across registers; `xorTransposed` transposes each group of
four registers (a 4×4 transpose of 32-bit lanes) so that block b's words 0–3 form one vector, XORed into the message at
offset 64b.
<!-- src: Bytes/Sources/BytesCrypto/ChaCha20Poly1305.swift type documentation, seal (hasXAR) and xor; ChaCha20Pairs.swift header -->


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

**Why 2¹³⁰ − 5.** The modulus is a prime just below a power of two, so reduction is cheap. The same with 13 = 2⁴ − 3: 16
≡ 3 (mod 13), so 100 = 6 · 16 + 4 ≡ 6 · 3 + 4 = 22 = 1 · 16 + 6 ≡ 3 + 6 = 9, by shifts and small multiplications and
without dividing by 13. Here 2¹³⁰ ≡ 5 (mod p), so a number written as hi·2¹³⁰ + lo is congruent to lo + 5·hi. The
product of h + block (about 131 bits) and the clamped r (below 2¹²⁴) is below 2²⁵⁶, and one fold brings it back to about
131 bits with one multiplication by 5, which is a shift and an add.

**Worked example: RFC 8439 §2.5.2.** Key
`85:d6:be:78:57:55:6d:33:7f:44:52:fe:42:d5:06:a8:01:03:80:8a:fb:0d:b2:fd:4a:bf:f6:af:41:49:f5:1b`, message
"Cryptographic Forum Research Group" (34 bytes: two full blocks and a two-byte block). The RFC's numbers, which the
figure recomputes:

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

That is four 64 × 64 → 128-bit products and two 64-bit ones for each block. The fold of `top` is the last trick:
top·2¹²⁸ = (top >> 2)·2¹³⁰ + (top & 3)·2¹²⁸ ≡ 5·(top >> 2) + (top & 3)·2¹²⁸, and 5·(top >> 2) is computed as (top >> 2) +
(top & ~3) with no multiplication (`Poly1305.absorb`):

```swift
let d0 = UInt128(a0) &* UInt128(r0) &+ UInt128(b1) &* UInt128(s1)
let d1 = UInt128(a0) &* UInt128(r1) &+ UInt128(b1) &* UInt128(r0) &+ UInt128(h2 &* s1) &+ (d0 &>> 64)
let top = h2 &* r0 &+ UInt64(truncatingIfNeeded: d1 &>> 64)
// Partial reduction: top × 2^128 = (top >> 2) × 2^130 + (top & 3) × 2^128, and 2^130 ≡ 5.
let fold = (top &>> 2) &+ (top & ~3)
```

The result is only **partly reduced**: h stays below about 2¹³⁰ plus a little, congruent to the true h mod p but not
always equal to it. Full reduction waits for the tag. `tag()` computes g = h + 5; if g reaches 2¹³⁰ (bit 130 set), then
h ≥ p and h − p is g's low bits; a mask built from that bit selects g or h without a branch, and s is added mod 2¹²⁸.

Other radixes trade products for headroom. Radix 2⁴⁴ (three limbs, poly1305-donna-64) takes nine 128-bit products a
block. Radix 2²⁶ (five limbs, poly1305-donna-32) takes 25 products of 32-bit limbs into 64-bit sums, and it needs no
clamping of the second factor: BytesCrypto uses it in `Poly1305.multiply` to combine lanes by powers of r, which are not
clamped ([Fast, Safe Cryptography in Swift, §6.4](CRYPTO-OPTIMIZATION.md#64-combining-poly1305-h--hrᴸ--g-mod-2--5)).

Every block's step depends on the h of the step before: Poly1305 is **one chain**, with a multiply latency in each link.
BytesCrypto keeps it scalar, in general-purpose registers, where it runs beside ChaCha20's vector work
([Fast, Safe Cryptography in Swift, §3.4](CRYPTO-OPTIMIZATION.md#34-poly1305-limbs-and-stitching-with-chacha20)).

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
ChaCha20-Poly1305 vectors, all of which our tests run.
<!-- src: TestData/wycheproof/chacha20_poly1305_test.json, tcId 1, comment "RFC 7539"; Bytes/Tests/BytesCryptoTests/WycheproofTests.swift, `chaCha20Poly1305` -->

**Limits.** The block counter is 32 bits and block 0 is the key, so one message is at most 2³² − 1 blocks of 64 bytes
(`ChaCha20Poly1305.maximumMessageByteCount`: `UInt32.max × 64`, 274,877,906,880 bytes, about 256 GiB).
<!-- src: arithmetic, (2³² − 1) × 64, on `ChaCha20Poly1305.maximumMessageByteCount` and RFC 8439 §2.8 -->
Past that the counter would wrap to 0 and reuse the key block as keystream. The nonce rule is absolute: a (key, nonce)
pair encrypts one message, because a repeat gives the same keystream (§1.2) and the same (r, s) (§4.5).

**Open.** `ChaCha20Poly1305.open` has several paths, all with one outcome: a message whose tag does not match is left as
it was, and `open` throws `BytesError.mismatch`. Where the CPU has the SHA-3 instructions (`openPairs`):

- A short message, up to what the first pass's keystream covers (192 or 256 bytes), is checked and then decrypted.
- Up to 256 bytes more, the tag is checked first as well, and the message is decrypted after.
- Longer messages are decrypted while Poly1305 reads the ciphertext in the same loop (**stitching**: [Fast, Safe
  Cryptography in Swift, §3.4](CRYPTO-OPTIMIZATION.md#34-poly1305-limbs-and-stitching-with-chacha20)). If the tag then
  fails, `open` XORs the same keystream in again, which restores the ciphertext. Another thread reading the buffer
  during the call could see plaintext, which the doc comment warns about.

The other builds follow the same rule with their own thresholds: checked before decrypting up to 511 bytes, stitched
from 512 bytes on.
<!-- src: Bytes/Sources/BytesCrypto/ChaCha20Pairs.swift firstPass, openPairs; ChaCha20Poly1305.swift open (the paths for builds without xar) -->


**The two AEADs side by side.** Both meet the same interface (§4.7); they differ in everything under it.

| | AES-GCM (§4.1–4.3) | ChaCha20-Poly1305 |
|---|---|---|
| Key | 16, 24, or 32 bytes, expanded into round keys | 32 bytes, used as eight state words, no expansion |
| Keystream | AES in counter mode, 32-bit counter from J₀ + 1 | ChaCha20, 32-bit block counter from 1 |
| MAC field | GF(2¹²⁸), H = E(K, 0¹²⁸), fixed for the key | integers mod 2¹³⁰ − 5, (r, s) fresh per (key, nonce) |
| MAC work per 16 bytes | four carry-less multiplies (three with Karatsuba, in the portable builds' integer form), and a reduction per eight blocks in the hardware build (§4.2) | four 128-bit and two 64-bit integer products |
| Instructions BytesCrypto uses | `aese`, `aesmc`, `pmull` (§8.2–8.3) | vector add, XOR, and rotate (`xar`); scalar `mul`, `umulh` |
| Without crypto instructions | bitsliced AES, GHASH by integer products (§8.7) | the same, with rotations by shifts |
| Blocks in flight (long messages) | twelve (CTR), eight (GCM, stitched with GHASH) | four or eight a pass, stitched with one Poly1305 chain |
| Nonce | 12 bytes | 12 bytes |
| Longest message | 2³⁶ − 32 bytes (`AESGCM.maximumMessageByteCount`) | (2³² − 1) × 64 bytes |
| A repeated nonce reveals | the XOR of the plaintexts, and H (forgeries for every message under the key) | the XOR of the plaintexts, and that nonce's (r, s) |
| Tag | 16 bytes | 16 bytes |

The side-channel posture follows from the operations. AES in software needs care (a table S-box leaks through the cache;
BytesCrypto's answers are the hardware instructions or bitslicing), while ChaCha20 and Poly1305 use only additions,
XORs, rotations, and multiplications by any build. On a CPU without AES instructions, ChaCha20-Poly1305 is the fast and
safe choice; on Apple silicon both have fast paths, in [Fast, Safe Cryptography in Swift,
§3.2](CRYPTO-OPTIMIZATION.md#32-aes-gcm-stitching-aggregated-ghash-and-the-short-path) for AES-GCM and [Fast, Safe
Cryptography in Swift, §3.3](CRYPTO-OPTIMIZATION.md#33-chacha20-eight-blocks-across-lanes-and-the-three-short-paths)–3.4
for ChaCha20-Poly1305.

### 4.7 The AEAD interface as a contract

`AESGCM` and `ChaCha20Poly1305` keep one contract, written down as the `package protocol AEAD`
through which the TLS record layer, HPKE, and the tests treat them alike:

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
[Fast, Safe Cryptography in Swift, §2.1](CRYPTO-OPTIMIZATION.md#21-aeads-aesgcm-and-chacha20poly1305) shows the calls.

## 5. Hashes, MACs, and key derivation

A hash function maps any message to a short digest that nobody can steer ([§1.3](#13-integrity-hashes-macs-aead) says
what that promises). The problem is that messages have any length, and a function one can write down and study has
inputs of one size. This section shows how a small function of that kind, applied over and over, makes the SHA-2 family,
goes through SHA-256's round in full with FIPS 180-2's worked example, and then builds on it what BytesCrypto makes of
hashes: HMAC, HKDF, PBKDF2, and scrypt. SHA-3, which is built another way, closes the section
([§5.7](#57-sha-3-and-the-sponge)). The standards are FIPS 202, FIPS 180-4 (<https://doi.org/10.6028/NIST.FIPS.180-4>),
RFC 2104, 5869, 8018, and 7914. The instructions behind the hardware rounds are [§8.4](#84-sha-instructions); the
techniques that make them fast are [Fast, Safe Cryptography in Swift,
§3.5–3.7](CRYPTO-OPTIMIZATION.md#35-sha-hardware-rounds-constants-and-the-register-assignment-limit).

### 5.1 The Merkle–Damgård construction

A toy first. Its state is a number below 100, a message is a list of digits, and f(state, digit) = (7 · state + digit)
mod 100. Starting from 1, the message 2, 5, 3 takes the state to 9, then 68, then 79, and 79 is its hash. It is useless
as a hash, but it has the shape of the real ones.

A **compression function** f takes a fixed-size **chaining state** and one fixed-size message block and returns a new
state. SHA-1 and SHA-2 extend it to any length by the **Merkle–Damgård construction**: pad the message to whole blocks,
start from a fixed initial state, and feed the blocks through f one at a time. The final state is the digest (or, for
the truncated variants, its first bytes).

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

**The family**, as BytesCrypto implements it (`HashFunction.blockByteCount` and `digestByteCount` on each type; the last
two rows are formats' hashes):

| Hash | Block | State | Rounds | Digest | Status |
|---|---|---|---|---|---|
| `SHA1` | 64 bytes | five 32-bit words | 80 | 20 bytes | collisions found; kept for HMAC-SHA1 and PBKDF2 where formats require it |
| `SHA224` | 64 bytes | eight 32-bit words | 64 | 28 bytes | SHA-256 with other initial values, truncated |
| `SHA256` | 64 bytes | eight 32-bit words | 64 | 32 bytes | |
| `SHA384` | 128 bytes | eight 64-bit words | 80 | 48 bytes | SHA-512 with other initial values, truncated |
| `SHA512` | 128 bytes | eight 64-bit words | 80 | 64 bytes | |
| `MD5` | 64 bytes | four 32-bit words | 64 | 16 bytes | broken; for formats that use it (StuffIt 5's password check) |
| `BLAKE2sp` | 64 bytes | eight parallel BLAKE2s leaves | 10 | up to 32 bytes | not Merkle–Damgård; RAR5 uses it |
<!-- src: Bytes/Sources/BytesCrypto/MD5.swift doc comment; BLAKE2.swift BLAKE2sp -->

SHA-1 is broken for collision resistance: Stevens, Bursztein, Karpman, Albertini, and Markov published two different PDF
files with one SHA-1 digest ("The first collision for full SHA-1", CRYPTO 2017). It stays: HMAC's security does not rest
on collision resistance, and WinZip AES and TOTP require HMAC-SHA1.

**Length extension.** The digest of a Merkle–Damgård hash is its whole final state. In the toy, who knows that some
message hashes to 79 also knows what it hashes to with a 4 appended, without knowing the message: 7 · 79 + 4 = 557, so 57.
It is the same with SHA-256. Anyone who knows H(m) and the length of m can set the state to H(m), compute the padding m
had, and continue hashing: they obtain H(m ‖ pad(m) ‖ m′) for any m′ without knowing m. So H(key ‖ message) is not a
MAC: an attacker who sees one tag can produce a valid tag for the message followed by its padding and any suffix the
attacker chooses. SHA-384, which reveals only 6 of its 8 state words, resists this; SHA-256 and SHA-512 do not. A keyed
hash needs a construction that hides the final state behind a second, keyed hash: HMAC (§5.3).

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

**Worked: "abc"** (FIPS 180-2 App. B.1, which FIPS 180-4 replaced without the examples; NIST keeps them as "Examples
with Intermediate Values", <https://csrc.nist.gov/projects/cryptographic-standards-and-guidelines/example-values>). The
message is the three bytes `61 62 63`; padded, it is one block: `61 62 63 80`, 52 zero bytes, and the length `00 … 00
18` (24 bits). W[0] = `0x61626380`, W[1…14] = 0, W[15] = `0x00000018`. After round 0, a = `0x5d6aebcd` and e =
`0xfa2a4622`, and the digest is

```text
ba7816bf 8f01cfea 414140de 5dae2223 b00361a3 96177a9c b410ff61 f20015ad
```

which our tests check against `SHA256.hash`. <!-- src: Bytes/Tests/BytesCryptoTests/PrimitiveTests.swift, the `SHA256.hash(abc…)` expectation -->

**SHA-1** in a paragraph: five words a…e, 80 rounds, a schedule W[t] = (W[t−3] ⊕ W[t−8] ⊕ W[t−14] ⊕ W[t−16]) ⋘ 1, and a
round function that changes every 20 rounds (choose, parity, majority, parity), each phase with its own constant. Its
round changes only two variables in place: e becomes the new a, and b is rotated by 30 bits (the new c). So BytesCrypto
renames five at a time (`SHA1.compressPortably`).

**SHA-512** (FIPS 180-4 §6.4) is SHA-256 widened: 64-bit words, 128-byte blocks, 80 rounds, 80 constants, a 16-byte
length field, and other rotation amounts (Σ₀: 28, 34, 39; Σ₁: 14, 18, 41; σ₀: 1, 8, ≫ 7; σ₁: 19, 61, ≫ 6, as in
`SHA512Words` and `SHA512Schedule`). SHA-384 is SHA-512 with eight other initial words, its digest the first six.

**The hardware rounds.** ARMv8 computes four SHA-256 rounds per instruction pair. `sha256h` takes the (a, b, c, d) and
(e, f, g, h) halves of the state, each in one vector register, and four words of W + K, and returns the new (a, b, c, d)
after four rounds; `sha256h2` takes the same inputs and returns the new (e, f, g, h). `sha256h` overwrites its first
operand, so the old (a, b, c, d) that `sha256h2` needs must be copied first. That copy is the `previous` in
`SHA256.rounds`, where one-line assembly wrappers make both instructions write their state registers in place:

```swift
@inline(__always) func quad(_ w: SIMD4<UInt32>, _ c: SIMD4<UInt32>) {
    let wk = w &+ c
    let previous = bytes_in_register_words(current)
    current = bytes_sha256h_into(current, currentEFGH, wk)
    currentEFGH = bytes_sha256h2_into(currentEFGH, previous, wk)
}
```

`sha256su0` and `sha256su1` extend the schedule four words at a time: su0 adds σ₀ of the next four words, su1 adds W[t −
7] and σ₁ of W[t − 2], two of which it has just made itself. Sixteen quads make the 64 rounds. The figure's instruction
view models both instructions from Arm's pseudocode and checks every quad against the plain rounds. Why the copy costs
cycles, and what BoringSSL does about it, is [Fast, Safe Cryptography in Swift,
§3.5](CRYPTO-OPTIMIZATION.md#35-sha-hardware-rounds-constants-and-the-register-assignment-limit).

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

The last line is the renaming again, done on pairs: after two rounds the old a and b are the new c and d, the old e and
f the new g and h, and the new e and f are the old c and d plus the two T₁ values. `sha512su0` and `sha512su1` extend
the schedule two words at a time from the pairs at j, j + 1, the pair straddling j + 9, and j + 14
(`SHA512Window.advance`; Arm's reference defines the instructions' operands). A port to another instruction set needs
exactly this: which lane
holds which round, and that the state rotates by a pair every two rounds. <!-- web -->The figure steps through all 40 pairs of a
block and checks each against two plain rounds.<!-- /web --> [§8.4](#84-sha-instructions) gives the instructions' latencies.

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

One quad in instructions (`SHA256.rounds`): `wk = w0 + c0`; `previous = abcd`; `abcd = sha256h(abcd,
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
behave like a pseudorandom function when keyed through its chaining input, a weaker assumption than collision
resistance, which is why HMAC-SHA1 is still sound.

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
RFC 6979's nonce generator all copy keyed states this way; [Fast, Safe Cryptography in Swift,
§3.6](CRYPTO-OPTIMIZATION.md#36-hmac-hkdf-pbkdf2-reuse-the-keyed-state) measures it.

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
iteration costs two compressions. For SHA-1 and SHA-256, `PBKDF2.Chain.iterate` goes further: it runs the iterations on
words, starting each compression from the keyed states, so nothing is copied, buffered, padded, or byte-swapped per
iteration. `PBKDF2.Chain` also lets several keys share one chain and a long derivation proceed in steps.
<!-- src: Bytes/Sources/BytesCrypto/KeyDerivation.swift Chain.iterate; SHA.swift pbkdf2Iterate -->

WinZip AES uses PBKDF2-HMAC-SHA1 with 1,000 iterations and 66 bytes of output for AES-256 (an encryption key, a MAC key,
and a 2-byte verifier), which is four SHA-1 output blocks. <!-- src: CryptoComparison/RESULTS.md, PBKDF2 ("WinZip AES-256's 66 bytes: 4 SHA-1 blocks"); KeyDerivation.swift, the `PBKDF2` doc comment (1,000 iterations) --> At two compressions an iteration that is
8,000 SHA-1 compressions per password (arithmetic on those two numbers).

PBKDF2's weakness is its size. Its state is two hash states and a digest, a few hundred bytes, so a GPU or an ASIC runs
thousands of guesses side by side, each in its own tiny core. Iteration multiplies the defender's and the attacker's
cost alike, and the attacker's hardware is built for exactly this. scrypt changes what each guess costs.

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
N·128·r bytes: 16 MiB for N = 2¹⁴ and r = 8 . `Scrypt.romix` keeps V and the two working blocks in one scratch region,
and phase 2 alternates X and Y two reads at a time.

**BlockMix** (RFC 7914 §4) splits its input into 2r blocks of 64 bytes, B₀…B₂ᵣ₋₁, and chains them through Salsa20/8:

```text
X = B₂ᵣ₋₁
for i = 0 … 2r−1:   X = Salsa20/8(X ⊕ Bᵢ);  Yᵢ = X
output = Y₀ ‖ Y₂ ‖ … ‖ Y₂ᵣ₋₂ ‖ Y₁ ‖ Y₃ ‖ … ‖ Y₂ᵣ₋₁
```

Each Salsa20/8 call starts from the one before, so a BlockMix is one dependency chain, and ROMix is a chain of 2N of
those. That is the property [Fast, Safe Cryptography in Swift,
§3.7](CRYPTO-OPTIMIZATION.md#37-scrypt-memory-and-a-chain-that-stays-scalar) and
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

Memory falls by k and phase 2's work grows by about (k + 1)/2: the product of memory and time stays of the order of N²
whatever k is. An attacker can trade memory for time; they cannot avoid paying for one of them. (Percival argued this
for an attacker that stores whole blocks; Alwen, Chen, Pietrzak, Reyzin, and Tessaro proved scrypt's cumulative memory
cost is of the order of N² for any attacker, "Scrypt is Maximally Memory-Hard", EUROCRYPT 2017.) On a GPU, memory is the
scarce resource per guess, which is what scrypt charges for.
<!-- web -->The figure runs ROMix for real at N = 16, recomputes the missing entries, and checks each against the stored value.<!-- /web -->

**Not constant time, by design.** Phase 2 reads V at an index derived from the password: an attacker who shares the
CPU's caches can learn which lines were touched and, from that, something about the password. Every scrypt has this
property ([§9.4](#94-what-is-deliberately-variable-time) lists it with the other deliberate exceptions). Argon2 (RFC
9106, <https://www.rfc-editor.org/rfc/rfc9106>), which BytesCrypto does not implement, splits the difference: Argon2id
"works as Argon2i for the first half of the first pass over the memory and as Argon2d for the rest" (§1), that is, with
data-independent addressing first and data-dependent addressing after (§3.4.1.3).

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

### 5.7 SHA-3 and the sponge

**SHA-3** ([FIPS 202](https://csrc.nist.gov/pubs/fips/202/final)) is a second family of hashes, built differently from
SHA-2 on purpose. It has no compression function and no chaining value. It has one large state and one fixed
**permutation** of it, a reversible scrambling with no key, called **Keccak-f[1600]**, and a way of feeding data through
it called the **sponge**.
<!-- src: FIPS 202 §3, §4; Bytes/Sources/BytesCrypto/SHA3.swift header -->

**The sponge.** The state is 1600 bits, 200 bytes, split into two parts: the first r bytes, the **rate**, and the other
200 − r bytes, the **capacity**. The state starts as all zeros. **Absorbing** XORs the message into the rate, r bytes at
a time, and runs the permutation after each block. **Squeezing** reads output from the rate, and runs the permutation
again each time r bytes have been read. The message never touches the capacity and the output never shows it; only the
permutation mixes it with the rest.

```mermaid
flowchart LR
    Z["state: 200 zero bytes"] --> X1["XOR block 1 into the rate"]
    X1 --> F1["Keccak-f"]
    F1 --> X2["XOR last block, padded"]
    X2 --> F2["Keccak-f"]
    F2 --> O1["read the rate: output"]
    O1 --> F3["Keccak-f, if more is wanted"]
    F3 --> O2["read the rate again"]
```

The capacity is what buys security, and it is set to twice the strength wanted. The rest of the state is the rate, so a
stronger hash absorbs less per permutation and is slower:

| Function | Rate (bytes) | Capacity (bytes) | Output | Domain byte |
|---|---:|---:|---|---|
| `SHA3_224` | 144 | 56 | 28 bytes | `06` |
| `SHA3_256` | 136 | 64 | 32 bytes | `06` |
| `SHA3_384` | 104 | 96 | 48 bytes | `06` |
| `SHA3_512` | 72 | 128 | 64 bytes | `06` |
| `SHAKE128` | 168 | 32 | any length | `1F` |
| `SHAKE256` | 136 | 64 | any length | `1F` |
<!-- src: Bytes/Sources/BytesCrypto/SHA3.swift: rate and digestByteCount of each type, finish(suffix:) with 0x06 and 0x1F, KeccakSponge.rate ("the state's 200 less twice the security strength's"); FIPS 202 §6 -->

**Padding and domain bytes.** The message is followed by a few bits that name the function, then the padding: a 1 bit,
zero bits, and a last 1 bit at the end of the block (FIPS 202 §5.1 and §6). In bytes, that is the **domain byte** right
after the message (`06` for SHA-3, `1F` for SHAKE), zeros, and the last byte of the block XORed with `80`. The domain
byte makes SHA3-256 and SHAKE256, which share a rate, give unrelated outputs for one message. For SHA3-256 of "abc" the
one block is `61 62 63 06`, 131 zero bytes, `80`, and the digest is

```text
3a985da74fe225b2045c172d6bd390bd855f086e3e9d525b46bfe24511431532
```
<!-- src: Bytes/Sources/BytesCrypto/SHA3.swift KeccakSponge.finish; block and digest computed in writeup-sync work/cf-new.mjs, which matches node's sha3-256 -->

**SHAKE** is the same sponge squeezed for as long as the caller likes, an **extendable-output function** (XOF). Asking
for more output does not change the bytes already given: SHAKE128 of "abc" begins `5881092dd818bf5cf8a3ddb793fbcba7`
whether 16 bytes are wanted or 32. ML-KEM uses this to turn a short seed into as many pseudorandom bytes as it needs
([§7.8](#78-ml-kem-key-encapsulation-on-lattices)).
<!-- src: work/cf-new.mjs (matches node's shake128) -->

**The permutation.** See the 200 bytes as 25 **lanes** of 64 bits, arranged in a 5 × 5 square, A[x, y]. Keccak-f runs 24
rounds, and each round has five steps, named by Greek letters (FIPS 202 §3.2). Each does one job:

| Step | What it computes | Its job |
|---|---|---|
| θ (theta) | XORs into each lane the parities of two neighboring columns, one of them rotated by one bit | spreads every bit to other columns |
| ρ (rho) | rotates each lane by its own fixed distance, 0 to 62 | moves bits between positions within a lane |
| π (pi) | moves the lanes to other places in the square | breaks up rows and columns |
| χ (chi) | A[x] ⊕ (¬A[x + 1] ∧ A[x + 2]) along each row | the only nonlinear step |
| ι (iota) | XORs a constant of the round into one lane | makes the rounds differ, and breaks symmetry |

χ works bit position by bit position, on five bits of a row at a time. On the row `1 0 1 1 0` (indices wrap around),
each bit is flipped exactly when the next bit is 0 and the one after it is 1, which gives `0 0 1 0 0`. Everything here
is XOR, AND, NOT, and rotation by constants: no table and no branch depends on the data, so the permutation is constant
time without effort. ARMv8 has instructions for several of these combinations ([§8.4](#84-sha-instructions)).
<!-- src: FIPS 202 §3.2.1–§3.2.5; Bytes/Sources/BytesCrypto/Keccak.swift round and header ("Constant-time: no branch and no index depends on the state"); χ example computed in work/cf-new.mjs -->

**Why length extension does not apply.** A SHA-256 digest is the whole chaining state, so anyone can continue hashing
from it ([§5.1](#51-the-merkledamgård-construction)). A SHA-3 digest is part of the rate. The capacity, at least 56
bytes, is never output, so a digest does not determine the state it came from, and there is nothing to continue from.

<!-- viz: cf-sponge -->
SHA3-256 (rate 136, capacity 64) of "abc": one block, one permutation, 32 bytes read.

| Bytes of the state | XORed in before Keccak-f |
|---|---|
| 0–2 | `61 62 63` (the message) |
| 3 | `06` (domain bits and the first padding bit) |
| 4–134 | zeros |
| 135 | `80` (the last padding bit) |
| 136–199 | nothing: the capacity |

Keccak-f then mixes all 200 bytes, and the first 32 of them are the digest: `3a985da7…11431532`.
<!-- /viz -->

The APIs are [Fast, Safe Cryptography in Swift, §2.13](CRYPTO-OPTIMIZATION.md#213-sha-3-and-shake), and how the
permutation is made fast, two states at once, is [§3.14](CRYPTO-OPTIMIZATION.md#314-sha-3-keccak).

## 6. Elliptic curves

Public-key cryptography needs something that is easy to do and hard to undo. In
[§2.1](#21-modular-arithmetic-groups-and-fields) that was a power in a group: 3⁴ is quick, and finding the 4 from the
result is a search. The points of an elliptic curve are a group too, and one in which the search is as hard as anybody
knows how to make it. So the keys can be short: a 256-bit curve key resists the best known attack about as well as a
3,072-bit RSA key (NIST SP 800-57 Part 1, Table 2). This section builds the group on a curve with 23 points, then shows
two of NIST's curves, P-256 and P-384, how BytesCrypto computes on them and why that way, and what ECDH and ECDSA do
with them. Curve25519 and P-521 come at the end. The public types are `P256` and `P384`. The standards are SEC 1 version
2 (<https://www.secg.org/sec1-v2.pdf>), FIPS 186-5 (<https://doi.org/10.6028/NIST.FIPS.186-5>) with the curve parameters
in NIST SP 800-186 (<https://doi.org/10.6028/NIST.SP.800-186>), and RFC 6979.

### 6.1 The group law

Take the equation y² = x³ − 3x + 3, and try for x and y all the numbers from 0 to 16, modulo 17. It holds for 22 pairs.
(1, 1) is one of them, since 1 − 3 + 3 = 1, and (9, 5) is another: 9³ − 27 + 3 = 705 and 5² = 25 both leave 8. These
pairs are the points of a small elliptic curve, and there is a rule that makes a third point of any two.

In general, an **elliptic curve** over the field GF(p) (p a prime above 3) is the set of points (x, y) with x and y in
GF(p) that satisfy an equation in **short Weierstrass form**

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

**Worked example.** On the small curve, p = 17, a = −3, and b = 3. Its 22 points and ∞ make a group of 23 elements. Take
P = (1, 1). Doubling:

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

and 9³ − 27 + 3 = 705 = 41·17 + 8, while 5² = 25 = 17 + 8. <!-- web -->The figure below computes any sum on this curve and two others.<!-- /web -->

**Order.** The number of points, ∞ included, is the group's **order** n. The **order of a point** P is the smallest k >
0 with k·P = ∞, where k·P means P added to itself k times; it divides n (Lagrange's theorem). On the curve above n = 23
is prime, so every point other than ∞ has order 23 and generates the whole group: the group is cyclic. Hasse's theorem
bounds n within 2√p of p + 1, so a 256-bit p gives a 256-bit n.

**The hard problem.** Given P and Q = k·P, finding k is the **elliptic-curve discrete logarithm problem**. Computing k·P
from k is fast (§6.4: a few hundred group operations for 256-bit k), but the best known algorithms for the inverse on a
well-chosen curve, Pollard's rho and its relatives, take about √n group operations, about 2¹²⁸ for P-256. Unlike the
discrete logarithm mod p of §2.1, there is no faster index-calculus attack known for these curves, which is why 256-bit
curve keys suffice.

**Small curves misbehave.** A toy curve shows the arithmetic but can hide a property that matters. A brute-force search
of every a = −3 curve for p in {17, 23, 97} finds that most have composite order: of the 21 such curves over GF(23), 4
have prime order. <!-- src: probe probes/cf-b/curves.mjs in ~/Scratch/crypto-docs.noindex (node), its p = 23 lines: 21 curves with 4a³ + 27b² ≢ 0, prime order for b = 1, 8, 15, 20 --> On y² = x³ − 3x + 4 over GF(23), n = 30, and its points have orders 2, 3, 5,
6, 10, 15, and 30. A point of order 5 generates a subgroup of 5 elements. If a protocol multiplies such a point by a
secret d, the result reveals d mod 5 to anyone who tries the five possibilities: an **invalid-curve** or **small-subgroup
attack**, which is why a public key must be checked. P-256 and P-384 have prime order n and **cofactor** 1 (the cofactor is
the curve's order divided by the generator's), so every point on the curve except ∞ generates the whole group, and the
only checks a public key needs are that it is not ∞, its coordinates are below p, and it lies on the curve (SEC 1
§3.2.2.1, with cofactor 1). BytesCrypto's parsing does all three: `AffinePoint(x963:)` rejects the identity's encoding,
the field's `init(bigEndian:)` rejects a coordinate of p or more, and `AffinePoint(validatingX:y:)` checks the equation.
Curves with a cofactor
(Curve25519 has 8) need more care. X25519 handles it by clamping the scalar to a multiple of the cofactor, so a point of
small order gives an all-zero secret, and BytesCrypto's `X25519` throws an error when it gets one.

<!-- viz: cf-ec-group -->
On y² = x³ − 3x + 3 over GF(17) (order 23, prime), the multiples of P = (1, 1):

| k | k·P | k | k·P |
|---|---|---|---|
| 1 | (1, 1) | 2 | (15, 16) |
| 3 | (9, 5) | 4 | (3, 15) |
| 11 | (10, 2) | 12 | (10, 15) |
| 22 | (1, 16) | 23 | ∞ |

The two slopes: chord λ = (y₂ − y₁)/(x₂ − x₁), tangent λ = (3x₁² + a)/(2y₁), both mod p; then x₃ = λ² − x₁ − x₂ and y₃ =
λ(x₁ − x₃) − y₁. <!-- web -->The curves in the figure:<!-- /web --><!-- book: More small curves of this kind: --> p = 17, b = 3 (order 23); p = 23, b = 8 (order 31); p = 23, b = 4 (order 30:
point orders 2, 3, 5, 6, 10, 15, 30); p = 97, b = 6 (order 107); p = 97, b = 15 (order 91 = 7 · 13).
<!-- /viz -->

### 6.2 P-256 and P-384

BytesCrypto implements three of NIST's curves. This section and the ones after it, up to §6.7, show P-256 (also
secp256r1, prime256v1) and P-384 (secp384r1), with parameters from SP 800-186; P-521 has its own section
([§6.10](#610-p-521)), and Curve25519, which is not one of NIST's short Weierstrass curves, has two
([§6.8](#68-curve25519-and-x25519), [§6.9](#69-edwards-curves-and-ed25519)):

| | P-256 | P-384 |
|---|---|---|
| p | 2²⁵⁶ − 2²²⁴ + 2¹⁹² + 2⁹⁶ − 1 | 2³⁸⁴ − 2¹²⁸ − 2⁹⁶ + 2³² − 1 |
| a | −3 | −3 |
| order n | prime, 256 bits | prime, 384 bits |
| cofactor | 1 | 1 |
| field element, scalar | 32 bytes (4 limbs) | 48 bytes (6 limbs) |
| ECDSA hash (`PrimeCurve.Hash`) | SHA-256 | SHA-384 |
| field type | `P256Field`, Montgomery form | `P384Field`, plain values |
| scalar type | `P256Scalar` | `P384Scalar` |

Both primes are sums and differences of powers of two (**generalized Mersenne primes**), which makes reduction cheap, in
two different ways. For P-256 it makes Montgomery's rounds cheap ([§2.3](#23-montgomery-form) shows them). For P-384 no
Montgomery form is needed: 2³⁸⁴ ≡ 2¹²⁸ + 2⁹⁶ − 2³² + 1 (mod p), so the part of a product above 2³⁸⁴ is folded into the
part below it by shifts and additions. The sum is 256 bits shorter than the prime, so two folds and one conditional
subtraction finish. P-256's prime has a term of 2²²⁴, and a fold would shorten the number by only 32 bits at a time
([Fast, Safe Cryptography in Swift, §3.9](CRYPTO-OPTIMIZATION.md#39-p-384-in-swift) has the formula and the code). The
constants b, G, and n belong to `P256Curve` and `P384Curve` and the moduli types.
<!-- src: Bytes/Sources/BytesCrypto/P384Field.swift header and `reduce` -->

**Why a = −3.** In the doubling formula the numerator 3X² + a·Z⁴ (in the Jacobian coordinates of §6.3) becomes 3(X² −
Z⁴) = 3(X − Z²)(X + Z²): one multiplication of two cheap sums replaces the squarings X² and (Z²)² and the multiplication
by a. That is the `product = (x - delta) * (x + delta)` line in `JacobianPoint.doubled`.

**Keys.** A private key is an integer d in [1, n − 1]; its public key is the point Q = d·G, where G is the curve's
fixed **generator** (base point). Recovering d from Q is the discrete logarithm problem. The encodings BytesCrypto reads
and writes (`P256.PublicKey` and `P256.PrivateKey`):

| Form | Bytes (P-256 / P-384) | Initializer and property |
|---|---|---|
| X9.63 uncompressed: `04` ‖ x ‖ y (SEC 1 §2.3.3) | 65 / 97 | `init(x963Representation:)`, `x963Representation` |
| compressed: `02` or `03` (y's parity) ‖ x | 33 / 49 | `init(compressedRepresentation:)`, `compressedRepresentation` |
| SubjectPublicKeyInfo DER, PEM "PUBLIC KEY" | | `init(derRepresentation:)`, `init(pemRepresentation:)` |
| private: d big-endian | 32 / 48 | `PrivateKey(rawRepresentation:)` |
| private: `04` ‖ x ‖ y ‖ d | 97 / 145 | `PrivateKey(x963Representation:)` |
| private: SEC 1 ECPrivateKey or PKCS #8, DER or PEM | | `PrivateKey(derRepresentation:)`, `PrivateKey(pemRepresentation:)` |

**Decompression** recovers y from x: compute y² = x³ − 3x + b and take a square root. Both primes are 3 mod 4, so a
square root of a square c is c^((p+1)/4) (if r = c^((p+1)/4), then r² = c^((p+1)/2) = c · c^((p−1)/2) = c, since
c^((p−1)/2) = 1 for a nonzero square: Euler's criterion). `AffinePoint(x:yIsOdd:)` raises to `squareRootExponent`,
checks that the result squares back to y² (if not, x is not on the curve), and picks the root with the requested parity.

### 6.3 Coordinates: affine, projective, Jacobian

The formulas of §6.1 divide once per addition, and a division mod p is an inversion: by Fermat's a^(p−2) about 270 field
multiplications for P-256, and even by the faster method BytesCrypto uses (§6.5) many times what one multiplication
costs. A scalar multiplication does hundreds of additions, so working in **affine** coordinates (x, y) would spend
almost all its time inverting. The way out is known from fractions: to add 1/3 and 2/5 and 3/7, nobody divides three
times. Carry the denominator along, and divide once, at the end.

**Projective coordinates** defer the division. A point is stored as three numbers whose ratios give x and y, and the
formulas only multiply. BytesCrypto uses **Jacobian** coordinates (X : Y : Z) with x = X/Z² and y = Y/Z³
(`JacobianPoint`); Z = 0 represents ∞. Any nonzero Z represents the same point, so the formulas never normalize, and one
inversion at the end (x = X·(Z⁻¹)²) returns to affine form (`JacobianPoint.affineX`). The costs, in field
multiplications M and squarings S, counted in the code (the names are the Explicit-Formulas Database's,
<https://hyperelliptic.org/EFD/g1p/auto-shortw-jacobian-3.html>):

| Operation | Formula | Cost | BytesCrypto |
|---|---|---|---|
| doubling (a = −3) | BoringSSL's operations | 4M + 4S | `JacobianPoint.doubled` |
| addition, both Jacobian | add-1998-cmo-2 | 12M + 4S | `+` (branches), `addingReportingDoubling` (masks) |
| **mixed addition**: the second point affine (Z = 1) | the same, with Z₂ = 1 | 8M + 3S | `adding(_:)` (branches), `addingAffine` (masks) |

Mixed addition is why tables of precomputed points are stored in affine form: Z = 1 drops four multiplications and a
squaring from every addition that reads one.

**Doublings in a row.** The ladder of §6.4 doubles five times before every addition. For such runs `doubled(times:)`
keeps a fourth number beside X, Y, and Z: W = −3Z⁴ (Cohen, Miyaji, and Ono's **modified Jacobian coordinates**). A
doubling needs 3X² − 3Z⁴, and with W at hand that is one squaring and a few additions. The number of products hardly
changes: a doubling is still 4M + 4S, a run has two more squarings to begin with, and its last doubling needs one
multiplication less, 41 for a run of five in place of 40. But fewer of them wait for each other. The longest chain in a
doubling is three products and not four, and a processor with two multipliers fills the time with the rest: five
doublings on P-256 took 1,245 cycles in place of 1,325.
<!-- src: Bytes/Sources/BytesCrypto/ECCurve.swift `doubled(times:)` and its doc comment (products counted in the code); Bytes/Benchmarks/RESULTS-ecc.md "2026-12-31: every curve's inversion, …" ("Five doublings of P-256 1,325 → 1,245 cycles, before the reduction's change"; M3 Ultra) -->

The database has formulas that count more cheaply in multiplications: dbl-2001-b (3M + 5S), add-2007-bl (11M + 5S), and
madd-2007-bl (7M + 4S). Each trades a multiplication for a squaring and several additions, and here the additions cost
more than the trade saves, so the code keeps the forms above and writes their products in independent pairs, so that two
dependency chains run at once.
<!-- src: Bytes/Sources/BytesCrypto/ECCurve.swift `doubled`, `addingReportingDoubling`, `addingAffine`, `adding(_:)` and their doc comments (products counted) -->

**Complete formulas, and why BytesCrypto does not use them.** These formulas have **special cases**: adding a point to
itself (the chord formula divides by x₂ − x₁ = 0; the doubling formula is needed), adding a point to its negative, and
adding ∞. Code that branches on them leaks, through timing, whether a case occurred, and the case depends on the secret
scalar. Renes, Costello, and Batina's **complete** formulas ("Complete addition formulas for prime order elliptic
curves", EUROCRYPT 2016) have no special cases at all, so they are branch-free by construction, which makes them the
obvious alternative. They cost more: a doubling is 8M + 3S against Jacobian's 4M + 4S. BytesCrypto uses Jacobian
formulas and handles each special case by computing every candidate and choosing with masks (§9.2). When the choice was
made, with the earlier Jacobian formulas and 4-bit unsigned windows on both sides, the masked Jacobian ladder took 28%
fewer instructions for a P-256 ECDH than the complete formulas, 820 K against 1,138 K. <!-- src: Bytes/Benchmarks/RESULTS-ecc.md "Optimization log", rows v1 and v6, P-256 ECDH (instructions, thousands); ECCurve.swift header -->

**Which special cases can occur.** Masking every case would still cost the work of computing each. The code instead
proves which cases are possible for its scalars and computes only those (`JacobianPoint.multiply`).
The ladder of §6.4 processes k in signed 5-bit windows from the top; before window j's addition, the accumulator holds
32k′·P, where k′ is the value of the digits above window j, and the addition adds the table entry d·P with |d| ≤ 16. The
cases:

- **The accumulator is ∞**: while all windows so far were zero (k′ = 0). Possible; resolved by selecting the entry as
  the result.
- **The digit is 0**: possible; the accumulator is kept by selection.
- **The accumulator equals ±(the entry)**: this needs 32k′ ≡ ±d (mod n). For every window but the last, |32k′| is below
  2^(bits − 3), far below n, and |d| ≤ 16, so the congruence is an equality of small integers, which holds only for k′ =
  0: the first case again.
- **In the last window** (j = 0), 32k′ = k − d. Equal points need k ≡ 2d (mod n). A positive d and k < n would make k =
  2d ≤ 32, but then the last window's digit is not d. For d < 0, write d = −m with 1 ≤ m ≤ 16: k = n − 2m, and a
  negative last digit is t − 32 for k's low five bits t, so t = (n − 2m) mod 32 = 32 − m, which requires m ≡ n (mod 32).
  P-256's n ends in the byte `0x51`, so n mod 32 = 17; P-384's ends in `0x73`, so n mod 32 = 19. Neither is in 1…16, so
  equal points never meet. Opposite points need k ≡ 0 (mod n), excluded by k in [1, n − 1].

This is a proved non-case, not a tested one: the tests cannot reach it because no scalar does. The code still computes
the doubling in the last window and selects it by mask (one doubling per ECDH, about 0.2%), so the
ladder stays correct for a curve whose order would allow the case. <!-- src: ECCurve.swift, the doc comment on `JacobianPoint.multiply` ("one doubling an ECDH, 0.2%") -->

**The comb for k·G has no special cases at all**, and there it is a proof for every curve. The comb (§6.4) writes k with
digits of +1 and −1 only, so no digit is 0 and the accumulator starts as an entry and not as ∞. Before any addition, the
accumulator is A·G and the entry B·G, where A and B are signed sums of powers of 2, all different from one another. Then
A + B and A − B are such sums too:

- **As integers they are not 0.** In a signed sum of different powers of 2, the smallest power divides every term, and
  after dividing by it one term is odd and the rest are even.
- **They are below n in magnitude**, so they are not 0 mod n either. P-521's comb has 520 digits, and 2⁵²⁰ is below n.
  P-256 and P-384 have as many digits as n has bits, but the scalar is first made at most (n + 1) / 2, by using n − k
  for a large k. That makes the top two digits + and −, and they cancel enough to keep every sum below n.

So the points are never equal, never opposite, and never ∞, and the comb is made of plain mixed additions.
<!-- src: Bytes/Sources/BytesCrypto/ECCurve.swift, doc comment on `signedCombMultiply` ("No addition meets equal or opposite points, or the identity") -->

### 6.4 Scalar multiplication

Every operation in this section is a **scalar multiplication** k·P, P added to itself k times: public keys (d·G), ECDH
(d·Q), signing (k·G for the nonce k), verification (u₁·G + u₂·Q). With a k of 256 bits nobody adds k times. Instead,
13·P is 8·P + 4·P + P, and the multiples by powers of two come from doubling: three doublings and two additions. All the
methods below are refinements of that. They differ in how they write k, and the choice depends on whether k is secret
and whether P is fixed.

**Double-and-add.** Read k's bits from the top; double the accumulator for every bit and add P for every 1 bit. For a
256-bit k that is 255 doublings and about 128 additions. It branches on every bit of k, and the additions happen only at
1 bits, so its timing and its sequence of operations reveal k: unusable for secrets.

**Fixed windows.** Read k w bits at a time: w doublings, then one addition of the table entry for the window's value,
from a table 0·P … (2ʷ − 1)·P made once. The sequence of operations no longer depends on k (always w doublings and one
addition per window), but the table index does, and §9.2's rule is that a secret must not choose a memory address. The
answer is to read every entry and keep the right one with masks, so the table's size is a cost paid on every window.

**Signed windows (Booth recoding).** Negating a point costs one field negation (y → −y), so a table of 1·P … 16·P serves
digits −16 … 16. Recoding k into signed digits halves the table for the same window width. BytesCrypto's ladder,
`JacobianPoint.multiply`, uses BoringSSL's `booth_recode_w5`: window j looks at the six bits 5j − 1 … 5j + 4 of k (bit
−1 is 0), and a value v of those six bits gives the digit ⌈v/2⌉ for v < 32 and −⌈(63 − v)/2⌉ for v ≥ 32. Written as a
sum,
digit j = b₅ⱼ₋₁ + b₅ⱼ + 2b₅ⱼ₊₁ + 4b₅ⱼ₊₂ + 8b₅ⱼ₊₃ − 16b₅ⱼ₊₄, and the sum over windows of digitⱼ·32ʲ telescopes to k<!-- web --> (the
figure checks it for any k you type)<!-- /web -->. P-256 has 52 windows ((256 + 5)/5, rounded down), P-384 77, and P-521 105. Each window is a
masked scan of all 16 table entries, a masked negation, five doublings, and one addition; the top window skips its
doublings. The scan comes before the doublings, so that nothing waits for it.
<!-- src: Bytes/Sources/BytesCrypto/ECCurve.swift JacobianPoint.multiply ("Read before the doublings, not after them, so that nothing waits for it") -->

**NAF.** A **non-adjacent form** writes k with digits that are odd or zero, with every nonzero digit followed by at
least w zeros. Fewer nonzero digits means fewer additions: in the code's convention below, about one digit in w + 2 is
nonzero. NAFs vary in length and position by k, so they are for public scalars only.

**NAF widths: one convention, stated once.** Two conventions exist. BytesCrypto follows BoringSSL and calls a NAF with
digits below 2ʷ in magnitude "width w" (`nonAdjacentForm`: digits in (−2ʷ, 2ʷ)); textbooks such as Hankerson, Menezes,
and Vanstone's *Guide to Elliptic Curve Cryptography* call the same NAF width w + 1. In this document, as in the code:

- **width 7** means |d| ≤ 127, odd: the table holds **64** odd multiples G, 3G, …, 127G
  (`ECGeneratorTables.oddMultiples`, `ECVerification.generatorWidth`);
- **width 4** means |d| ≤ 15, odd: **8** odd multiples Q, 3Q, …, 15Q (`ECVerification.pointWidth`, the `qTable` built in
  `linearCombination`).

`nonAdjacentForm` slides a window of w + 1 bits up k, and when the window is odd it emits a digit: the window's value if
bit w is clear, or the window's value minus 2^(w+1) (a negative digit) if it is set. BoringSSL's `ec_compute_wNAF` adds
one modification that BytesCrypto copies: near the top (when the index plus w + 1 reaches the scalar's bit count) a
window with bit w set emits the positive digit `window & (mask >> 1)` instead, so the recoding never carries a digit
past the scalar's length.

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
trick shares one chain of doublings and adds from either table where either NAF has a digit
(`ECVerification.linearCombination`). G's table is a literal (64 affine points, so mixed additions). Q's is computed per
verification, by one doubling and seven additions, and then made affine too: one inversion serves all eight points
(Montgomery's trick: invert the product of their Z's, then peel off one factor at a time), so every addition in the loop
is mixed.

**The fixed-base comb.** When P is the fixed generator G, its multiples can be computed ahead of time and stored with
the program. BytesCrypto uses Mike Hamburg's **signed multi-comb** (`JacobianPoint.signedCombMultiply`).

It starts from a way to write odd numbers. Any odd k below 2ᴰ is a sum of D powers of 2, 1 to 2ᴰ⁻¹, each with a sign: 13 =
8 + 4 + 2 − 1, and 5 = 8 − 4 + 2 − 1. There are 2ᴰ choices of signs, or 2ᴰ⁻¹ with a positive total, and as many odd
numbers. Digit i is +1 where bit i of (k + 2ᴰ − 1)/2 is set: for k = 13 and D = 4 that is 14 = 1110₂. An even k is
raised by 1, and G is subtracted at the end.

The digits are then dealt out. P-256 has 256 of them, in 11 **blocks** of 24 (the last has 16). A block has six
**teeth** of four neighboring digits. In one **pass**, each tooth gives one digit, the one at the same place, so a block
contributes

```text
± 2⁰·G ± 2⁴·G ± 2⁸·G ± 2¹²·G ± 2¹⁶·G ± 2²⁰·G        (block 0; block b: all times 2²⁴ᵇ)
```

These sums are the table: 32 points for a block, those with + on the last term, since the others are their negatives.
Four passes take the four digits of every tooth, from the highest down, with one doubling between two passes:

k·G = 2·(2·(2·S₃ + S₂) + S₁) + S₀, where Sᵥ is the sum of pass v's entry from every block.

That is 44 additions, with the final subtraction, and 3 doublings, over a table of 328 affine points, 21 KB. Each
selection reads all of a block's entries under a mask, with vector compare and insert instructions ([Fast, Safe
Cryptography in Swift,
§3.8](CRYPTO-OPTIMIZATION.md#38-p-256-a-field-written-for-p-a-comb-masked-selection-signed-windows)). The curves differ
in the comb's shape. Curve25519's serves Ed25519 and X25519's public keys ([§6.9](#69-edwards-curves-and-ed25519)):

| | Digits | Blocks, teeth, passes | Table | Mixed additions | Doublings |
|---|---:|---|---:|---:|---:|
| P-256 | 256 | 11 (the last with 4 teeth), 6, 4 | 328 points, 21 KB | 44 | 3 |
| P-384 | 384 | 16, 6, 4 | 512 points, 48 KB | 64 | 3 |
| P-521 | 520 | 11 (the last with 5 teeth), 6, 8 | 336 points, 48 KB | 88 | 7 |
| Curve25519 | 256 | 13 (the last with 4 teeth), 5, 4 | 200 points, 19 KB | 51 | 3 |
<!-- src: Bytes/Sources/BytesCrypto/Ed25519.swift combShape (teeth 5, spacing 4, blocks 13, topTeeth 4: 256 digits, 51 additions and 3 doublings, 200 entries, 19 KB) -->
<!-- src: Bytes/Sources/BytesCrypto/ECCurve.swift `SignedCombShape` and the curves' `comb`; P521.swift `comb`; Bytes/Benchmarks/RESULTS-ecc.md "P-384's own field, and a signed comb for every NIST curve (2026-12-28)" -->

More passes mean a smaller table and more doublings. A constant-time table is read whole, so a large one costs time as
well as memory: with 7-bit windows and a separate table for each, k·G on P-256 takes 37 additions and no doublings
between them, but reads 2,368 points where the comb reads 1,312, and is slower.

**Counts for P-256**, per operation, from the code's constants (the figure computes them for any k):

| Operation | Method | Point operations | Field products (M + S) |
|---|---|---|---|
| ECDH, d·Q | Booth, 5-bit, 52 windows | table: 8 doublings + 7 mixed additions, made affine (103 products); ladder: 255 doublings in 51 runs of five, + 52 mixed additions, + 1 doubling selected in the last window | 9 × 8 + 51 × 41 + 59 × 11 + 103 = 2,915 |
| public key d·G, signing k·G | signed comb, 4 passes over 11 blocks | 44 mixed additions, 3 doublings | 44 × 11 + 3 × 8 = 508 |
| verification u₁·G + u₂·Q | Shamir, NAF width 7 and 4 | up to 256 doublings; about 257/9 ≈ 29 and 257/6 ≈ 43 mixed additions on average; Q's table: 1 doubling + 7 additions, made affine | about 257 × 8 + 72 × 11 + 170 ≈ 3,020 |

(Field products are arithmetic on the formula costs, counting a squaring as a product; the verification row is an
average, from one nonzero digit in w + 2. Every row but verification's adds one field inversion at the end, §6.5, and
ECDH and verification one more for their affine tables.) The comb's 508 field products against the ladder's 2,915 are
why deriving a public key and signing are several times cheaper than ECDH: 23,000 and 31,000 cycles against 94,000, with
verification at 110,000.
<!-- src: CryptoComparison/RESULTS.md "2026-12-31, evening: every row on the final code", raw rows P-256 public key from private 23,232,511, sign digest 30,900,223, ECDH 94,175,231, verify digest 109,641,727 cycles a thousand (M3 Ultra) -->
[Fast, Safe Cryptography in Swift,
§3.8](CRYPTO-OPTIMIZATION.md#38-p-256-a-field-written-for-p-a-comb-masked-selection-signed-windows) has the instruction
counts for each operation.

<!-- viz: cf-ec-scalar -->
Per P-256 operation, from BytesCrypto's constants: ECDH by 5-bit Booth windows, 52 windows (table: 8 doublings + 7 mixed
additions, made affine; ladder: 255 doublings, in runs of five with 41 products each, + 52 mixed additions, plus a
selected doubling in the last window; 2,915 products in all); public key and signing's k·G by the signed comb, 256
digits of ±1, 44 mixed additions and 3 doublings; verification by Shamir's trick over a width-7 NAF of u₁ (64 odd
multiples of G) and a width-4 NAF of u₂ (8 odd multiples of Q), up to 256 shared doublings. Doubling 4M + 4S, addition
12M + 4S, mixed addition 8M + 3S. The same instructions run for every k in the Booth ladder and the comb; double-and-add
and the NAFs vary with k. For the RFC 6979 nonce k = `a6e3c57d…8aad60`, x(k·G) mod n is RFC 6979 A.2.5's r =
`efd48b2a…4eaf3716`.
<!-- /viz -->

### 6.5 Field inversion and square roots

A scalar multiplication ends with one inversion, Z⁻¹ for x = X·Z⁻², and decompression takes a square root. Both look
small beside thousands of products. But an inversion costs many times what a product does, and a public key made by a
comb has only about 500 products in all, so it counts. A square root is a power. An inversion can be a power too, which
is the simpler method, or a gcd computation, which is faster.

**Fermat inversion** computes a⁻¹ = a^(p−2) (p prime, a ≠ 0; [§2.1](#21-modular-arithmetic-groups-and-fields)). The
exponent p − 2 is public and fixed, so the sequence of squarings and multiplications is the same for every a: constant
time without masks. The generic `Residue.power` uses a fixed 4-bit window (a table of a⁰…a¹⁵, four squarings and at
most one product per nibble). It is how the tests check the faster method (`invertedByFermat`).

A tighter power is an **addition chain** written for one exponent. For P-256 that is p − 2 = 2²⁵⁶ − 2²²⁴ + 2¹⁹² + 2⁹⁶ −
3, whose bits from the top are 32 ones, 31 zeros and a one, 96 zeros, 64 ones, 30 ones, a zero, and a one. Write xₖ =
a^(2ᵏ − 1) (k ones in binary). Squaring xₖ j times and multiplying by xₘ appends m ones after j − m zeros, so the chain
builds the long runs of ones first and then shifts them into place:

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
has 33 nonzero ones. The chain saves 31 operations, 267 against 298.
<!-- src: P256Field.swift, `power` (`if nibble != 0`); p − 2 = ffffffff00000001000000000000000000000000fffffffffffffffffffffffd: 33 nonzero nibbles, arithmetic; probes/cf-b/check-model.mjs (chain counts); SafeGCD.swift header (the chains it replaced) -->

**safegcd.** BytesCrypto inverts another way, on every curve. Bernstein and Yang's **safegcd** (2019)
computes the gcd of the modulus and x by very simple steps, and carries the inverse along. Start with f = M (odd),
g = x, d = 0, e = 1, and a counter δ = 1/2. Throughout, f ≡ d·x and g ≡ e·x (mod M). Each **divstep** is:

- if δ > 0 and g is odd: δ ← 1 − δ, (f, g) ← (g, (g − f)/2), (d, e) ← (e, (e − d)/2);
- otherwise: δ ← 1 + δ, g ← (g + b·f)/2 and e ← (e + b·d)/2, where b is g's lowest bit.

The halvings of g are exact, because the number halved is even; halving e is done mod M (add M first if it is odd). When
g reaches 0, f is ±1 (the gcd), so f ≡ d·x says that x⁻¹ = f·d. For 5 modulo 17:

| step | rule | δ after | f | g | d | e |
|---|---|---:|---:|---:|---:|---:|
| start | | 1/2 | 17 | 5 | 0 | 1 |
| 1 | swap | 1/2 | 5 | −6 | 1 | 9 |
| 2 | halve | 3/2 | 5 | −3 | 1 | 13 |
| 3 | swap | −1/2 | −3 | −4 | 13 | 6 |
| 4 | halve | 1/2 | −3 | −2 | 13 | 3 |
| 5 | halve | 3/2 | −3 | −1 | 13 | 10 |
| 6 | swap | −1/2 | −1 | 1 | 10 | 7 |
| 7 | add and halve | 1/2 | −1 | 0 | 10 | 0 |
<!-- src: the divsteps of SafeGCD.swift `divsteps59` (half-delta), computed with node -->

f = −1 and d = 10, so 5⁻¹ = −10 ≡ 7, the answer square-and-multiply gave in §2.1.

The speed comes from the steps looking only at the lowest bits. A run of 59 or 62 divsteps is decided by the low word of
f and g alone, so it runs on machine words and collects its effect in a 2×2 matrix, which is then applied once to the
whole numbers. Constant time is a fixed count: ten rounds of 59 steps, 590, enough for any input below 2²⁵⁶, with every
choice made by a mask (`SafeGCD.invert`).

A round can be cheaper still. Twenty steps look at no more than the lowest 20 bits of f and g, and the entries of their
matrix need no more than 21 bits each. So f's 20 bits and the two entries of f's row of the matrix fit side by side in
one 64-bit word, and g's in another. Where a step would add f to g, and f's row to g's row, one addition of the two
words does all three, and one shift halves all three (`Divsteps.Batch`). A round is three such batches, of 20, 20, and
19 steps, and takes 310 cycles; with each number in a word of its own it takes 438. A whole inversion modulo 2²⁵⁵ − 19
takes 3,608.
<!-- src: Bytes/Sources/BytesCrypto/SafeGCD.swift Divsteps.halfDelta, Batch (doc comments); Bytes/Benchmarks/RESULTS-ecc.md "2026-12-31: every curve's inversion, …" ("A round takes 310 cycles and 793 instructions, from 438 and 1,679; an inversion modulo 2²⁵⁵ − 19 3,608 cycles, from 4,963"; M3 Ultra) -->
The larger moduli of P-384 and P-521 run the same rounds, since a round reads only the low words, and apply them to
more limbs (`WideSafeGCD`): 15 rounds for 384 bits and 21 for 521. The counts come from a proven bound and not from
trying: random inputs never need the last one or two. ECDSA verification inverts s, which is a part of the public
signature, so there a method may follow the value: a variable-time form skips runs of zeros, cancels several bits of g
at once, and stops when g reaches 0.

| Inversion modulo | Secret values | Public values |
|---|---|---|
| P-256's field prime and group order | safegcd, constant time (`P256Field.inverted`, `P256Scalar.inverted`; then one product by R³ to restore Montgomery form) | safegcd, variable time |
| 2²⁵⁵ − 19 ([§6.8](#68-curve25519-and-x25519), [§6.9](#69-edwards-curves-and-ed25519)) | safegcd, constant time | the same |
| P-384's and P-521's field primes and group orders | safegcd on seven and nine limbs, constant time (the orders then take one product by R³; P-384's and P-521's fields have no Montgomery form to restore) | safegcd, variable time |
<!-- src: WideSafeGCD.swift; SafeGCD.swift; P256Field.swift, P256Scalar.swift, Curve25519Field.swift `inverted`; ECField.swift `Residue.inverted`, `invertedVariableTime`; P521Field.swift `inverted` (field and scalar); Ed25519.swift and P521.swift uses -->

**Square roots** for decompression are one more fixed power, c^((p+1)/4) (§6.2), by the window power.

### 6.6 ECDH

**Elliptic-curve Diffie–Hellman** (SEC 1 §3.3.1) lets two parties with key pairs (d_A, Q_A) and (d_B, Q_B) agree on a
secret over a public channel: A computes d_A·Q_B, B computes d_B·Q_A, and both get d_A·d_B·G. An eavesdropper who sees
Q_A and Q_B would need a discrete logarithm. The shared secret is the x-coordinate of that point, 32 bytes for P-256 and
48 for P-384, big-endian (`P256.PrivateKey.sharedSecret(with:)`, which returns `InlineArray<32, UInt8>`).

On the small curve of §6.1, with G = (1, 1): Alice picks 3 and sends 3·G = (9, 5). Bob picks 4 and sends 4·G = (3, 15).
Alice computes 3·(3, 15) and Bob 4·(9, 5), and both get 12·G = (10, 15). Who saw the two points go by has to find the 3
or the 4, which is hopeless only because the real group has 2²⁵⁶ elements and not 23.
<!-- src: notes' toy.mjs (node): the multiples of (1, 1) on y² = x³ − 3x + 3 over GF(17), the same as the cf-ec-group figure's table -->

Three things about the secret matter in practice:

- **It is not a key.** x is a field element with structure (not every 256-bit string is an x on the curve), so the doc
  comment says to derive keys from it with HKDF (§5.4), as HPKE and TLS do.
- **Validation.** The peer's key was checked to be on the curve when it was parsed (§6.1), and with cofactor 1 nothing
  else is needed. d is in [1, n − 1] and Q has order n, so d·Q is never ∞ (`ECPrivateKeyCore.sharedSecret`).
- **Constant time in d.** The scalar multiplication is the Booth ladder of §6.4 with masked table reads and masked
  special cases, the final inversion is a constant-time safegcd (§6.5), and the whole computation runs inside
  `withDataIndependentTiming` ([§9.3](#93-data-independent-timing)).

### 6.7 ECDSA and its nonces

**Signing** (SEC 1 §4.1.3, FIPS 186-5 §6.4) a message with private key d:

```text
e = the leftmost bits of H(message), as many as n has, as an integer mod n
k = a nonce in [1, n − 1]
r = x(k·G) mod n                        retry with another k if r = 0
s = k⁻¹·(e + r·d) mod n                 retry if s = 0
signature = (r, s)
```

x(k·G) is below p, and p < 2n on both curves, so x mod n is at most one subtraction. The scalar arithmetic mod n runs in
Montgomery form ([§2.3](#23-montgomery-form)), k⁻¹ in constant time ([§6.5](#65-field-inversion-and-square-roots)).
<!-- src: Bytes/Sources/BytesCrypto/ECDSASigning.swift signatureSteps -->

**Verifying** (SEC 1 §4.1.4) with public key Q: check r and s are in [1, n − 1], then

```text
w  = s⁻¹ mod n
u₁ = e·w mod n,   u₂ = r·w mod n
X  = u₁·G + u₂·Q                         reject if ∞
accept if x(X) mod n = r
```

It works because u₁·G + u₂·Q = (e + r·d)·s⁻¹·G = k·G.

On the small curve, where n = 23, let the private key be d = 7, so Q = 7·G = (4, 15). To sign a digest e = 10 with the
nonce k = 4: 4·G = (3, 15), so r = 3. The inverse of 4 is 6, since 4 · 6 = 24 ≡ 1, and s = 6 · (10 + 3 · 7) = 186 ≡ 2.
The signature is (3, 2). To check it: w = 2⁻¹ = 12, u₁ = 10 · 12 ≡ 5, and u₂ = 3 · 12 ≡ 13, and 5·G + 13·Q = (3, 15),
whose x is r.
<!-- src: notes' toy.mjs (node): r, s, w, u₁, u₂, and the sum on y² = x³ − 3x + 3 over GF(17) -->

BytesCrypto computes X by Shamir's trick (§6.4) and avoids the final inversion: x(X) = X/Z², so instead of x ≡ r it
tests r·Z² = X in the field, and also (r + n)·Z² = X when r + n is below p, because x mod n = r allows x = r + n
(`ECVerification.combinationMatches`). Signatures come in two forms: raw r ‖ s, 64 or 96 bytes
(`Signature(rawRepresentation:)`), and DER, a SEQUENCE of two INTEGERs read strictly ([§7.5](#75-der-pem-and-x509)).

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

**The nonce is the secret that matters.** k must be secret, uniform, and never reused. Two signatures (r, s₁) and (r,
s₂) of messages e₁ and e₂ with the same k share r, and

```text
s₁ − s₂ = k⁻¹·(e₁ − e₂)        so   k = (e₁ − e₂)/(s₁ − s₂) mod n
d = (s₁·k − e₁)/r mod n
```

Two lines of algebra give the private key. In the small example, sign a second digest, e₂ = 15, with the same k = 4: s₂ =
6 · (15 + 21) = 216 ≡ 9. An attacker who sees (3, 2) and (3, 9) computes k = (10 − 15)/(2 − 9) = 5/7 = 5 · 10 = 50 ≡ 4,
and then d = (2 · 4 − 10)/3 = −2 · 8 = −16 ≡ 7. Less than reuse is enough:
<!-- src: notes' toy.mjs (node): kk and dd; 7⁻¹ = 10 and 3⁻¹ = 8 modulo 23 --> if k's distribution is biased, even by a few bits,
lattice methods recover d from enough signatures. The history of deployed ECDSA failures is mostly the history of bad
random number generators.

**RFC 6979** (<https://www.rfc-editor.org/rfc/rfc6979>) removes the random generator from the nonce: k is derived from
the private key and the message digest by HMAC_DRBG, so equal inputs give the same k and different messages give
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

k′ is empty for RFC 6979's deterministic signatures. Its §3.6 allows **additional data** k′ mixed into steps d and f.
With random k′ the signature is **hedged**: if the random generator works, k is random; if it fails, k is still RFC
6979's, unpredictable to anyone without d. Randomness also defends against fault attacks, where an attacker who can make
the signer err while signing the same message twice exploits the repeated deterministic k. BytesCrypto's default
signature is hedged: `signature(for:)` draws 32 random bytes as four 64-bit values from the system's generator
(`ECPrivateKeyCore.freshAdditionalData`) and passes them as k′.

A worked example from RFC 6979 A.2.5 (P-256, SHA-256, message "sample", private key x =
`C9AFA9D845BA75166B5C215767B1D6934E50C3DB36E89B127B8A622B120F6721`):

```text
k = A6E3C57DD01ABE90086538398355DD4C3B17AA873382B0F24D6129493D8AAD60
r = EFD48B2AACB6A8FD1140DD9CD45E81D69D2C877B56AAF991C34D0EA84EAF3716
s = F7CB1C942D657C41D436C7A1B6E29F65F3E900DBB9AFF4064DC4AB2F843ACDA8
```

Our tests check these with every hash and both messages of A.2.5 and A.2.6, and the figure in §6.4 recomputes r
from k. <!-- src: Bytes/Tests/BytesCryptoTests/ECDSASigningTests.swift, `p256Examples` (SHA-256, "sample") and `p256Key` -->

**What the API exposes.** Every form that cannot give the key away is public; the two that can are `package`
(on `P256`):

| Method | Nonce | Access |
|---|---|---|
| `signature(for:)` | RFC 6979 hedged with 32 fresh random bytes | public |
| `signature(for:additionalData:)` | RFC 6979 with the caller's k′; empty k′ gives RFC 6979's own signatures | public |
| `signature(digest:hashedWith:additionalData:)` | RFC 6979 over a digest made with hash `H` | public |
| `signature(digest:nonce:)` | a nonce the caller chooses (known-answer and timing tests) | `package` |
| `deterministicNonces(digest:hashedWith:count:)` | RFC 6979's nonce sequence itself (tests of the retry path) | `package` |

Signing runs inside `withDataIndependentTiming`, nonce generation included (`ECPrivateKeyCore.signature(e:nonces:)`);
k·G is the comb, k⁻¹ is a constant-time safegcd, and the range checks are retries. A candidate k of n or more is
rejected with probability about 2⁻³² on P-256 ((2²⁵⁶ − n)/2²⁵⁶, n being about 2²⁵⁶ − 2²²⁴) and about 2⁻¹⁹⁴ on P-384; r
or s of 0 has
probability about 1/n. A retry depends only on HMAC output, so it reveals only that it happened. <!-- src: Bytes/Sources/BytesCrypto/ECDSASigning.swift header; arithmetic on P-256's and P-384's n (ECCurve.swift, `P256OrderModulus`, `P384OrderModulus`); Bytes/Tests/BytesCryptoTests/ECDSASigningTests.swift, the retry test's comment ("it's 1 − 2⁻³² likely") --> The APIs with examples are
[Fast, Safe Cryptography in Swift, §2.5](CRYPTO-OPTIMIZATION.md#25-elliptic-curves-p256-and-p384); how verification and signing are made fast is
[Fast, Safe Cryptography in Swift, §3.10](CRYPTO-OPTIMIZATION.md#310-ecdsa-verification-and-signing).

### 6.8 Curve25519 and X25519

**X25519** ([RFC 7748](https://www.rfc-editor.org/rfc/rfc7748)) is key agreement on a curve of another shape, designed
so that the simple implementation is also the fast and constant-time one. BytesCrypto's type is `X25519`.

**The curve.** A **Montgomery curve** has the equation v² = u³ + A·u² + u over GF(p). **Curve25519** takes p = 2²⁵⁵ − 19
and A = 486662. Its points form a group of 8·L elements, where L = 2²⁵² + 27742317777372353535851937790883648493 is
prime, and the base point is the one with u = 9, of order L. The **cofactor**, the group's order divided by the base
point's, is 8, not 1 as for the NIST curves ([§6.1](#61-the-group-law)).
<!-- src: RFC 7748 §4.1 -->

**u alone is enough.** A point and its negative share their u. Since k·(−P) = −(k·P), the u of k·P depends only on the u
of P. So X25519 never computes v: a public key is one u coordinate, 32 bytes little-endian, and the shared secret is the
u of a·b·G. There is no square root and no on-curve check, because any 32 bytes are accepted as a u.
<!-- src: RFC 7748 §5; Bytes/Sources/BytesCrypto/X25519.swift PublicKey doc comment ("Any 32 bytes are one") -->

**The ladder.** To compute k·P from u, keep two points, m·P and (m + 1)·P, which always differ by P. Read k's bits from
the top. Each bit turns the pair into one for 2m or 2m + 1: one of the two is doubled, and the two are added. This is
the **Montgomery ladder**. Doubling and this addition, **differential addition** (adding two points whose difference is
known), both need only u. A u is kept as a ratio X/Z, as in [§6.3](#63-coordinates-affine-projective-jacobian), with Z =
0 for ∞:

```text
from (x₂ : z₂) = m·P, (x₃ : z₃) = (m + 1)·P, and u = u(P), with a24 = (A − 2)/4 = 121665:
  A = x₂ + z₂     B = x₂ − z₂     C = x₃ + z₃     D = x₃ − z₃
  2m·P:        x = A²·B²           z = E·(A² + a24·E)      where E = A² − B²
  (2m + 1)·P:  x = (D·A + C·B)²    z = u·(D·A − C·B)²
```

The formulas shown double m·P; for the other bit, A² and B² come from (m + 1)·P. Which of the two is doubled is chosen
by a mask, never a branch, and every one of the 255 steps does the same work. BytesCrypto does not swap the two points
as the RFC's pseudocode does: the sum only changes sign, which its square removes, so the bit just selects what is
doubled.
<!-- src: RFC 7748 §5 (the ladder and a24); Bytes/Sources/BytesCrypto/X25519.swift ladder and its doc comment -->

**Clamping.** Before use, five bits of the 32-byte private key are fixed: the lowest three are cleared, bit 255 is
cleared, and bit 254 is set. The cleared low bits make the scalar a multiple of 8, the cofactor. The set top bit puts
every scalar at the same length, so a ladder that started at the highest set bit would still take the same number of
steps.
<!-- src: RFC 7748 §5 (decodeScalar25519); Bytes/Sources/BytesCrypto/X25519.swift clamped -->

**The cofactor and the all-zero check.** Besides the subgroup of order L there are a few points of **small order**, 1,
2, 4, or 8. An attacker can send one as a public key. Because the scalar is a multiple of 8, it takes every such point
to ∞, whose u comes out as 0, so nothing about the private key leaks. But the "shared secret" is then all zeros whatever
the key, so BytesCrypto checks for that and throws (RFC 7748 §6.1 allows the check, and TLS 1.3 requires it, RFC 8446
§7.4.2).
<!-- src: Bytes/Sources/BytesCrypto/X25519.swift sharedSecret(with:) and its Throws -->

**A small example.** v² = u³ + 76u² + u over GF(101) has 88 = 8 · 11 points (after rescaling v), a cofactor of 8 like
Curve25519's. The point with u = 24 has order 11, and a24 = (76 − 2)/4 = 69 (mod 101). The scalar 40 = `101000` in
binary is a toy clamped scalar: a multiple of 8 with its top bit set.

<!-- viz: cf-ladder -->
The ladder for k = 40 from u = 24, on v² = u³ + 76u² + u over GF(101):

| Bit | m after the bit | u of m·P | u of (m + 1)·P |
|---:|---:|---:|---:|
| start | 0 | ∞ | 24 |
| 1 | 1 | 24 | 47 |
| 0 | 2 | 47 | 79 |
| 1 | 5 | 22 | 22 |
| 0 | 10 | 24 | ∞ |
| 0 | 20 | 47 | 24 |
| 0 | 40 | 56 | 79 |

The result is u(40·P) = 56, which is also u(7·P), since 40 ≡ 7 (mod 11). Passing through ∞ needs no special case. As a
key exchange with a second private scalar, 64: the public values are u(40·P) = 56 and u(64·P) = 47, and each side
reaches the shared u = 79, as 40 · 47 and as 64 · 56. The point u = 0 has order 2, and the ladder takes it to 0.
<!-- /viz -->
<!-- src: work/cf-new.mjs "toy 101": the Edwards form −x² + y² = 1 + 12x²y² has 88 points, A = 76 by u = (1 + y)/(1 − y), B = 23 a square; the ladder table and shared values computed there -->

**Public keys from the other curve's table.** The ladder works for any u. For the base point there is something faster.
Curve25519 is the same group as a twisted Edwards curve ([§6.9](#69-edwards-curves-and-ed25519)), through

```text
u = (1 + y)/(1 − y)
```

and Ed25519's base point, with y = 4/5, maps to u = (1 + 4/5)/(1 − 4/5) = 9. So a public key is k times Ed25519's base
point, computed with that curve's comb, and then converted to u. BytesCrypto reduces the clamped scalar mod L first,
which changes nothing for a point of order L. A public key takes 15,800 cycles this way, where the ladder of a shared
secret takes 62,900.
<!-- src: CryptoComparison/RESULTS.md "2026-12-31, evening: every row on the final code", raw rows X25519 public key from private 15,843,327 and shared secret 62,914,559 cycles a thousand (M3 Ultra) -->
<!-- src: RFC 7748 §4.1 (the birational maps); Bytes/Sources/BytesCrypto/X25519.swift multiplyBase; 9 = the image of 4/5 checked in work/cf-new.mjs -->

**The field.** p = 2²⁵⁵ − 19 is chosen for speed: 2²⁵⁵ ≡ 19 (mod p), so whatever a product has above bit 255 is
multiplied by 19 and added back at the bottom. BytesCrypto holds an element in four 64-bit limbs, where 2²⁵⁶ ≡ 38, and
needs no Montgomery form.
<!-- src: Bytes/Sources/BytesCrypto/Curve25519Field.swift header, reduce and foldTop -->

The APIs are [Fast, Safe Cryptography in Swift, §2.14](CRYPTO-OPTIMIZATION.md#214-x25519-and-ed25519), and the
techniques [§3.15](CRYPTO-OPTIMIZATION.md#315-x25519-and-ed25519).

### 6.9 Edwards curves and Ed25519

**Ed25519** ([RFC 8032](https://www.rfc-editor.org/rfc/rfc8032); FIPS 186-5 also approves it) is a signature scheme on
**edwards25519**, a **twisted Edwards curve** over the same field:

```text
−x² + y² = 1 + d·x²·y²        d = −121665/121666 (mod p)
```

It is the same group as Curve25519's in other coordinates, with the same order 8·L, and its base point B has y = 4/5.
<!-- src: RFC 8032 §5.1; RFC 7748 §4.1 -->

**Complete addition.** One formula adds any two points:

```text
x₃ = (x₁·y₂ + y₁·x₂) / (1 + d·x₁·x₂·y₁·y₂)
y₃ = (y₁·y₂ + x₁·x₂) / (1 − d·x₁·x₂·y₁·y₂)
```

The identity is the ordinary point (0, 1), and the negative of (x, y) is (−x, y). The denominators are never zero,
because −1 is a square mod p and d is not. So doubling, adding a point to its negative, and adding the identity need no
special case, unlike the formulas of [§6.1](#61-the-group-law): the law is **complete**, and code that has nothing to
branch on leaks nothing. BytesCrypto works in **extended coordinates** (X : Y : Z : T), with x = X/Z, y = Y/Z, and
T = X·Y/Z, so that no addition divides.
<!-- src: RFC 8032 §5.1.4; Bytes/Sources/BytesCrypto/Ed25519.swift header ("complete on this curve (−1 is a square, d isn't)"), EdwardsPoint -->

On the toy curve −x² + y² = 1 + 12x²y² over GF(101), the Edwards form of the example in
[§6.8](#68-curve25519-and-x25519), the point B = (28, 9) has order 11. Adding B to itself with the formula gives
2B = (25, 22), and adding B to that gives 3B = (99, 54): the same formula both times. The map u = (1 + y)/(1 − y) takes
B's y = 9 to u = 24, the base point there.
<!-- src: work/cf-new.mjs "toy 101" -->

**Keys and signing.** The private key is a 32-byte **seed**. SHA-512 of the seed gives 64 bytes: the first half, clamped
as X25519's scalar is, is the secret scalar s; the second half is a **prefix** used only to make nonces. The public key
is A = s·B, **encoded** as y in 32 bytes with the low bit of x in the top bit. To sign a message M:

```text
r = SHA-512(prefix ‖ M) mod L          the nonce
R = r·B
k = SHA-512(R ‖ A ‖ M) mod L           the challenge
S = (r + k·s) mod L
signature = R ‖ S                      64 bytes
```

To verify, check that S < L, compute k the same way, and accept if S·B − k·A encodes to the signature's R. It works
because S·B = r·B + k·s·B = R + k·A. BytesCrypto checks that equation as it stands, without multiplying both sides by
the cofactor, which RFC 8032 §5.1.7 allows.
<!-- src: RFC 8032 §5.1.5–§5.1.7; Bytes/Sources/BytesCrypto/Ed25519.swift PrivateKey.init(seed:), signature(for:), challenge, isValidSignature ("without the cofactor") -->

**The comb on this curve.** Signing multiplies B by the nonce, and making a key multiplies it by s, both secret, so both
use the signed comb of [§6.4](#64-scalar-multiplication) (`Ed25519.multiplyBase`): 256 digits of +1 and −1 in 13 blocks,
51 additions, and 3 doublings. Two things are simpler than on NIST's curves. An even scalar is made odd by adding L,
which is odd and changes nothing, because L·B is the identity; on the toy curve, where the order is 11, 4B is 15B, and
15 = 8 + 4 + 2 + 1. And since the addition has no special cases, there is nothing to prove about which points can meet.
Each entry is read under masks while the addition of the one before it is still running: the reading uses the vector
units and the addition the multipliers, so the two hardly disturb each other. A signature of 64 bytes takes 17,400
cycles, and checking one 64,100.
<!-- src: Bytes/Sources/BytesCrypto/Ed25519.swift multiplyBase(by:comb:), combShape (doc comments); CryptoComparison/RESULTS.md "2026-12-31, evening: every row on the final code", raw rows Ed25519 sign 64 B 17,448,959 and verify 64 B 64,061,439 cycles a thousand (M3 Ultra) -->

On the toy curve, with s ≡ 7, A = 7B = (78, 24). Take a nonce r = 4, so R = 4B = (23, 24), and pretend the hash gives
k = 5. Then S = (4 + 5 · 7) mod 11 = 6, and 6B = (84, 58) equals R + 5A.
<!-- src: work/cf-new.mjs "toy 101"; r and k are made up -->

**A deterministic nonce.** Ed25519's signature has no random input: one key and one message always give one signature.
The nonce has the property [§6.7](#67-ecdsa-and-its-nonces) asks for: it is secret, because the prefix is, and it
differs between messages, because the message is hashed into it. It is the same idea as RFC 6979's, built into the
scheme from the start and with a simpler construction, and since r comes from 512 bits reduced mod L it has no usable
bias. The price is the one §6.7 names: an attacker who can inject a fault while the same message is signed again gets
two different S for one r. BytesCrypto hedges its ECDSA nonces with random bytes, but Ed25519's signature is the
standard's deterministic one.
<!-- src: RFC 8032 §5.1.6; Ed25519.swift signature(for:) doc comment ("deterministic"); FIPS 186-5 §7 -->

The APIs are [Fast, Safe Cryptography in Swift, §2.14](CRYPTO-OPTIMIZATION.md#214-x25519-and-ed25519), and the
techniques [§3.15](CRYPTO-OPTIMIZATION.md#315-x25519-and-ed25519).

### 6.10 P-521

**P-521** (secp521r1) is the largest of NIST's prime curves: the same short Weierstrass form with a = −3 as
[§6.2](#62-p-256-and-p-384)'s two, prime order n, cofactor 1, and ECDSA with SHA-512. A coordinate or scalar is 66
bytes. Everything in §6.1 to §6.7 applies; what differs is the arithmetic. BytesCrypto's type is `P521`.
<!-- src: Bytes/Sources/BytesCrypto/P521.swift header and P521 doc comment; SP 800-186 -->

**The prime is 2⁵²¹ − 1**, a **Mersenne prime**: all 521 bits are ones. Then 2⁵²¹ ≡ 1 (mod p), so a product split at bit
521 into h·2⁵²¹ + l is congruent to h + l. Reduction is a shift and an add, with no multiplication by the modulus and no
Montgomery form. With the small Mersenne prime 2¹³ − 1 = 8191:

```text
5000 · 7000 = 35,000,000 = 4272 · 2¹³ + 3776
4272 + 3776 = 8048 = 35,000,000 mod 8191
```
<!-- src: work/cf-new.mjs "mersenne" -->

**The limbs.** 521 bits would fill nine 64-bit words with 55 bits to spare in the last. BytesCrypto instead holds an
element in nine limbs of 58 bits, the top one 57, which is 8 · 58 + 57 = 521. The six spare bits of each word take the
carries of an addition without passing them on at once, and a product of two limbs is small enough that a whole column
of nine can be summed in 128 bits. A column that falls past the ninth limb has weight 2^(58·9) = 2⁵²² ≡ 2 times its
place nine limbs lower, so it is folded back doubled, before any carry. A product is 81 limb multiplications, a square 45.
<!-- src: Bytes/Sources/BytesCrypto/P521Field.swift header, * and squared -->

The scalars mod n have no such shape, and run in Montgomery form on nine 64-bit limbs
([§2.3](#23-montgomery-form)). One case differs in scalar multiplication too: n ≡ 9 (mod 32), so unlike P-256 and P-384
the last window's addition can be a doubling ([§6.3](#63-coordinates-affine-projective-jacobian)); the doubling is
computed and selected there. The generator has a comb of 520 digits, one fewer than n has bits
([§6.4](#64-scalar-multiplication)).
<!-- src: P521Field.swift header (scalars); P521.swift header ("n ≡ 9 mod 32"); n mod 32 = 9 checked in work/cf-new.mjs -->

The APIs are [Fast, Safe Cryptography in Swift, §2.15](CRYPTO-OPTIMIZATION.md#215-p-521), and the techniques
[§3.16](CRYPTO-OPTIMIZATION.md#316-p-521-nine-limbs-of-58-bits).

## 7. RSA, HPKE, certificates, and TLS 1.3

The primitives of sections 3 to 6 meet in larger pieces: RSA signatures, hybrid public-key encryption, certificates, the
TLS 1.3 key schedule and record layer, and a key encapsulation mechanism that quantum computers are not known to break.
Each is described here only as far as BytesCrypto implements it. HPKE is base mode over P-256; certificates are parsed
and their signatures checked, but chains are not validated; TLS 1.3 is the key schedule and the record layer, without
the handshake messages. The arithmetic is that of [§2](#2-arithmetic-groups-fields-limbs-and-montgomery), the hashes and
KDFs are those of [§5](#5-hashes-macs-and-key-derivation), and the curves those of [§6](#6-elliptic-curves).

### 7.1 RSA

Multiplying two primes is quick: 61 · 53 = 3233. Finding the 61 and the 53 in 3233 takes some trying, and with primes of
300 digits nobody can do it. That is the one-way street under RSA.

**RSA** (Rivest, Shamir, Adleman) works in the integers modulo n = p·q, the product of two large secret primes. Its
**public exponent** e and **private exponent** d satisfy e·d ≡ 1 (mod φ(n)), where φ(n) = (p − 1)(q − 1) counts the
residues that have inverses ([§2.1](#21-modular-arithmetic-groups-and-fields)). Euler's theorem then makes the two
exponentiations undo each other: for any m below n, (mᵈ)ᵉ = m^(e·d) ≡ m (mod n) (for m sharing a factor with n too, by
the Chinese remainder theorem). A **signature** on m is s = mᵈ mod n, which only the holder of d can compute; anyone
holding the **public key** (n, e) checks it by computing sᵉ mod n and comparing with m. Computing d from (n, e) is as
hard as factoring n, and no way to take e-th roots mod n without d is known.

The textbook toy: p = 61, q = 53, so n = 3233 and φ(n) = 60 · 52 = 3120. With e = 17, d = 2753, since 17 · 2753 = 46,801 =
15 · 3120 + 1. Signing m = 65 gives s = 65²⁷⁵³ mod 3233 = 588, and verification computes 588¹⁷ mod 3233 = 65.
<!-- src: probes/cf-c/vectors.mjs (node, BigInt): n, φ, e·d mod φ = 1, 65^2753 mod 3233 = 588, 588^17 mod 3233 = 65, 17 · 2753 ≡ 1 (mod 3120) -->

This toy has no padding and is insecure in every way that matters: m is used as it is, so anyone can multiply two
signatures into a third (s₁·s₂ is a signature on m₁·m₂). Real signatures sign an **encoded message** built from the
hash of the message ([§7.2](#72-padding-pkcs-1-v15-and-pss)), and real moduli have 2048 bits or more.

Verification uses only public values: the key, the signature, and the message. So it may run in variable time, branching
on the exponent's bits and on comparisons, and BytesCrypto's does. Signing uses d, so it has to run in constant time
(section 9). BytesCrypto signs and decrypts with moduli of 2048 to 4096 bits (encryption is
[§7.10](#710-rsa-encryption-and-padding-oracles)). To verify, it accepts moduli of 1024 to 4096 bits
(`RSA.PublicKey.minimumModulusBitCount`, `maximumModulusBitCount`) and odd exponents from 3 to 2⁶⁴ − 1
(`RSA.PublicKey.init(modulus:publicExponent:)`). For a certificate's key it goes on to 8192 bits
(`RSA.LargePublicKey`).

**Why e = 65537.** Verification costs one squaring per bit of e below its top bit, plus one multiplication per 1 bit
below the top bit (square-and-multiply, [§2.1](#21-modular-arithmetic-groups-and-fields)). 65537 = 2¹⁶ + 1 has two 1
bits: 16 squarings and 1 multiplication. It is prime, cheap, and what nearly every key uses. `RSAModulus.power` runs
this left to right: the accumulator starts as the base (the exponent's top bit), then each lower bit squares it and, for
a 1, multiplies by the base. The figure's first tab runs it on the toy key.

**Cost.** Verification of s against a key of L limbs (L = 32 for 2048 bits:
`RSALimbs.arithmeticLimbCount`) is:

1. take s into Montgomery form by long division ([§7.3](#73-rsa-in-montgomery-form-and-entering-it-by-division)): one
   row of L products per limb, L² products;
2. raise it to e in Montgomery form: 16 squarings and 1 multiplication for e = 65537 (`RSAModulus.power`);
3. leave Montgomery form by a reduction alone (`RSAModulus.reduce`): L² products.

A Montgomery product of L limbs computes a·b (L² products of 64 × 64 bits) and adds q·n to clear the low half (another
L², [§2.3](#23-montgomery-form)); a square computes each cross product once and doubles it, L(L + 1)/2 for a² plus
the L² of q·n. For 2048 bits that is 16 · 1,552 + 2,048 + 1,024 + 1,024 = 28,928 products of 64 × 64 bits.
<!-- src: product count: 16 squarings × (32·33/2 + 32²) + 2·32² + 32·32 + 32², from RSAModulus.square, multiply, toMontgomery, reduce -->

A 2048-bit PKCS #1 v1.5 verification takes 8.6 µs, where the assembly of AWS-LC and BoringSSL takes 9.4 µs, and a
4096-bit one 31.9 µs against 34.0 µs and 34.6 µs. Signing with 2048 bits takes 347 µs, forty times as long, and there
AWS-LC's 327 µs are faster ([Fast, Safe Cryptography in Swift, §3.11](CRYPTO-OPTIMIZATION.md#311-rsa-verification)).
<!-- src: CryptoComparison/RESULTS.md "2026-12-31, evening: every row on the final code", raw rows RSA-2048 verify PKCS #1 v1.5 SHA-256 (Bytes 8,601.6 µs a thousand, AWS-LC 9,363.5, BoringSSL 9,404.4), RSA-4096 verify (31,883; AWS-LC 34,013; BoringSSL 34,603), RSA-2048 sign PKCS #1 v1.5 (346.9 µs; AWS-LC 327.4); M3 Ultra -->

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

The way to check this encoding matters. A verifier that decrypts and then *parses* EM (find `00 01`, skip `FF`s, read
the DER, take the digest) must decide what to do with a missing `NULL`, a BER length, or bytes after the digest, and
every lenient choice is room for a forgery: bytes the verifier ignores are bytes a forger can choose. BytesCrypto does
the opposite: it *builds* the EM the digest would give and compares it with sᵉ mod n limb by limb
(`RSA.PublicKey.isValidSignature(_:digest:digestAlgorithm:)`). Nothing in the decrypted block is parsed, so no variant
is accepted, including DigestInfo without its `NULL`, which Wycheproof calls "acceptable" and BytesCrypto rejects.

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
that reduces forging to inverting RSA (in the random-oracle model); v1.5 has none, though no practical attack on its
signatures is known when they are verified strictly. The parameters (message hash, MGF1's hash, salt length) travel
separately as `RSA.PSSParameters`, read from a certificate or given by the caller; RFC 8017 recommends MGF1 over the
message's hash and a salt as long as the digest, which is `PSSParameters`' default.
<!-- src: Bytes/Sources/BytesCrypto/RSAPSS.swift (isValidPSSSignature: emBits = modulusBitCount − 1, emLength, the top-bit mask, MGF1 counter loop, PS zeros, 0x01, M′ with eight zero bytes); RFC 8017 §9.1, §9.1.2, §B.2.1; checked in probes/cf-c/vectors.mjs on a node RSA-2048 PSS signature (trailer BC, PS 190 bytes then 01, H = SHA-256(00×8 ‖ mHash ‖ salt)) -->

A key can also restrict itself. A public key whose algorithm identifier is `id-RSASSA-PSS` instead of `rsaEncryption`
(RFC 4055 [§1.2](https://www.rfc-editor.org/rfc/rfc4055#section-1.2)) may verify PSS signatures only, and if it carries
parameters, only with those (a longer salt allowed: §3.3). BytesCrypto records both (`isPSSOnly`, `pssParameters`) and
refuses everything else: a v1.5 signature under such a key fails, and so does a PSS signature with other hashes. A key's
algorithm identifier is a restriction. Equality of keys includes the restriction, so pinning a key by `==`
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

Checking a 2048-bit signature takes 17 multiplications modulo n. Each makes a product of 4096 bits, and a plain
remainder would divide it by n every time. In Montgomery form none of the 17 divides. One division is left, on the way
in, and this section ends with how to do it fast.

`RSAModulus<let limbs: Int>` does RSA's arithmetic in Montgomery form ([§2.3](#23-montgomery-form)) on 16, 24,
32, 48, or 64 limbs of 64 bits; a modulus of another size runs in the next size up, its top limbs zero. Its product
(`RSAModulus.multiply`) is CIOS, two limbs of b a pass, in blocks of four limbs: each window of 16 products holds a
four-limb sum in registers while the rows of a and of n land in it, and the multipliers chosen in a pass's first window
make its two low limbs zero ([§2.2](#22-big-integers-as-limbs)). Squares (`RSAModulus.square`) compute each
cross product aᵢaⱼ once, double the sum while adding the diagonal, then reduce; `RSAModulus.reduce` is that reduction
alone. Everything lives in one stack array of six blocks of L limbs (`RSAModulus.withWorkspace`); nothing allocates.
<!-- src: Bytes/Sources/BytesCrypto/RSA.swift RSAModulus doc comment, multiply, square -->

**Entering Montgomery form.** The exponentiation needs s̄ = s·R mod n, R = 2^(64L). The usual way is one Montgomery
product with R² mod n: REDC(s · R²) = s·R mod n. But R² mod n depends on the key and costs real work to compute:
computing it when a key is parsed would cost about a third of a verification, and a certificate chain or an archive uses
each key once, so that cost counts in full. BoringSSL computes it at a key's first verification and caches it in the
key.

`RSAModulus.toMontgomery` computes s·R mod n directly, by **long division**: L times, multiply x by 2⁶⁴ and reduce
mod n. On a toy with 8-bit limbs (n = 3233, two limbs, R = 2¹⁶) and x = 588:

```text
step 1:  588 · 2⁸ = 150,528 = 46 · 3233 + 1,810        quotient digit 46
step 2: 1810 · 2⁸ = 463,360 = 143 · 3233 + 1,041      quotient digit 143
         so 588 · 2¹⁶ mod 3233 = 1,041
```
<!-- src: probes/cf-c/vectors.mjs (46, 1810; 143, 1041; 588·65536 mod 3233 = 1041) -->

Each step needs one quotient digit: the (m + 1)-limb value x·2⁶⁴ divided by the m-limb modulus, the digit estimated from
the top three limbs. ARM64's `udiv` divides 64 bits by 64; there is no 128-by-64 division. `RSAModulus.divide` estimates
the digit from the top two limbs with **Möller and Granlund's algorithm 4** ("Improved division by invariant integers",
IEEE Transactions on Computers, 2011): n is first shifted left until its top bit is set (**normalized**), and its top
limb's **reciprocal** ⌊(2¹²⁸ − 1)/d⌋ − 2⁶⁴, computed once, turns every division by d into two multiplications and a few
corrections. Knuth's step D3 then compares the estimate against the third limb and lowers it (at most twice) while it is
too big, which leaves it at most one too big. The step subtracts q̂·n′ from x·2⁶⁴ in one pass, and when that went
negative (q̂ was one too big after all) adds n′ back. The add-back is rare: Knuth puts its probability near 2/b for a
base b, about 2 in 2⁶⁴ steps here, for random input. A test that only used random input would never reach it, so our
tests use Hacker's Delight's divmnu case, whose normalized top limbs reach it every time; removing the add-back makes
that test fail.

Parsing a key takes 0.10 to 0.11 µs (2048 to 4096 bits), about half of BoringSSL's 0.19 to 0.20 µs. Parsing a key and
checking one signature with it, which is what a certificate chain needs, takes 0.80 to 0.84 of BoringSSL's cycles.
<!-- src: CryptoComparison/RESULTS.md "2026-12-31, evening: every row on the final code", raw rows RSA-2048, -3072, -4096 public key parse (Bytes 95.9, 102.6, 111.9 ns; BoringSSL 191.5, 202.8, 195.6) and parse and verify PKCS #1 v1.5 SHA-256 (0.802, 0.831, 0.843 by cycles); M3 Ultra -->
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 4, RSA (baseline cmp-phase4-rsa-division)" (M1 Max): public key parse before 6.4 / 13 / 22 µs, Bytes 0.124 / 0.133 / 0.145, ratio 0.42 / 0.44 / 0.45; "parse-and-verify, the common case, is within 7–12% of BoringSSL"; Bytes/Sources/BytesCrypto/RSA.swift RSAModulus.toMontgomery (m significant limbs; the D3 loop `while !rOverflowed`) and divide doc comments; the add-back's probability: Knuth, The Art of Computer Programming, vol. 2, §4.3.1 (Algorithm D and its analysis), not opened for this document; LESSONS.md "Constructed inputs reach 'rare' branches" says "about once in 2⁶⁴ steps" -->

Leaving Montgomery form needs no product at all: REDC of x̄ alone is x̄·R⁻¹ = x, a Montgomery product with 1 without its
row of products (`RSAModulus.reduce`).

### 7.4 HPKE (RFC 9180), base mode

You have somebody's public key and want to send them a large file that only they can read. Public-key methods can't do
that alone. RSA encrypts a few hundred bytes at a time, and a curve doesn't encrypt at all: it lets two sides agree on a
secret. The answer is always a mixture. Use the public key once, to get a secret to the other side, and encrypt the file
with a fast cipher under that secret. Everybody who needed this invented their own mixture, often with small mistakes.
**Hybrid public-key encryption** (**HPKE**, [RFC 9180](https://www.rfc-editor.org/rfc/rfc9180)) is the standard one. It
has three parts:

- a **KEM** (key encapsulation mechanism) makes a new secret, and with it an **encapsulated key**, `enc`, from which
  only the recipient can recover that secret;
- a **KDF** (key derivation function) makes the cipher's key and its first nonce from the secret;
- an **AEAD**, a cipher with a tag, encrypts the messages.

Each part can be chosen from a list. BytesCrypto has one KEM, built on the curve P-256, one KDF, HKDF-SHA256, and three
ciphers: AES-GCM with 128 or 256 bits, and ChaCha20-Poly1305. It implements the **base mode**, in which the recipient
doesn't learn who the sender is. Anybody can encrypt to a public key.
<!-- src: Bytes/Sources/BytesCrypto/HPKE.swift (header; HPKE.AEAD raw values; kemIdentifier 0x0010, kdfIdentifier 0x0001); RFC 9180 §7.1, §7.2, §7.3 -->

**Getting a secret across.** On a curve, two sides that know each other's public key can compute the same secret value,
each with its own private key (ECDH, [§6.6](#66-ecdh)). Here only the recipient has a key. So the sender makes a pair of
its own for this one occasion, computes the common value *dh*, and sends its new public key along as `enc`, 65 bytes.
The recipient computes the same *dh* from `enc`. Both then turn it into a shared secret, with HKDF ([§5.4](#54-hkdf)):

```text
eae_prk       = LabeledExtract("", "eae_prk", dh)
shared_secret = LabeledExpand(eae_prk, "shared_secret", enc ‖ pkR, 32)

LabeledExtract(salt, label, ikm)   = HKDF-Extract(salt, "HPKE-v1" ‖ suite_id ‖ label ‖ ikm)
LabeledExpand(prk, label, info, L) = HKDF-Expand(prk, I2OSP(L, 2) ‖ "HPKE-v1" ‖ suite_id ‖ label ‖ info, L)
```

What are the texts in quotation marks for? They are **labels**. Several values are derived from one secret, and each has
to be independent of the others. A label in the input makes sure that a value derived for one purpose can't be passed
off as one for another. `suite_id` names the three algorithms and does the same between combinations of them.

**From the secret to keys.** The **key schedule** derives everything that the cipher needs. The caller can add `info`, a
text that both sides know, such as the name of the application. If the two don't agree on it, nothing decrypts:

```text
key_schedule_context = 00 ‖ LabeledExtract("", "psk_id_hash", "") ‖ LabeledExtract("", "info_hash", info)
secret      = LabeledExtract(shared_secret, "secret", "")
key         = LabeledExpand(secret, "key", key_schedule_context, Nk)          16 or 32 bytes
base_nonce  = LabeledExpand(secret, "base_nonce", key_schedule_context, 12)
exporter    = LabeledExpand(secret, "exp", key_schedule_context, 32)
nonce of message i = base_nonce ⊕ i                                         i big-endian in the last bytes
```
<!-- src: Bytes/Sources/BytesCrypto/HPKE.swift HPKE.Context.init (psk_id_hash, info_hash, secret, key, base_nonce, exp), kemSharedSecret (eae_prk, shared_secret, kem_context = enc ‖ pkRm), Suite; Bytes/Sources/BytesCrypto/AEAD.swift perMessageNonce; RFC 9180 §4, §4.1, §5.1, §5.2 -->

**Messages are numbered.** One `enc` is good for many messages. Each needs its own nonce, a number that is never used
twice with one key, and the last line gives it: the message's number, XORed into the first nonce. Nobody sends the
number, so the recipient has to open the messages in the order in which they were sealed. If one turns out to be forged,
the count doesn't move. Otherwise anybody could put the two sides out of step with one false message.

A program can break this by accident. If the sender's state is copied, both copies use the same number for different
messages, and with these ciphers that reveals the messages
([§1.2](#12-confidentiality-block-ciphers-stream-ciphers-modes)). In Swift such a mistake can be ruled out.
`HPKE.Sender` and `HPKE.Recipient` are noncopyable types (`~Copyable`), so a copy doesn't compile.

The picture shows two messages on their way. Look at what is sent, in the two arrows: once the
sender's new public key, and then only ciphertext with its tag.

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

You have probably used HPKE without knowing it. Apple's encrypted system images (`.dmg.aea`) are encrypted with a random
key, and that key is stored beside them, sealed to a public key in just this way. Whoever gets the private key can open
the image.
<!-- src: Bytes/Sources/BytesCrypto/HPKE.swift header; HPKETests.rfc9180Vectors -->

### 7.5 DER, PEM, and X.509

A public key, a signature, and a certificate have to be written down so that every program reads them the same way. Here
that matters more than in other formats, because a signature covers *bytes*. If one certificate could be written in two
ways, two programs could disagree about what was signed. So this format has one property that JSON, for example, lacks:
every value has exactly one correct encoding.

The language in which the structures are described is **ASN.1**, and the encoding is **DER** (Distinguished Encoding
Rules, [ITU-T X.690](https://www.itu.int/rec/T-REC-X.690) §8 and §10). In DER every element has three parts: a tag that
says what it is, a length, and the value.

- **The tag** is one byte. Three of its bits say where the tag is defined and whether the value consists of elements
  itself, and the other five are a number. You meet `0x30` most, a SEQUENCE of elements. `0x02` is an INTEGER, `0x03` a
  BIT STRING, `0x04` an OCTET STRING (plain bytes), `0x05` NULL, and `0x06` an OBJECT IDENTIFIER. `0xA0` and its
  neighbors mark fields that may be missing.
- **The length** is one byte if it is less than 128. Otherwise the first byte is `0x80` plus the number of bytes that
  follow, and those are the length. The shortest form is required: a length of 69 may not be written with two bytes.
- **The value** depends on the type. An **INTEGER** has its most significant byte first, in as few bytes as possible.
  Its top bit is the sign, so a positive number that begins with a large byte gets a `00` in front. A **BIT STRING**
  begins with the number of bits in its last byte that don't count. An **OBJECT IDENTIFIER** is the name of an algorithm
  or a field, a path of numbers in a worldwide tree, such as `1.2.840.10045.2.1` for "a public key on a curve", and is
  written in seven bytes: `2A 86 48 CE 3D 02 01`.

**Why a reader has to be strict.** DER is the strict form of an older, more generous encoding, BER, in which lengths may
be written in several ways. It is tempting to accept both. But then an attacker can change the bytes of a signed
document without changing what one program reads, and perhaps change what another one does. So BytesCrypto's reader
refuses every form that DER doesn't allow: a length or an integer that could be shorter, an element that is longer than
what contains it, bytes left over at the end, a negative number where only a positive one makes sense. It copies
nothing. An element is a place in the input, so reading allocates no memory.
<!-- src: Bytes/Sources/BytesCrypto/ASN1DER.swift (header; ASN1Element.parseHeader: identifier & 0x1F != 0x1F, lengthByteCount 1…4, "Shortest form: no leading zero byte, and the long form only from 128"; ASN1ObjectIdentifier.validate); Bytes/Sources/BytesCrypto/DER.swift (readASN1UnsignedInteger: checkInteger then first & 0x80 == 0; readASN1BitString allowingUnusedBits false); Bytes/Sources/BytesCrypto/ASN1DER.swift readASN1(_:_:) (`try contents.expectEnd()`, "``BytesError/trailingData`` if `body` leaves contents unread"); Bytes/Sources/BytesCrypto/X509Certificate.swift X509Layout.checkInteger; X.690 §8.1.2, §8.1.3, §8.3.2, §10.1 -->

**An example: a signature.** An ECDSA signature ([§6.7](#67-ecdsa-and-its-nonces)) is two numbers, r and s, so in DER it
is a SEQUENCE of two INTEGERs. This one is the first in Wycheproof's collection of test cases for P-256:

```text
30 45                                  SEQUENCE, 69 bytes
   02 21 00 B2 92 A6 … 70 B3 4A        INTEGER r, 33 bytes: 00, then 32 bytes starting B2 (top bit set)
   02 20 01 77 E6 04 … F8 9A 62 E2     INTEGER s, 32 bytes starting 01 (no 00 needed)
```

Both numbers have 32 bytes, but r begins with `B2`, whose top bit is set. Without the `00` in front it would be a
negative number. A public key has the same building blocks: a SEQUENCE with the algorithm's two names and a BIT STRING
with the point on the curve, 91 bytes for P-256.

The figure reads this signature element by element, and then three forgeries from the same collection. Each has one
mistake that a generous reader would overlook:

- **Test 8** writes the length 69 as `81 45`, in two bytes where one is enough.
- **Test 84** puts one more `00` in front of r than it needs.
- **Test 6** leaves out the `00` in front of s. What remains is a correct way to write a *negative* number, and s can't
  be negative.
<!-- src: TestData/wycheproof/ecdsa_secp256r1_sha256_test.json (tcId 1 valid "pseudorandom signature"; tcId 8 "length of sequence [r, s] uses long form encoding", BerEncodedSignature; tcId 84 "prepending 0's to r"; tcId 6 "Legacy: ASN encoding of s misses leading 0", MissingZero; group 0's publicKeyDer); the reader's verdicts: probes/cf-c/figure-logic.mjs running viz/cf-c.js's readDER; Bytes/Tests/BytesCryptoTests/ECCTests.swift runs this file (ECDSAVectors.p256) -->

<!-- viz: cf-der -->
Wycheproof P-256 ECDSA test 1, read strictly (offsets in bytes):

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

**PEM** ([RFC 7468](https://www.rfc-editor.org/rfc/rfc7468)) is DER for places that take only text, such as an email or
a configuration file: Base64 between two lines, `-----BEGIN CERTIFICATE-----` and `-----END CERTIFICATE-----`. Here too
there is more than one way to write something. The last character of Base64 has bits that stand for nothing, so "TR=="
and "TQ==" are the same byte to a generous decoder. Ours refuses the first, in which those bits aren't zero.

**Certificates.** A public key alone doesn't say whose it is. A **certificate** is a statement about that, signed by
somebody whom you trust or who is trusted by somebody else in turn: "this key belongs to this name, from this day to
that". The format is **X.509** ([RFC 5280](https://www.rfc-editor.org/rfc/rfc5280) §4.1), and it is DER again. A
certificate has three parts, of which the first is the statement, and the last is the signature over the first:

```text
Certificate  ::= SEQUENCE { tbsCertificate, signatureAlgorithm, signatureValue BIT STRING }
TBSCertificate ::= SEQUENCE { version [0] EXPLICIT DEFAULT v1, serialNumber, signature, issuer, validity,
                              subject, subjectPublicKeyInfo, issuerUniqueID [1], subjectUniqueID [2], extensions [3] }
```

"TBS" stands for "to be signed". The signature covers the bytes of that part as they are, so a program that checks it
must keep them, and not write them again from what it has read. The algorithm is named twice, inside and outside of the
signed part, and both must agree, or an attacker could change the outer one. `X509Certificate` reads everything in one
pass and gives you views of the input:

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

The reader is as strict here as with every DER: one form for each value, no extension twice, no default value written
out. There is one rule that it doesn't check, the order in which the members of a SET have to be written.

**Checking a certificate** is more than checking its signature. `isSigned(by:)` answers the one question whether this
certificate was signed with that key, for RSA, the curves, and Ed25519. But a correct signature by a stranger is worth
nothing. Is the signer allowed to sign certificates? Is the name the one you wanted to talk to? Is the date right? And
who vouches for the signer? That leads to a chain of certificates, which has to end in one that you trust already. For a
TLS server, BytesTLS's `CertificateVerifier` builds this chain and asks all of these questions. One question it asks
only if you tell it to: whether a certificate has been withdrawn.
<!-- src: Bytes/Sources/BytesCrypto/X509Certificate.swift isSigned(by:) (doc comment and body: RSA.DigestAlgorithm(signatureAlgorithm:), NULL-or-absent parameters per RFC 4055, rsassaPSS with maskDigestAlgorithm == digestAlgorithm and SHA-256/384/512 only, ecdsaWithSHA256/384/512 with prime256v1, secp384r1, or secp521r1, ed25519); BytesTLS/CertificateVerifier.swift doc comment -->

**Revocation.** A certificate is good until its `notAfter`, unless its issuer withdraws it earlier, for example because
the private key leaked. Withdrawing it is **revocation**, and the certificate itself can't say that it happened: the
news has to come in a second signed statement. There are two kinds.

A **certificate revocation list** (**CRL**, [RFC 5280](https://www.rfc-editor.org/rfc/rfc5280) §5) is one DER document
from a CA: its name, when the list was made (`thisUpdate`), when the next one is due (`nextUpdate`), and the serial
number of every certificate it has revoked, each with a date and perhaps a reason. The signature covers that whole body,
the TBSCertList, so nobody can add an entry, drop one, or change a date. A valid signature from the right key proves
that the issuer published exactly this list. A serial number on it is revoked. A serial number that is missing was not
revoked when the list was made, which says nothing about what happened since. An old list's signature stays valid, so
the dates have to be checked as well.

An **OCSP response** ([RFC 6960](https://www.rfc-editor.org/rfc/rfc6960)) answers about particular certificates instead
of listing all the revoked ones. It names each by its serial number and by hashes of the issuer's name and key, and says
**good**, **revoked**, or **unknown**, with its own `thisUpdate` and `nextUpdate`. The signature covers the response
data, those statements included, and is made by the issuer or by a certificate the issuer has made a responder; the
outer status that says whether there is an answer at all is not signed. A good statement proves that the responder
vouched for that certificate as of `thisUpdate`. It can be shown again later, even after the certificate has been
revoked, so its dates have to be checked too. A TLS server can send such a response with its certificate, which is
called **stapling** ([RFC 6066](https://www.rfc-editor.org/rfc/rfc6066) §8), so that the client does not have to ask
anyone.
<!-- src: RFC 5280 §5.1; RFC 6960 §4.2; RFC 6066 §8 -->

**What BytesTLS checks.** Both checks are off unless you turn them on, and neither fetches anything from the network.

- **Lists.** You give the verifier the lists that you have (`CertificateVerifier.revocationLists`). Then it wants one
  for every certificate of the chain below the root: signed by the issuer, valid today, and without that certificate's
  number on it. If one is missing or too old, the chain is refused.
- **A stapled response.** You ask for it when you connect (`TLSClientConfiguration.requestsCertificateStatus`), and
  after `verify` you call `verifyStatus`, which `verify` doesn't do for you. It accepts only the answer "good", about
  the server's own certificate, from its issuer or somebody that the issuer has named, and not older than four days.

There is nothing in between. Once you ask for a check, no answer is as bad as a wrong one. Many programs go on when they
get no answer, and then an attacker only has to block it. And if you don't ask, nobody checks.
<!-- src: BytesTLS/RevocationLists.swift (RevocationLists doc comment and checking); BytesTLS/CertificateVerifier.swift revocationLists; BytesTLS/TLSClientHandshake.swift requestsCertificateStatus; BytesTLS/CertificateStatus.swift verifyStatus, statusTimeTolerance, maximumStatusAge; BytesCrypto/X509RevocationList.swift; BytesCrypto/OCSPResponse.swift -->

If you use the two types for lists and responses yourself (`X509RevocationList`, `OCSPResponse`), remember that their
`isSigned(by:)` checks a signature and nothing else, as with certificates.
<!-- src: X509RevocationList.swift doc comments on the type and lookUp; OCSPResponse.swift -->

**Files with private keys** are usually encrypted with a password. There are two common forms. One is a PEM text, which
`PrivateKeyPEM` reads, whichever of the three usual structures is inside. The other is a **PKCS #12** file (`.p12` or
`.pfx`, [RFC 7292](https://www.rfc-editor.org/rfc/rfc7292)), a container for a key and its certificates, and `PKCS12`
reads that. In both the password is turned into a key with many thousand rounds of hashing ([§5.5](#55-pbkdf2)). The
file says how many, so a file from an enemy could ask for a year of work, and both types have a limit. What they return
is secret, and it is for you to erase when you are done. A PKCS #12 file can carry a tag over its contents, made with
the password. It is checked if it is there, and a file without one is accepted.

Older files are encrypted with **triple DES** or **RC2**, two ciphers of the last century, sometimes with a key of only
40 bits. macOS's Keychain Access still writes them. BytesCrypto can decrypt them, so that you can read such a file, and
doesn't offer them for anything else. A key of 40 bits can be found by trying all. For something new, use `AESGCM` or
`ChaCha20Poly1305`.
<!-- src: PrivateKeyPEM.swift decode, decrypt; PKCS12.swift init (MAC checked only when present), clearPrivateKeys; PasswordEncryption.swift header, Password.spend (ten million iterations), deriveKey (scrypt limits); LegacyCiphers.swift header -->

### 7.6 TLS 1.3: the key schedule and the record layer

A browser and a server that have never met want to talk so that nobody else can listen. TLS 1.3 ([RFC
8446](https://www.rfc-editor.org/rfc/rfc8446)) does that in two parts. In the **handshake** the two agree on a secret,
with a key exchange on a curve, and the server proves who it is with a certificate. Then the **record layer** cuts the
data into records and encrypts each. Between the two stands the subject of this section: how one agreed secret becomes
the several keys that a connection needs, and how a record is protected with them. BytesCrypto has these parts. The
handshake, with its messages and certificates, is in the module BytesTLS, at the end of this section.
<!-- src: TLSTests.rfc8448KeySchedule, rfc8448Records -->

**Why one secret isn't enough.** Each direction needs its own key, or a message could be sent back to its sender as if
it were an answer. The handshake needs other keys than the data after it. And when a long connection changes its key,
the new one must not reveal the old. So all keys are derived, in a fixed order that is called the **key schedule**. It
uses the two functions of HKDF ([§5.4](#54-hkdf)). *Extract* mixes new secret material into what is there, and *Expand*
makes as many bytes as one wants from the result, for a purpose that a label names:

```text
HKDF-Expand-Label(Secret, Label, Context, Length) = HKDF-Expand(Secret, HkdfLabel, Length)
HkdfLabel = uint16 Length ‖ uint8 len ‖ "tls13 " + Label ‖ uint8 len ‖ Context
Derive-Secret(Secret, Label, Messages) = HKDF-Expand-Label(Secret, Label, Transcript-Hash(Messages), Hash.length)
```
<!-- src: RFC 8446 §7.1; Bytes/Sources/BytesCrypto/TLS.swift TLSSecret.expandLabel (HkdfLabel: UInt16 length, label length, "tls13 " + label, context length, context; 514 bytes at most), derive(_:transcriptHash:) -->

The *transcript hash* in the last line is a hash of all handshake messages so far. With it in the keys, the two sides
get the same keys only if they have seen the same messages. If somebody in the middle has changed one, nothing decrypts.

The whole schedule is a ladder with three secrets, drawn from top to bottom. What enters on the way down is a key from
an earlier connection, if there is one (the **PSK**, pre-shared key), and the secret from the key exchange, "(EC)DHE".
What leaves to the sides are the keys, with "c" for the client's and "s" for the server's:

```mermaid
flowchart TD
    PSK["PSK, or 0"] --> ES["Early Secret = Extract(0, PSK)"]
    ES --> EARLY["c e traffic (early data)"]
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

You can check your own code against the first rung, since it is the same for every connection without a PSK. The input
is 32 zero bytes, and the early secret is `33ad0a1c607ec03b09e6cd9893680ce210adf300aa1f2660e1b22e10f170f92a`. All the
others are in [RFC 8448](https://www.rfc-editor.org/rfc/rfc8448), a complete connection written down byte for byte.

In code, `TLSKeySchedule` is one rung of the ladder at a time. You make it with the PSK or without,
`addSharedSecret(_:)` takes the step to the handshake secret, `finishHandshakeSecrets()` the next, and
`secret(_:transcriptHash:)` gives the secret for a label from where you stand. Each of those becomes a cipher's key and
a first nonce of 12 bytes, the **IV** (initialization vector). And for a **key update** in the middle of a connection,
the next secret is derived from the current one in the same way, which can't be done backward.
<!-- src: TestData/rfc8448/rfc8448.txt §3 ("derive secret for handshake "tls13 derived": PRK 33 ad 0a 1c …", "extract secret "handshake": salt 6f 26 15 a1 …"); probes/cf-c/vectors.mjs (HMAC-SHA256 of 32 zero bytes keyed with 32 zero bytes; HKDF-Expand-Label "derived" with SHA-256("")); Bytes/Sources/BytesCrypto/TLS.swift TLSKeySchedule, TLSTrafficKeys, TLSSecret.updated -->

**The record.** The data is cut into pieces of at most 2¹⁴ bytes. A byte that says what it is (data, a handshake
message, or an alert) is appended, and then zeros, if the sender wants to hide how long the piece is. All of that is
encrypted. What can be seen from outside is a header of five bytes, which always claims to be ordinary data of an older
version, because some devices on the way refuse what they don't know:

```text
header (additional data) = 17 03 03 ‖ length          type application_data, legacy version 0x0303
inner plaintext          = content ‖ content type ‖ 00 … 00
nonce                    = IV ⊕ sequence number      the 64-bit sequence big-endian in the IV's last 8 bytes
record                   = header ‖ AEAD(inner plaintext) ‖ tag
```

The nonce is the record's number, XORed into the IV. With the IV `00 01 02 … 0B`, record 1 has the nonce `00 01 … 09 0A
0A`. Records are never numbered on the wire, since TCP delivers them in order. If one is lost or repeated by an
attacker, the numbers don't fit and its tag is wrong.

Everything depends on no number being used twice with one key, and there is a place where that can go wrong without
being noticed: an encoder that is reset for a new stream and starts counting again with the old key. In BytesCrypto, a
reset throws away what is buffered and lets the count go on.

Once its number is known, a record depends on no other. So several cores can encrypt one connection's records at the
same time ([Fast, Safe Cryptography in Swift, §6.6](CRYPTO-OPTIMIZATION.md#66-tls-records-and-scrypt)).
<!-- src: Bytes/Sources/BytesCrypto/TLSRecord.swift TLSRecordProtection.seal (header [23, 0x03, 0x03, length], content, type, padding zeros, nonce from sequence), open (strip zeros back to the type), TLSRecordSealer.reset() doc comment; Bytes/Sources/BytesCrypto/AEAD.swift perMessageNonce; nonce example computed in probes/cf-c/vectors.mjs; RFC 8446 §5.2, §5.3 -->

**How long a key lasts.** AES works on blocks of 16 bytes, and the more blocks are encrypted with one key, the better
the ciphertext can be told from random bytes. RFC 8446 §5.5 therefore allows 2^24.5 full records with one key for
AES-GCM, which is 23,726,566, about 390 GB. That is a lot for a web page, and five minutes of a connection with 10
Gbit/s. ChaCha20-Poly1305 has no such limit in practice. Given the connection's secret, our record layer updates the key
itself shortly before it gets there, in the middle of a stream, and the receiver sees only one more small record.
<!-- src: 23,726,566 × 16,384 bytes = 388.7 GB; ÷ 1.25 GB/s = 311 s -->
<!-- src: Bytes/Sources/BytesCrypto/TLS.swift TLSCipherSuite.recordLimit (23_726_566, "⌊2^24.5⌋"; UInt64.max for ChaCha20-Poly1305); Bytes/Sources/BytesCrypto/TLSRecord.swift needsKeyUpdate (sequence ≥ recordLimit − 1), sealRecord, seal (guard sequence < recordLimit else internalError); RFC 8446 §5.5; ⌊2^24.5⌋ = 23,726,566 checked in probes/cf-c/vectors.mjs -->

**The client, and its shortcuts.** BytesTLS's `TLSClientConnection` is a complete client made from these parts. Like the
record layer it does no input or output of its own: you give it the bytes that arrived, and it gives you those to send.
Two of its abilities save time, and each has a price that you should know.

**Resumption.** A handshake with a certificate costs the server a signature, and the client a chain to check. At the end
of it the server can send a **ticket**, and with that a later connection starts from the key of the earlier one (the PSK
above) without any certificate. So nobody checks the certificate again. If it has expired or been withdrawn since, you
won't notice, unless you look at the chain that is stored with the ticket before you use it. A stapled statement about
revocation isn't sent again either, so where you rely on one, don't resume. Use each ticket once, or an observer can
tell that two connections come from the same client.

**Early data.** With a ticket, the client can send its first request together with its first message, before the server
has answered at all (**0-RTT**, zero round trips). Whoever records that message can send it again, and the server may
act on it twice. So it is for requests that are harmless to repeat, such as fetching a page, and it is off unless you
ask for it.
<!-- src: BytesTLS/TLSClientIdentity.swift doc comment; TLSSessionTicket.swift doc comment; TLSEarlyData.swift header comment; TLSClientHandshake.swift requestsTickets, offersEarlyData; TLS12ClientConnection.swift; RFC 8446 appendix C.4 (client tracking prevention) -->

**What a stolen key opens.** Suppose somebody records a connection today and steals a key next year. **Forward secrecy**
means that this doesn't help them. A full handshake has it, since the secret comes from keys that both sides made for
this one connection and have thrown away. With resumption it depends on the version:

- **TLS 1.3** mixes a new key exchange into the resumed connection. Whoever gets the ticket's key can read the early
  data, and nothing more. A ticket is good for seven days at most.
- **TLS 1.2** does no new key exchange. Every resumed connection has keys from the same **master secret**, and whoever
  gets that, perhaps from the server, can read them all. BytesTLS resumes such a session for a day at most, and only if
  it has an extension that ties the secret to its handshake ([RFC 7627](https://www.rfc-editor.org/rfc/rfc7627)).
<!-- src: BytesTLS/TLSSessionTicket.swift header comment, maximumLifetime, isExpired; TLSClientHandshake.swift pskKeyExchangeModes; BytesTLS/TLS12Resumption.swift header comment, resume12, keepSession12, TLS12Session.maximumLifetime (86400) and usualLifetime (7200) -->

Both shortcuts also exist over QUIC, which takes its secrets from the same schedule and protects packets in its own way
([§7.9](#79-quic-packet-and-header-protection)).
<!-- src: BytesTLS/TLSEarlyData.swift (TLSEarlyData.init, "c e traffic"; earlySecret); BytesQUIC/EarlyData.swift startEarlyData, refuseEarlyData; BytesQUIC/PacketSpace.swift setSendKeys; BytesCrypto/QUICPacketProtection.swift ("quic key", "quic hp"); BytesQUIC/Sending.swift (LongType.zeroRTT) -->

### 7.7 RSA signing and the Chinese remainder theorem

**Signing** is s = mᵈ mod n, where m is the encoded message of [§7.2](#72-padding-pkcs-1-v15-and-pss) and d the private
exponent. BytesCrypto signs with PKCS #1 v1.5 and PSS (`RSA.PrivateKey`), PSS with a random salt. d is about as long as
n, so this is thousands of multiplications of full size, where verification with e = 65537 needs 17.
<!-- src: Bytes/Sources/BytesCrypto/RSASigning.swift header and PrivateKey; RFC 8017 §8.1.1, §8.2.1 -->

**The Chinese remainder theorem** (CRT) says that a number below p·q is fixed by its remainders mod p and mod q. So the
signer, who knows the primes, computes the two remainders separately and puts them together (RFC 8017 §5.2.1):

```text
dp = d mod (p − 1),  dq = d mod (q − 1),  qInv = q⁻¹ mod p        (stored in the key)
sp = m^dp mod p
sq = m^dq mod q
h  = qInv · (sp − sq) mod p
s  = sq + q·h
```

Each half works on numbers half as long, so one multiplication costs a quarter, and with an exponent half as long, so
there are half as many. Two halves at an eighth each make the whole about four times as fast. With the toy key of
[§7.1](#71-rsa), signing m = 65: dp = 2753 mod 60 = 53, dq = 2753 mod 52 = 49, qInv = 38, sp = 39, sq = 5,
h = 38 · (39 − 5) mod 61 = 11, and s = 5 + 53 · 11 = 588, as before.
<!-- src: RFC 8017 §5.2.1; RSASigning.swift RSAModulus.crt; numbers computed in work/cf-new.mjs "crt" -->

**The fault attack and the check.** CRT has a sharp edge. Suppose a hardware fault or a bug makes one half wrong, say sq
is 6 where it should be 5. The result s′ = 1808 is still right mod p and wrong mod q, so s′ᵉ − m is divisible by p and
not by q, and anyone who sees s′ and m computes

```text
gcd(1808¹⁷ mod 3233 − 65, 3233) = gcd(1342, 3233) = 61 = p
```

One faulty signature factors the key (Boneh, DeMillo, and Lipton, 1997). So before returning s, BytesCrypto raises it to
e, compares with m, and throws away a signature that does not match. The check costs one verification, which is small
next to the signing.
<!-- src: RSASigning.swift header ("so that a fault in the arithmetic (Boneh, DeMillo, and Lipton's attack on CRT) can't leak a prime") and sign; Boneh, DeMillo, Lipton, "On the Importance of Checking Cryptographic Protocols for Faults", EUROCRYPT 1997; numbers in work/cf-new.mjs "fault" -->

**Windows read by masks.** The exponents dp and dq are secret, so square-and-multiply, which multiplies only on 1 bits,
is out. Each half uses a **fixed window** of 5 bits ([§6.4](#64-scalar-multiplication)): a table of the base's powers 0
to 31, then for every window five squarings and one product. The windows cover every bit the prime's limbs hold, not
just the bits of the exponent, so the count does not depend on the key's value; and the wanted power is read by visiting
all 32 entries under masks ([§9.2](#92-techniques)). The Montgomery steps are those of
[§7.3](#73-rsa-in-montgomery-form-and-entering-it-by-division) in a constant-time form. There is no **blinding**
(multiplying the input by a random value so that the exponentiation works on numbers the attacker does not know): the
defense is only that nothing branches on or indexes by a secret.
<!-- src: RSASigning.swift header and privatePower -->

**The final subtraction.** A Montgomery step computes t = (a·b + m·p)/R, where R = 2^(64L) for L limbs and m < R.
Usually a and b are below p, t is below 2p, and one subtraction of p brings it below p. Inside signing's exponentiation
BytesCrypto asks for less: a result below R that is congruent to t. The argument in the source is that for a and b below
R, t < R + p; so p is subtracted, under a mask, only when t has a bit above its L limbs, and either way the result is
below R and can be the next operand. An independent review derived this bound separately and tested it at the bounds
with no differences from another big-integer implementation. It remains a written argument with tests, not a
machine-checked proof. The last step takes the value out of Montgomery form, (y + m·p)/R with y below R, which is at
most p; one more masked subtraction, after a comparison that does not branch, makes it less than p.
<!-- src: RSA.swift, RSALimbs.Finish (withinLimbs); RSASigning.swift, privatePower's comments; RSA.swift finishConstantTime -->

The APIs are [Fast, Safe Cryptography in Swift, §2.6](CRYPTO-OPTIMIZATION.md#26-rsa-and-rsa-pss), and the techniques
[§3.18](CRYPTO-OPTIMIZATION.md#318-rsa-signing).

### 7.8 ML-KEM: key encapsulation on lattices

A large enough quantum computer would compute discrete logarithms and factor, which ends ECDH, ECDSA, and RSA.
**ML-KEM** ([FIPS 203](https://csrc.nist.gov/pubs/fips/203/final)) replaces key agreement with a problem no quantum
algorithm is known to solve. BytesCrypto implements one of its sizes, `MLKEM768`.
<!-- src: Bytes/Sources/BytesCrypto/MLKEM.swift header -->

**A KEM** (key encapsulation mechanism) has three operations. **Key generation** makes a public and a private key.
**Encapsulation** takes a public key and returns a fresh random shared secret together with a **ciphertext**.
**Decapsulation** takes the private key and the ciphertext and returns the same secret. It is not Diffie–Hellman: the
two sides do not contribute symmetric key pairs; one side makes the secret and wraps it for the other. HPKE's DHKEM
([§7.4](#74-hpke-rfc-9180-base-mode)) is a KEM built from ECDH.

**Learning with errors.** Take a public random matrix A and a secret vector s of numbers modulo q, and publish
t = A·s. Anyone can recover s from A and t by Gaussian elimination. Now publish t = A·s + e, where e is a secret vector
of small random errors. The equations are each slightly wrong, elimination magnifies the errors into nonsense, and no
efficient way to find s is known: that is **learning with errors** (LWE). **Module** LWE makes each entry of A, s, and e
a polynomial instead of a number, which packs many equations into little space.

**Encrypting a bit**, with numbers instead of polynomials and q = 97:

```text
A = [13 58; 71 29],  s = (1, −1),  e = (1, 0)
t = A·s + e = (53, 42)                          the public key, with A

the sender picks small y = (1, 1), e₁ = (0, 1), e₂ = −1:
u = Aᵀ·y + e₁ = (84, 88)
v = t·y + e₂ + bit · 49                         49 ≈ q/2
  bit 0: v = 94        bit 1: v = 46

the owner of s computes w = v − s·u = v − (84 − 88):
  bit 0: w = 1, near 0      bit 1: w = 50, near q/2
```

It works because v − s·u equals the message term plus e·y + e₂ − s·e₁: products and sums of small numbers, which stay
small. Without s, u and v are just more noisy equations.
<!-- src: work/cf-new.mjs "lwe"; a toy, far too small to be secure -->

**ML-KEM-768's ring.** A polynomial has 256 coefficients modulo q = 3329, and products are taken modulo X²⁵⁶ + 1: a term
that reaches X²⁵⁶ comes back with its sign changed. The matrix is 3 × 3 polynomials, s, e, y, and e₁ are three each, and
each small coefficient, from −2 to 2, is the difference of two bit counts, two bits each. A message is 256 bits, one per
coefficient. The matrix is not sent: the public key carries a 32-byte seed ρ, and each side expands it by SHAKE128
([§5.7](#57-sha-3-and-the-sponge)), dropping the 12-bit values of 3329 or more (**rejection sampling**). BytesCrypto's
private key keeps its expanded matrix, so that decapsulating does not make it again. The noise comes from SHAKE256.
<!-- src: FIPS 203; Bytes/Sources/BytesCrypto/MLKEM.swift Storage; Bytes/Sources/BytesCrypto/MLKEMScheme.swift rank; MLKEMSampling.swift noise (η = 2), reject, matrixPair -->

**The number-theoretic transform** (NTT) is what makes polynomial products cheap. It is the Fourier transform done with
integers mod q: split X²⁵⁶ + 1 into small factors, work modulo each factor separately, and put the results back
together, which is the Chinese remainder theorem again. A tiny version with q = 17 and X⁴ + 1: since 4² = 16 ≡ −1,

```text
X⁴ + 1 = (X² − 4)·(X² + 4)        (mod 17)

a = 1 + 2X + 3X² + 4X³,  b = 5 + 6X + 7X² + 8X³

transform: replace X² by 4, and by −4
  a → (13 + X,      6 + 3X)
  b → (16 + 4X,    11 + 8X)
multiply pair by pair, each a small product
  (13 + X)(16 + 4X)   mod X² − 4  =  3
  (6 + 3X)(11 + 8X)   mod X² + 4  =  4 + 13X
transform back
  a·b mod X⁴ + 1  =  12 + 15X + 2X² + 9X³
```

The same result comes from the 16 products of the schoolbook method. ML-KEM's q has a 256th root of unity, 17, so
X²⁵⁶ + 1 splits into 128 factors of degree 2; the transform takes seven layers, and a product in the transformed form is
128 small ones. Keys and the matrix stay transformed.
<!-- src: FIPS 203 §4.3 (algorithms 9–12); Bytes/Sources/BytesCrypto/MLKEMRing.swift transform, product ("modulo X² − ζ"), MLKEMTables.swift header (17); toy product computed both ways in work/cf-new.mjs "ntt" -->

**Compression.** A ciphertext's coefficients do not need all 12 bits, because decryption tolerates noise. Compression to
d bits is round(2^d·x / q) mod 2^d, and decompression round(q·y / 2^d): 1234 becomes 380 in 10 bits and comes back as
1235, or 6 in 4 bits and comes back as 1248. ML-KEM-768 keeps 10 bits of u and 4 of v. Decoding a message bit is the
same operation with d = 1: it asks whether w is nearer q/2 than 0. On secret values the division by q must not be a
division instruction, whose time can depend on the value, so BytesCrypto multiplies by a constant and corrects with
masks. The sizes follow: a public key is 3 · 384 + 32 = 1184 bytes and a ciphertext 3 · 320 + 128 = 1088.
<!-- src: FIPS 203 §4.2.1; MLKEMRing.swift header, compressedLarge, compressedSmall; MLKEM.swift publicKeyByteCount, ciphertextByteCount; values in work/cf-new.mjs "cmp" -->

**The Fujisaki-Okamoto transform.** The encryption above is secure only against someone who watches. An attacker who may
submit altered ciphertexts and see how the owner reacts can learn s piece by piece. The cure is to make encryption
deterministic and check it. Encapsulation picks a random message m and derives from it, and from the public key's hash,
both the shared secret and all the randomness of the encryption:

```text
encapsulate:  (K, coins) = SHA3-512(m ‖ H(public key))          H = SHA3-256
              c = Encrypt(public key, m, coins)                 the secret is K

decapsulate:  m′ = Decrypt(private key, c)
              (K′, coins′) = SHA3-512(m′ ‖ H(public key))
              c′ = Encrypt(public key, m′, coins′)              encrypted again
              secret = K′ if c′ = c, else SHAKE256(z ‖ c)
```

A ciphertext that was not made honestly does not re-encrypt to itself. Decapsulation then does not report an error: it
returns a secret derived from z, 32 random bytes kept in the private key, and the ciphertext. This is **implicit
rejection**: the attacker cannot tell the two cases apart, and whatever is encrypted under that secret simply fails.
BytesCrypto compares all of both ciphertexts and chooses the secret with a mask.
<!-- src: FIPS 203 §6 and §7 (algorithms 16–21); MLKEMScheme.swift encapsulate, decapsulate, differenceMask, select; MLKEM.swift decapsulate doc comment -->

**The hybrid in TLS.** ML-KEM is newer than the curves, so TLS uses both at once. In the group `X25519MLKEM768`, the
client sends an ML-KEM public key followed by an X25519 public key, 1184 + 32 bytes. The server answers with an ML-KEM
ciphertext followed by its X25519 key, 1088 + 32 bytes. The shared secret fed to TLS's key schedule
([§7.6](#76-tls-13-the-key-schedule-and-the-record-layer)) is the ML-KEM secret followed by the X25519 one, 64 bytes, so
an attacker has to break both. BytesTLS may send the same X25519 key as a share of its own, for servers without the
hybrid.
<!-- src: Bytes/Sources/BytesTLS/TLSKeyShares.swift appendPublicKey (ML-KEM's key, then X25519's); TLSClientHandshake.swift sharedSecret (ciphertext then key; SharedSecret(encapsulated, secret)) and the initializer's shares; TLSMessages.swift x25519MLKEM768 = 0x11EC -->

The APIs are [Fast, Safe Cryptography in Swift, §2.16](CRYPTO-OPTIMIZATION.md#216-ml-kem-768), and the techniques
[§3.17](CRYPTO-OPTIMIZATION.md#317-ml-kem-768).

### 7.9 QUIC packet and header protection

TLS relies on TCP to deliver everything in order. **QUIC** ([RFC 9000](https://www.rfc-editor.org/rfc/rfc9000)), the
protocol under HTTP/3, sends UDP packets, which may be lost or overtake each other. It still takes its handshake and its
secrets from TLS 1.3 ([§7.6](#76-tls-13-the-key-schedule-and-the-record-layer)). But a packet has to be decrypted when
it arrives, whatever happened to those before it. So each is encrypted for itself ([RFC
9001](https://www.rfc-editor.org/rfc/rfc9001) §5), and there are no records. BytesCrypto implements this, and the client
in BytesQUIC uses it.
<!-- src: RFC 9001 §5; BytesCrypto/QUICPacketProtection.swift header -->

**Encrypting a packet.** As in TLS, the nonce is a number XORed into an IV. In TLS both sides count. Here the number has
to be in the packet, since the receiver can't know how many were lost. To save space only its last 1 to 4 bytes are
sent, and the receiver finds the rest from the highest number it has seen, as you can tell which year "the 3rd of May"
means. The packet's header isn't encrypted, because the network needs to read it. It goes into the tag as **associated
data**, so nobody can change it.
<!-- src: QUICPacketProtection.swift QUICPacketKeys init, nonce, seal, open; BytesQUIC/PacketHeader.swift decodeNumber; RFC 9001 §5.1, §5.3 -->

**Hiding the number.** A number that counts up in plain sight tells an observer a good deal, for instance that two
connections from different networks belong to the same phone. And experience with TCP shows that devices on the way
begin to depend on whatever they can read, until nobody can change it any more. So the packet number is masked, and with
it a few bits of the first byte. This is called **header protection**, and is done after the packet is encrypted.

It needs a mask that is different for each packet and that the receiver can compute *before* it knows the packet's
number. The ciphertext itself provides it. Sixteen bytes of it, the **sample**, are encrypted with a key that is made
for this purpose only, with AES or ChaCha20 as the connection uses. The first bytes of the result are the mask. The
receiver does the same with the same sample and XORs the mask away. First it gets the first byte, which says how long
the number is, and then the number.
<!-- src: RFC 9001 §5.4; QUICPacketProtection.swift QUICHeaderProtection.mask(sample:); BytesQUIC/Receiving.swift openPacket; BytesQUIC/Sending.swift finishPacket -->

**The first packets** are sent before there is a secret. They are encrypted all the same, with a key that is derived
from the **connection ID**, a number that the client has chosen and that stands in the packet. Anybody who sees the
packet can compute that key. This is **not secrecy**. It catches packets that were damaged, and those from somebody who
has only guessed that a connection is being made and hasn't seen its first packet.

A busy server can answer the first packet with a **Retry**: come again, and bring this token, so that I know your
address is real. That answer has a tag for the same purpose, with a key that is printed in the RFC.
<!-- src: RFC 9001 §5.2; QUICPacketProtection.swift QUICInitialProtection.secrets; BytesQUIC/Receiving.swift receiveRetry -->
<!-- src: RFC 9001 §5.8; QUICPacketProtection.swift retryTag; BytesQUIC/Receiving.swift receiveRetry (tag compared in constant time, one Retry) -->

**A new key on the way.** As in TLS, the next key is derived from the current one. But packets encrypted with the old
key may still be on their way when the first one with the new key arrives, so the receiver has to know which is which.
One bit in the header, the **key phase**, flips with each change, and the old key is kept for a short time.
<!-- src: RFC 9001 §6.1, §6.5; QUICPacketProtection.swift quicUpdated; BytesQUIC/Receiving.swift openWithOtherKeys, updateSendKeys -->

**Two limits.** With AES-GCM, one key may encrypt 2^23 packets, about eight million. BytesQUIC changes the key well
before that. The second limit has to do with forgeries. TLS ends the connection at the first record with a wrong tag.
QUIC can't do that, or anybody could end a connection with one false packet. It drops the packet and goes on, which
gives an attacker one more try each time. So these are counted, and after 2^52 of them with AES-GCM, or 2^36 with
ChaCha20-Poly1305, the connection is closed.
<!-- src: RFC 9001 §6.6; QUICPacketProtection.swift quicConfidentialityLimit, quicIntegrityLimit; BytesQUIC/QUICClientConnection.swift keyUpdateInterval (limit − (1 << 16)); Sending.swift prepareKeys (limit − 16); Receiving.swift countForgery -->

**An example with numbers**, from RFC 9001's appendix A: a client's first packet. The connection ID is
`8394c8f03e515708`. The first block shows the keys that follow from it, and the second how the header is masked. Compare
the lines `header` and `protected`: the packet number 2 has become `7b9aec34`.

```text
initial secret  7db5df06e7a69e432496adedb00851923595221596ae2ae9fb8115c1e9ed0a44
client secret   c00cf151ca5be075ed0ebfb5c80323c42d6b7db67881289af4008f1f6c357aea
key             1f369613dd76d5467730efcbe3b1a22d
iv              fa044b2f42a3fd3b46fb255c
hp              9f50449e04a0e810283a1e9933adedd2

header          c300000001088394c8f03e5157080000449e 00000002    packet number 2, in 4 bytes
nonce           iv ⊕ 2 = fa044b2f42a3fd3b46fb255e
sample          d1b1c98dd7689fb8ec11d242b123dc9b                 first 16 bytes of ciphertext
mask            AES(hp, sample) = 437b9aec36 …
protected       c000000001088394c8f03e5157080000449e 7b9aec34    c3 ⊕ (43 ∧ 0f) = c0
```

The mask is five bytes of AES's output. Its first is used for the packet's first byte, where only the lower four bits
are masked, and the other four for the number.
<!-- src: RFC 9001 appendix A.1 and A.2; every line recomputed with node's crypto and compared: initial secret, client secret, key, iv, hp, sample, mask, protected header; Tests/BytesQUICTests/PacketProtectionTests.swift -->

The API is [Fast, Safe Cryptography in Swift, §2.8](CRYPTO-OPTIMIZATION.md#28-tls-13).

### 7.10 RSA encryption and padding oracles

Encryption runs [§7.1](#71-rsa) the other way round: c = mᵉ mod n with the public key, m = cᵈ mod n with the private
one. As with signatures, the bare operation is insecure. The same message always gives the same c, so an attacker who
can guess m can check the guess, and c · 2ᵉ is an encryption of 2m that the owner would decrypt without noticing
anything. So the message is padded into a block with random bytes first. And decryption has a danger that signing
doesn't: **what it reveals about the padding**.

**RSAES-PKCS1-v1_5** (RFC 8017 §7.2) is the older padding, for a modulus of k bytes:

```text
EM = 00 02 ‖ PS ‖ 00 ‖ M          PS: k − |M| − 3 random bytes, none of them 00 (at least 8)
```

A random block starts with `00 02` about once in 65,536 times. That is often enough for **Bleichenbacher's attack**
(1998). The attacker takes a ciphertext c they want to read, sends c · sᵉ for many values of s, and looks at whether the
owner reports a padding error. Each "no error" says that m · s mod n begins with `00 02`, which confines m to a set of
intervals. Each answer makes them narrower, and after some thousands or millions of questions one number is left: m. The
owner has become an **oracle**, something that answers one yes-or-no question about a secret. The answer needs no error
message: a different response time will do.

**RSAES-OAEP** (RFC 8017 §7.1), *optimal asymmetric encryption padding*, spreads a random seed over the whole block,
with the MGF1 of [§7.2](#72-padding-pkcs-1-v15-and-pss) and a hash of h bytes:

```text
DB         = Hash(label) ‖ PS ‖ 01 ‖ M            PS: zero bytes, so that DB has k − h − 1 bytes
maskedDB   = DB ⊕ MGF1(seed)                      seed: h random bytes
maskedSeed = seed ⊕ MGF1(maskedDB)
EM         = 00 ‖ maskedSeed ‖ maskedDB
```

For a 2048-bit key and SHA-256 that is 1 + 32 + 223 bytes, and at most 223 − 32 − 1 = 190 of message. To undo it, a
receiver needs all of maskedDB to get the seed, and the seed to get DB: change one bit of the ciphertext and all of DB
is noise, whose first 32 bytes match the label's hash with a chance of 2⁻²⁵⁶. An attacker can't make ciphertexts that
are sometimes valid.

One question remains. **Manger's attack** (2001) needs to know only whether the block's *first* byte was 00, and finds m
in about a thousand questions for a 1024-bit key. So a decoder mustn't say which of its checks failed. BytesCrypto's
computes all of them for every ciphertext, combines them into one mask, and throws one error at the end.

**When the padding can't be fixed.** PKCS #1 v1.5 is still used, and there even one uniform error is the oracle. The
remedy is **implicit rejection**: don't report the failure. A wrongly padded ciphertext decrypts to a *synthetic*
message, whose length and bytes come from an HMAC keyed with a hash of the private key, over the ciphertext:

```text
key      = HMAC-SHA256(SHA-256(d), c)
message′ = the last bytes of PRF(key, "message")            how many: from PRF(key, "length")
```

It has to come from the ciphertext and not from a random generator, or asking twice would show the difference. And both
messages are made each time, the real one and the synthetic one, and chosen by a mask, or the time would show it. ML-KEM
does the same for the same reason ([§7.8](#78-ml-kem-key-encapsulation-on-lattices)). `RSA.PrivateKey.decrypt(_:padding:
.pkcs1v15)` works this way and gives the same bytes as OpenSSL, which has done so since version 3.2.

The caller has a part in it: the message that comes back must be treated like any other wrong message. A program that
answers "decryption failed" when it doesn't look right, and something else when it does, has built the oracle again.
<!-- src: RFC 8017 §7.1, §7.2; Bytes/Sources/BytesCrypto/RSAEncryption.swift (decodeOAEP, decodePKCS1, doc comments); draft-irtf-cfrg-rsa-guidance; Bleichenbacher, CRYPTO '98; Manger, CRYPTO 2001 -->

## 8. The hardware: ARMv8's cryptography instructions

Sections 3 to 6 defined the computations; this section is about the machine that runs them. ARMv8 has instructions for
whole steps of AES, GHASH, and SHA, and integer instructions that make big-number arithmetic cheap. For each, this
section says what it computes in the earlier sections' terms, how fast we measured it to be, and which results have to
wait for which others, because that decides how fast an algorithm built on it can go. [Swift to Silicon,
§2.9](FOUNDATIONS.md#29-carry-less-multiply-crc-aes-and-sha-instructions) introduced these instructions; here they get
their cryptographic meaning. Four words are needed throughout. An instruction's **latency** is the number of cycles
until its result can be used, and its **throughput** the number of them that can start in a cycle. Instructions that
each need the result of the one before are a **chain**, and run one after another however wide the processor is. An
**issue slot** is a place for one instruction to start in a cycle. [Swift to Silicon,
§1.1](FOUNDATIONS.md#11-instructions-pipelines-and-issue-width) and
[§1.2](FOUNDATIONS.md#12-latency-throughput-and-dependency-chains) say more about them.

The table has both numbers for the instructions of this section, measured on one performance core of an M3 Ultra:
latency from one chain of copies of an instruction, throughput from 8 to 24 independent chains, whichever was fastest,
and cycles from a chain of scalar `add`s, which take one each. Compare the two columns. Nearly every vector instruction
starts four times a cycle, but its result takes two to four cycles, so a chain of them leaves most of the core unused.

| Instruction | Unit | Latency (cycles) | Throughput (a cycle) |
|---|---|---:|---:|
| `add`, `eor`, `eor3`, `bcax`, `shl`, `zip1`, `uzp1`, `ext`, `rev32` (16 bytes) | vector | 2 | 4 |
| `usra`, `mul.4s`, `umull`, `udot` | vector | 3 | 4 |
| `pmull`, `pmull2` (64 × 64 → 128) | vector | 3 | 4 |
| `aese` / `aesmc` | vector | 2.7 / 2 | 4 / 4 |
| `aese`+`aesmc` pair (fused) | vector | 2.7 a pair | 3.9 pairs |
| `fmla.4s` | vector | 3.7 | 4 |
| `sha256h`, `sha512h`, `sha1c` | vector | 4, 2, 4 | 0.5, 0.5, 0.25 |
| `mul`, `crc32x` | scalar | 3, 3 | 2, 1 |
| `add` (the clock calibration) | scalar | 1 | 8 |
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-19, M1 Max experiments…" › "What the cores can do: instruction and memory measurements (one P core)" (M1 Max; Tools/cpu-probe insn re-run 2026-11-21; latency 32-chain, throughput 16 chains (7 scalar), best of 5; clock 3.209–3.221 GHz from a scalar add chain at 1 cycle; table rows as given) -->

A latency that isn't a whole number is an average over a long chain. The number of chains matters as the table suggests:
with eight of them, `pmull` and the AES pair reach only 2.7 a cycle.
<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/insn.tsv (latency, best per cycle: add.16b 2.01/4.00, eor 2.02/4.00, eor3 2.03/4.00, bcax 2.01/4.00, usra 3.03/4.00, mul.4s 3.01/4.00, umull 3.05/4.00, udot 3.01/4.02, pmull.1q 3.04/4.00 and 2.66 with 8 chains, aese 2.68/4.00, aesmc 2.01/4.01, pair 2.69/3.90 and 2.68 with 8 chains, fmla.4s 3.69/4.00, sha256h 4.05/0.49, sha512h 2.02/0.50, crc32x 3.06/1.00, mul x 2.91/2.05), core-units.tsv (add x, no chain: 7.96 a cycle); sha1c 4.01/0.25: M3-Ultra-2026-11-29/extra/cpu-probe-insn.tsv. Before: Tools/probes/results/M3-Ultra-2026-11-29/insn.tsv (aese 2.67/4.00 at 16 chains, aesmc 2.02/4.01, aese+aesmc pair 2.70/4.00, pmull.1q 3.04 and pmull2.1q 3.02 / 4.00 with 8-chain throughput 2.60 and 2.67, eor3 2.03 and bcax 2.01 / 4.00 with 2.85 and 2.81 at 24 chains, sha256h 4.03/0.50, sha512h 2.00/0.50); extra/cpu-probe-insn.tsv (sha1c 4.01/0.25 as cpu-probe insn measures it, mul 3.01/2.01, crc32x 3.01/1.00; its own clock reading 4.028 GHz); same instruction timings within noise as M3-Ultra-2026-11-20 -->
### 8.1 What the CPU provides, and how code asks

A processor isn't obliged to have instructions for cryptography. ARM defines them as **architecture extensions**, each
with a name, and a processor has an extension or lacks it. If a program executes an instruction that the processor
lacks, it is stopped. So code has to know before it uses one. These are the extensions that matter here:

| Extension | What it brings |
|---|---|
| **FEAT_AES** | `aese`, `aesd`, `aesmc`, `aesimc`: the steps of an AES round |
| **FEAT_PMULL** | `pmull`, `pmull2`: multiplication without carries, 64 by 64 bits |
| **FEAT_SHA1**, **FEAT_SHA256**, **FEAT_SHA512** | several rounds of each hash at once |
| **FEAT_SHA3** | `eor3`, an XOR of three values, and `rax1`, `xar`, and `bcax`, which combine an XOR with a rotation or an AND |
| **FEAT_DIT** | a switch for data independent timing ([§9.3](#93-data-independent-timing)) |

Every Mac with Apple silicon has all of them. ARM describes each instruction in its reference
([AESE](https://developer.arm.com/documentation/ddi0602/latest/SIMD-FP-Instructions/AESE--AES-single-round-encryption-),
[PMULL](https://developer.arm.com/documentation/ddi0602/latest/SIMD-FP-Instructions/PMULL--PMULL2--Polynomial-Multiply-Long-),
[SHA256H](https://developer.arm.com/documentation/ddi0602/latest/SIMD-FP-Instructions/SHA256H--SHA256-hash-update--part-1--),
and the pages beside them).

There are two times at which to ask. A program can ask the system when it **runs**, and choose between two versions of
its code. That costs a test at each use, and the program contains both versions. Or it can decide when it is
**compiled**: the compiler is told for which processor it compiles, and defines a constant for each extension that this
one has (`__ARM_FEATURE_AES`, for instance). BytesCrypto does the second. On a Mac the answer is known, so there is
nothing to test when the program runs, and the version without the instructions isn't even in it. It is there for other
processors, as a build of its own ([Fast, Safe Cryptography in Swift,
§1.3](CRYPTO-OPTIMIZATION.md#13-three-builds-and-the-c-shim)).

Compiling for an iPhone shows the weak side of this. iPhones have had the instructions for SHA-512 since the A13 chip.
But if the oldest device that you compile for is older, the constant isn't defined, and all devices get the slower
version.
<!-- src: Bytes/Sources/CBytesCrypto/include/CBytesCrypto.h (the #if on __aarch64__, __ARM_FEATURE_AES, __ARM_FEATURE_SHA2, !BYTES_PORTABLE; the SHA-512 paragraph); Bytes/Sources/BytesCrypto/AES.swift `AES.finish` and AESGCM.swift `HashSums.fold` (`xor3`); Bytes/Sources/BytesCrypto/AES.swift and SHA.swift (#if HardwareCrypto && arch(arm64) && !Portable) -->

The switch for timing is the exception. It is checked while the program runs, by the system's own function for it.

**How Swift gets at them.** Swift has no functions that stand for single instructions (**intrinsics**), but C has them,
and Swift can call C. So there is a small C header with a function for each instruction, which takes and returns vectors
that Swift knows as `SIMD16<UInt8>` and the like. It is marked to be inlined always, so nothing of the call is left.
Where Swift code says `bytes_aese(state, key)`, the program has one `aese` ([Swift to Silicon,
§2.10](FOUNDATIONS.md#210-reaching-these-from-swift)).

The C code stops there. What belongs to an algorithm is written in Swift: the order of the rounds, the keys for them,
the counter, the last block. An AES round is a Swift function of one line that calls two of these,
`bytes_aesmc(bytes_aese(…))`. Some instructions don't even need that. Write `a ^ b ^ c` for three vectors, and the
compiler itself chooses `eor3`.

### 8.2 AES: `aese`, `aesmc`, and why twelve blocks

`aese` computes AddRoundKey (an XOR with its key operand), then SubBytes and ShiftRows, on one 16-byte block; `aesmc`
computes MixColumns. [§3.3](#33-aes-round-by-round-fips-197s-example) shows why that order makes a round's key
addition belong to the start of the *next* instruction pair: AES-128 is nine `aese`+`aesmc` pairs, then `aese` with the
tenth key, then an XOR with the eleventh. `aesRound`, `bytes_aesmc` of `bytes_aese`, is one full middle round but its
key addition.

**Fusion.** Apple's cores fuse an `aese` with the `aesmc` right after it into one operation: the pair takes 2.7 cycles,
no longer than an `aese` alone, and 3.9 pairs start in a cycle. Fusion needs the two adjacent and on one register
(`aesmc vN, vN` right after `aese vN`). In the compiled loop that encrypts twelve blocks at a time all 108 pairs are
that way.
<!-- src: xcrun objdump of CryptoComparison's release BytesCrypto.o of 2026-12-31 (Xcode 27.3, Swift 6.4.4), AES.counterModeBatches12, the AES-128 loop at 0x177c–0x1bf4: 120 aese, 108 aesmc, 12 eor3, 12 add.16b, 12 ldr, 12 str, 10 scalar. Before: Bytes/Benchmarks/RESULTS.md "What the cores can do" (aese / aesmc 3 / 2; fused pair 3 per pair, 3.7–3.95 pairs; M1 Max); listings/aes-ctr-batches12.txt (Tools/loops BytesCrypto.o 'AES\.counterModeBatches12' --body, release object of BytesCrypto, Xcode 27.3, Swift 6.4.4: loops of 108, 108, 108, 132, 132, 156, 156, 132, 156 aesmc, 1,188 in all; each aesmc follows its aese); Bytes/Benchmarks/RESULTS.md "2026-11-27" ("every aesmc right after its aese (1,188 pairs, checked in the disassembly)") -->

The assembly listings in this document are ARM64 (the instruction set of Apple silicon) in the disassembler's syntax, as
Apple's tools print it. [Swift to Silicon, §3](FOUNDATIONS.md#3-reading-arm64-assembly) is a primer. The
`;` comments here say what each line does in this code.

```asm
; AES.counterModeBatches12 for AES-128: one block of the twelve, the second. v23 is the first block's counter,
; and v19 holds a 1 in the counter's lowest byte. v0–v7, v16, and v17 are the first ten round keys, v18 the last.
; x12 points at the data and x11 at the output.
; Notation: ".16b" after a mnemonic says that the 128-bit register is used as sixteen bytes. "v24, v24" means
; that the result goes back into the register it was read from.
  add.16b   v24, v23, v19      ; this block's counter: one more than the first block's
  …                            ; the other counters
  aese.16b  v24, v0            ; round 1: AddRoundKey(k0), SubBytes, ShiftRows on the counter block
  aesmc.16b v24, v24           ; MixColumns, fused with the aese above
  …                            ; round 1 of the other eleven blocks
  aese.16b  v24, v1            ; round 2, which needs round 1's result
  aesmc.16b v24, v24
  …                            ; and so on, to round 9 (v2–v7, v16)
  ldr       q23, [x12, #0x10]  ; sixteen bytes of data (q23 is v23's name in loads and stores)
  aese.16b  v24, v17           ; round 10: no MixColumns
  eor3.16b  v23, v23, v24, v18 ; data ⊕ keystream ⊕ k10, in one instruction
  str       q23, [x11, #0x10]
```
<!-- src: xcrun objdump of CryptoComparison's release BytesCrypto.o of 2026-12-31 (Xcode 27.3, Swift 6.4.4), AES.counterModeBatches12, 0x177c, 0x17b8, 0x17bc, 0x1b28–0x1b34, abridged -->

**Chains needed = latency × throughput.** One block's ten rounds are a chain: each round waits 2.7 cycles for the last.
Blocks in counter mode are independent ([§3.4](#34-counter-mode-and-its-three-layouts)): no chain runs across blocks. So
the core is busy only if enough chains are in flight to cover the latency: with c chains, at most c ÷ 2.7 pairs can
start each cycle. To reach the 3.9 a cycle that the units can start, it takes 2.7 × 3.9, about 11 chains. Eight chains
can't start more than 8 ÷ 2.7 = 3 a cycle, and measure 2.7. <!-- web -->The figure runs this for any count and any row of the table.<!-- /web -->

Here is what that means for encryption. With eight blocks in flight, 128 bytes take ten rounds of 2.7 cycles and a last
XOR of 2, 29 cycles in all: no more than 4.4 bytes a cycle, whatever else the loop does well. With twelve blocks the
chains no longer set the limit. The units do: nine pairs, the last `aese`, the counter's addition, and the final XOR are
12 vector operations a block, 144 for 192 bytes. Starting them takes 36 cycles at four a cycle, which allows 5.3 bytes a
cycle. BytesCrypto's loop (`counterModeBatches12`) comes close: AES-128-CTR takes 206,600 cycles for 1 MB (2²⁰ bytes),
5.1 bytes a cycle, in 51.7 µs. The next fastest, CommonCrypto's assembly, takes 56.4 µs. With AES-256 it is 71.0 µs
against 71.9 µs. Loops of eight and of twelve blocks, otherwise alike, were only compared on an M1 Max: 85 µs and 70 µs
for that megabyte with AES-128, 120 µs and 90 µs with AES-256. [Fast, Safe Cryptography in Swift,
§3.1](CRYPTO-OPTIMIZATION.md#31-aes-counter-mode-twelve-chains-in-flight) has the loop.
<!-- src: CryptoComparison/RESULTS.md "2026-12-31, evening: every row on the final code", raw rows AES-128-CTR 1 MB (Bytes 206,591 cycles, 51,679 ns; CommonCrypto 220,159, 56,351), AES-256-CTR 1 MB (71,039 and 71,871 ns); M3 Ultra; 10 × 2.69 + 2.02 = 28.9 cycles, 128 ÷ 28.9 = 4.43; 192 ÷ 36 = 5.33 (operations counted in the loop's listing); 1,048,576 ÷ 206,591 = 5.08. The eight- and twelve-block loops: Bytes/Benchmarks/RESULTS.md "What the cores can do" paragraph (eight blocks, about 32 cycles a 128-byte group, 4 bytes a cycle or 12.8 GB/s at 3.21 GHz, measured 12 GB/s at 1 MB; M1 Max) and "2026-11-27: AES-CTR with 12 blocks in flight" (BytesCompression baselines ctr12-old-{1,2} → ctr12-new-{1,2}, p25: AES-128-CTR 85 / 84 → 70 / 69 µs, −18%, 15.1 GB/s; AES-256-CTR 120 → 90 µs, −25%; M1 Max); CryptoComparison/RESULTS.md "2026-11-28: the final run" (baseline cmp-final-optimized, M1 Max, p50), Behind table row "AES-CTR 1 MB" (88 / 129 µs, CommonCrypto 78 / 107, 1.13 / 1.21), BoringSSL's 87 µs from the same baseline; 12.5 vector µops a block in all: Bytes/Benchmarks/RESULTS.md "2026-11-27: AES-CTR with 12 blocks in flight" ("about 12.5 vector µops a block in all"; "37–38 cycles per 192 bytes at four vector µops a cycle"; 12 × 12.5 ÷ 4 = 37.5); 3 × 3.7 = 11.1, 3 × 3.95 = 11.85, 8 ÷ 3 = 2.67: probes/cf-c/vectors.mjs -->

<!-- viz: cf-chains -->
Blocks in flight against fused `aese`+`aesmc` pairs started a cycle (latency 2.7 cycles, at most 3.9 a cycle; M3
Ultra): n ÷ 2.7, capped.

| Blocks in flight | Pairs a cycle, at most |
|---:|---|
| 1 | 0.37 |
| 4 | 1.48 |
| 8 | 2.96 |
| 10 | 3.70 |
| 11 | 3.9 (capped) |
| 12 | 3.9 (capped) |
| 16 | 3.9 (capped) |

Chains needed for each instruction (latency × throughput, arithmetic on the table above): vector `add`/`eor` 8; `pmull`
12; fused AES pair 10.5; `fmla.4s` 14.8; `sha256h` 2; `sha512h` 1; `sha1c` 1; scalar `mul` 6; `crc32x` 3.
<!-- /viz -->

**Registers.** Twelve blocks need their states, the round keys, and the counter's offsets in registers at once. AES-128
has 11 round keys and AES-256 15, so 11 + 12 or 15 + 12 (27) of the 32 vector registers hold keys and states if each
block has its own register: 12 states and 15 keys fit, and nothing has to be kept in memory. The order of the
instructions matters too. The loop applies one round to all twelve blocks before it goes on to the next round, so that
the blocks' chains run side by side as the code is read. Left alone, LLVM puts each block's ten rounds in a row. Then
the processor has to look far ahead to find work that doesn't wait, so empty assembly statements, which produce no
instruction, keep the order.
<!-- src: Bytes/Sources/BytesCrypto/AES.swift batches12 and its comments; CryptoComparison/RESULTS.md "2026-12-23: AES-GCM past the assembly" ("LLVM's scheduler had put each block's ten rounds in a row; empty asm statements … hold the order"); the gate chained-aese in Bytes/codegen-gates.tsv -->

ARM has no instruction for AES's key schedule. `AES.init(key:)` uses `aese` for its bytes and makes a round key at a
time in vector registers ([§3.3](#33-aes-round-by-round-fips-197s-example)).

### 8.3 `pmull` and GHASH

`pmull` multiplies the low 64-bit lanes of two registers **carry-less** (XOR in place of addition,
[§4.2](#42-gf2-and-ghash)) into a 128-bit result; `pmull2` does the same on the high lanes. BytesCrypto wraps them as
`bytes_pmull_low` and `bytes_pmull_high`. Both have 3 cycles of latency and issue four a cycle, the same throughput as a
vector `add` (table above).

One GHASH multiplication X·H in GF(2¹²⁸) ([§4.2](#42-gf2-and-ghash)) takes **four** of them, `pmull` and `pmull2` with a
power of H and with the same power's halves swapped (**three** by Karatsuba's trick, which costs more XORs). The
**reduction** modulo x¹²⁸ + x⁷ + x² + x + 1 takes **two** more, by the constant `0xC2…`. The GHASH block arrives in
GCM's byte order and is reversed within each half by one `rev64`; the powers are stored so that the halves needn't be
swapped. Aggregation ([§4.2](#42-gf2-and-ghash)) needs only one reduction for eight blocks. On Apple's cores a `pmull`
directly followed by an `eor` that overwrites its result is one operation of 3 cycles, the `pmull`'s own latency (found
on an M1 Max).
<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift HashSums.add; CryptoComparison/RESULTS.md "2026-12-23: AES-GCM past the assembly" -->

One block in AES-128's opening loop, two of its four products shown:

```asm
  rev64.16b v29, v29                   ; reverse the bytes in each half (GHASH reads blocks big-endian)
  ldr       q9, [sp, #0xc0]            ; the block's power of H
  pmull.1q  v10, v29, v9               ; a product
  eor.16b   v10, v10, v30              ; and the sum so far, into the product's register: one operation with it
  pmull2.1q v9, v29, v9                ; the upper halves'
  eor.16b   v9, v9, v28
```
<!-- src: Tools/loops --target Bytes BytesCrypto 'AESGCM\.openBatches\(' --body (release, Xcode 27.3, Swift 6.4.4), 2026-12-23; one unrelated load left out -->

**Stitching.** AES-GCM puts eight blocks' AES rounds and the GHASH of another group in one loop body ([Fast, Safe
Cryptography in Swift, §3.2](CRYPTO-OPTIMIZATION.md#32-aes-gcm-stitching-aggregated-ghash-and-the-short-path)). Sealing
encrypts the first two groups alone and then, during each later group's rounds, hashes the group two before it, one
block per round; opening hashes each group's ciphertext while it makes that group's keystream. The blocks enter the sums
in the order 1 to 7, then 0, so that the running hash, which rides on block 0, joins last and the chain from one group
to the next is one product and the reduction.
<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift stitchGroups; CryptoComparison/RESULTS.md "2026-12-23: AES-GCM past the assembly" -->

### 8.4 SHA instructions

SHA-256's compression ([§5.2](#52-sha-256-schedule-rounds-and-sha-512s-pairing)) is 64 rounds over eight 32-bit
state words a…h, with a message schedule of 64 words. ARM does four rounds in two instructions:

- `sha256h` takes ABCD (its first operand, which it overwrites), EFGH, and four words of W + K, and returns the new
  ABCD;
- `sha256h2` takes EFGH (overwritten), the *old* ABCD, and the same W + K, and returns the new EFGH;
- `sha256su0` and `sha256su1` compute the next four schedule words from the previous sixteen.

So a quad of rounds is `wk = w + k`, `abcd′ = sha256h(abcd, efgh, wk)`, `efgh′ = sha256h2(efgh, abcd, wk)`. Because
`sha256h` writes its own first operand, the old ABCD that `sha256h2` needs must be copied first
(`SHA256.rounds`). Two quads of the compiled loop:

```asm
; SHA256.compressWithInstructions, the second and the third quad of a block. v1 is ABCD and v0 is EFGH, in
; every quad. v30, v29, v28, and v31 hold sixteen message words, four to a register, and v3 and v4 round
; constants K. Notation: "q1" is the same register as v1, named as one 128-bit value.
  add.4s       v8, v30, v3     ; W[4..7] + K[4..7], four 32-bit additions at once
  mov.16b      v9, v1          ; keep the old ABCD, because the next instruction overwrites it
  sha256h.4s   q1, q0, v8      ; four rounds: the new ABCD
  sha256h2.4s  q0, q9, v8      ; the same four rounds: the new EFGH, from the old ABCD in v9
  sha256su0.4s v30, v29        ; the schedule, first half (mixes W[4..7] with W[8..11])
  sha256su1.4s v30, v28, v31   ; the schedule, second half: W[20..23]
  add.4s       v8, v29, v4     ; W[8..11] + K[8..11]: the next quad begins
  mov.16b      v9, v1
  sha256h.4s   q1, q0, v8      ; waits for the two instructions of the quad before, and for nothing else
  sha256h2.4s  q0, q9, v8
```
<!-- src: xcrun objdump of CryptoComparison's release BytesCrypto.o of 2026-12-31 (Xcode 27.3, Swift 6.4.4), SHA256.compressWithInstructions(_:blocks:), loop 0x135a38–0x135bc8 (101 instructions: 16 sha256h, 16 sha256h2, 12 sha256su0, 12 sha256su1, 18 add.4s, 17 mov.16b, 4 rev32), lines 0x135a70–0x135a94; operand roles per Arm's SHA256H and SHA256H2 pages -->

`sha256h` has 4 cycles of latency and starts one every 2 cycles; `sha512h` 2 and one every 2; `sha1c` 4 and one every 4
(table above). A block of SHA-256 is 101 instructions in the loop, and takes 83.1 cycles, as it does in the assembly of
BoringSSL and AWS-LC. That is little more than one instruction a cycle, on a processor that can start nine. So it is a
chain that sets the pace: 16 quads, each waiting for the one before.

So everything on that chain counts, even a copy. In the listing, `sha256h` works on the register that the last quad
wrote, and the copy in `v9` stands beside the chain. Written with the plain intrinsics, LLVM does the opposite: it
copies ABCD and runs `sha256h` on the *copy*, which puts the copy into the chain sixteen times a block. That loop has
one instruction less and took 98.3 cycles a block.
<!-- src: TestData/swift-crypto/Sources/CCryptoBoringSSL/gen/bcm/sha256-armv8-apple.S lines 1077–1079 (the file encodes the SHA instructions as .long words with the mnemonics in comments: "sha256h v0.16b,v1.16b,v16.4s", "sha256h2 v1.16b,v2.16b,v16.4s"); CRYPTO-OPTIMIZATION §3.5 quotes the same sequence -->

No order of the Swift source changes LLVM's choice, so BytesCrypto uses one-line wrappers that name the register to
overwrite ([Fast, Safe Cryptography in Swift,
§3.5](CRYPTO-OPTIMIZATION.md#35-sha-hardware-rounds-constants-and-the-register-assignment-limit)).
<!-- src: CryptoComparison/RESULTS.md "2026-12-21: PBKDF2 word loop and MD5" ("sha256-1mb is 98.3 cycles a block", the intrinsics' loop, M3 Ultra) and "2026-12-31, evening: every row on the final code", raw row SHA-256 1 MB (Bytes, AWS-LC, and BoringSSL 1,360,895 cycles ÷ 16,384 blocks = 83.1; M3 Ultra); listings/sha-instructions.txt (100 instructions); RESULTS.md "What the cores can do" (latencies, throughputs) -->

SHA-1 has `sha1c`, `sha1p`, and `sha1m` (four rounds each with the choose, parity, and majority functions), `sha1h` (a
rotation left by 30: `SHA1.compressWithInstructions` applies it to A to get the next group's E), and
`sha1su0`/`sha1su1`; its loop is 107 instructions a block. SHA-512 and SHA-384 use `sha512h` and `sha512h2` (two rounds
each) and `sha512su0`/`sha512su1` (two schedule words): 40 of each round instruction for 80 rounds. Every one of these
loops is a single chain through the state, one block after another: no instruction choice changes that, only hashing
several independent messages at once would ([§8.8](#88-chains-and-throughput-side-by-side)). The figure in
[§5.2](#52-sha-256-schedule-rounds-and-sha-512s-pairing) steps through one quad in instructions.
<!-- src: listings/sha-instructions.txt (SHA512Core.compressWithInstructions loop 1: 462 instructions, 40 sha512h, 40 sha512h2, 32 sha512su0, 32 sha512su1; SHA1.compressWithInstructions loop 1: 107 instructions, 5 sha1c, 10 sha1p, 5 sha1m, 20 sha1h); Bytes/Benchmarks/RESULTS.md "Crypto cleanup (2026-11-19)" ("489 instructions a block", M3 Ultra); Bytes/Sources/CBytesCrypto/include/CBytesCrypto.h SHA-1 and SHA-512 wrappers' doc comments -->

**SHA-3's four instructions.** SHA-3 ([§5.7](#57-sha-3-and-the-sponge)) has no instruction for a round. The SHA-3
extension instead fuses the pairs of operations that a Keccak round is made of, each on two 64-bit lanes:

| Instruction | Computes | Used for |
|---|---|---|
| `eor3` | a ⊕ b ⊕ c | θ's column parities |
| `rax1` | a ⊕ (b rotated left by 1) | θ's change to each column |
| `xar` | (a ⊕ b) rotated by a constant | θ's XOR and ρ's rotation together |
| `bcax` | a ⊕ (b ∧ ¬c) | χ |

A round on vector registers is 66 instructions, against 125 operations in general registers. Because each instruction
works on two lanes, two independent states permute in the time of one. ML-KEM, which hashes many short inputs, is laid
out in such pairs. One state alone leaves half of every vector idle and is still faster this way.
<!-- src: Bytes/Sources/BytesCrypto/Keccak.swift header and round (10 eor3, 5 rax1, 24 xar, 25 bcax, 2 eor); CBytesCrypto.h bytes_eor3, bytes_rax1, bytes_xar_*, bytes_bcax; MLKEMSampling.swift header -->

### 8.5 NEON for ARX: ChaCha20 across lanes

ChaCha20 ([§4.4](#44-chacha20-add-rotate-xor)) has no special instructions: it is **ARX**, additions, rotations, and
XORs on 32-bit words, which NEON's ordinary lanes do well. The trick is the layout. One SIMD register holds word i of
four *different* blocks (counters c, c + 1, c + 2, c + 3 in word 12), so every step of a quarter round is one vector
instruction for four blocks, and the 16 words of four blocks take 16 registers. Eight blocks use `SIMD8<UInt32>`, two
registers a word, all 32 vector registers (`ChaCha20.xor`). At the end, a 4 × 4 transpose turns "word i of each block"
back into "each block's 16 words" (`xorTransposed`). The figure in [§4.4](#44-chacha20-add-rotate-xor) draws the layout.

Base NEON has no rotate instruction. The SHA-3 extension, which every Apple silicon Mac has, adds one that is not meant
for ChaCha20: `xar` XORs two registers and rotates the result, but only in 64-bit lanes. So BytesCrypto keeps each
32-bit word **twice** in a 64-bit lane: rotating two equal halves together rotates each of them, and a 32-bit add works
on both. An XOR and its rotation are then one instruction, and a quarter round is eight operations in a chain where the
layout above takes 14. A register now holds a word of two blocks instead of four, so a block costs a little more work
(64 operations a double round for two blocks, against 112 for four), but the chain is 16 operations a double round
instead of 28, and four blocks fill the four vector units for as long as their chains last. One quarter round, for two
blocks:

```asm
; ChaCha20Poly1305.sealPairs, one quarter round. Each register holds one state word of two blocks, each of them
; twice: v12 is a, v19 is b, v7 is c, and v31 is d. The compiler puts the seven other quarter rounds of four
; blocks between these lines.
; Notation: ".4s" is four 32-bit lanes, ".2d" two 64-bit lanes; "#0x30" is the constant 48 in hexadecimal.
  add.4s  v12, v12, v19          ; a += b
  xar.2d  v31, v31, v12, #0x30   ; d = (d ^ a) rotated right by 48, which in 32 bits is left by 16
  add.4s  v7,  v7,  v31          ; c += d
  xar.2d  v19, v19, v7,  #0x34   ; b = (b ^ c) rotated left by 12 (right by 52)
  add.4s  v12, v12, v19          ; a += b
  xar.2d  v31, v31, v12, #0x38   ; d = (d ^ a) rotated left by 8 (right by 56)
  add.4s  v7,  v7,  v31          ; c += d
  xar.2d  v19, v19, v7,  #0x39   ; b = (b ^ c) rotated left by 7 (right by 57)
```
<!-- src: xcrun objdump of CryptoComparison's release BytesCrypto.o of 2026-12-31 (Xcode 27.3, Swift 6.4.4), ChaCha20Poly1305.sealPairs(_:nonce:authenticating:), the loop at 0x308a4–0x30aa8, one quarter round's lines (0x308a4, 0x308c4, 0x308e4, 0x30904, 0x30924, 0x30944, 0x30964, 0x30984) -->
<!-- src: Bytes/Sources/BytesCrypto/ChaCha20Pairs.swift header; CBytesCrypto.h bytes_xar_left16_into and its comment; CryptoComparison/RESULTS.md "2026-12-24: every other method" ("ChaCha20 rotates by xar where the CPU has SHA-3's instructions; the usra form stays for builds without them") -->

Without `xar`, a rotation left by k is `shl` by k, then `usra` (unsigned shift right by 32 − k and accumulate, which
adds, and the two parts share no bits); the rotation by 16 is a single `rev32.8h`, which swaps the halves of each word.
The builds without the instruction keep that form.
<!-- src: xcrun objdump -d of BytesCrypto.o (release, Xcode 27.3, Swift 6.4.4), ChaCha20Poly1305.seal(_:nonce:authenticating:), the loop at 0x25648–0x2582c (122 instructions: 32 add.4s, 32 eor.16b, 24 shl.4s, 24 usra.4s, 8 rev32.8h), one quarter round's lines from 0x25648–0x256c0 -->

A rotation by 8 could also be a byte shuffle (`tbl`), one instruction instead of two. Its table needs a register, and
in a loop that uses all 32 that forces spills: the double round grows from 264 to 323 instructions.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-18, crypto in Swift, TLS 1.3, parallel sealing…" › "Tried and reverted" ("ChaCha20's rotate by 8 as a tbl (double round 264 → 323 instructions: the table's register forced spills)"), M3 Ultra -->

**Why eight blocks, without `xar`.** These measurements are of that layout. With four blocks, each quarter round's steps
are four dependent chains of 2- and 3-cycle vector instructions, which leave half the vector pipes idle; eight blocks
are eight chains. ChaCha20-Poly1305 at 1 MB runs at 1.00 GB/s with four blocks and 1.34 GB/s with eight. With `xar` and
Poly1305 in the same loop, sealing 1 MB takes 356 µs: 2.9 GB/s.
<!-- src: CryptoComparison/RESULTS.md "2026-12-31, evening: every row on the final code", raw row ChaCha20-Poly1305 seal 1 MB 356,095 ns (2²⁰ bytes ÷ 356.1 µs = 2.94 GB/s); M3 Ultra -->
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-15…" › "ChaCha20-Poly1305 against CryptoKit" bullet ("ChaCha20 eight blocks at a time (SIMD8<UInt32>, all 32 NEON registers: four blocks are four dependent quarter-round chains and leave half the vector pipes idle) 1.00 → 1.34"), M3 Ultra -->

**When not to vectorize.** scrypt's Salsa20/8 ([§5.6](#56-scrypt)) is ARX too, but a single scrypt lane has one block in
flight: each Salsa20/8 starts from the previous one's output. Vectorizing *within* the block (four words a register,
Percival's layout) turns each step into four dependent vector instructions of 2–3 cycles, where the scalar step is two
1-cycle ones (`add`, then `eor` with a rotated operand): 16.5 ms scalar against 49.2 ms vector for the ROMix kernel at N =
2¹⁴, r = 8. Lanes pay for independent work, not for one chain.
<!-- src: Bytes/Benchmarks/RESULTS-scrypt-x509.md "Salsa20/8: scalar beats vector here" (16.5 ms ~127 cycles per Salsa20/8 scalar; 49.2 ms ~380 cycles SIMD4<UInt32>; M3 Ultra) -->

### 8.6 Integer multiply, carries, and flags

RSA multiplies numbers of 2,048 bits, and a register has 64. So a large number is a row of 32 words, called **limbs**,
and a multiplication is what you learned at school, with limbs in place of digits: each limb of one number times each
limb of the other, 1,024 products, all added up in the right places ([§2.2](#22-big-integers-as-limbs)). The curves and
Poly1305 do the same with fewer limbs. The vector instructions multiply at most 32 bits by 32, so this runs on ordinary
ones, of two kinds.

- **Multiplying.** The product of two 64-bit numbers has 128 bits. `mul` gives the lower half and `umulh` the upper. In
  Swift that is `multipliedFullWidth`. A `mul` takes 3 cycles, and two can begin in each.
- **Adding with a carry.** `adds` adds and notes in a flag, C, whether the sum was too large for 64 bits. `adcs` adds
  two numbers *and* that flag, and sets it again for the next limb. `subs` and `sbcs` do so for subtraction. At the end,
  `cinc` or `cset` turns the flag into a number ([Swift to Silicon, §3.4](FOUNDATIONS.md#34-compare-branch-and-select)).

**Where the time goes.** The multiplications don't depend on each other, so the processor does them as fast as they can
begin. The additions do. Every `adcs` needs the flag of the one before, and a row of them is a **carry chain**, which
goes one step at a time however many adders are idle. Add up a column of 16 products in one chain, and the last one
waits for fifteen others. So the art is in keeping chains short.

BytesCrypto's multiplication for RSA never has more than five additions in a row. It takes four limbs at a time and
multiplies them by one limb of the other number. One chain adds up the four products, which overlap by half. A second
chain adds the result to the four limbs of the sum that it belongs to, which are in registers. This is one such row,
from the product for 2,048 bits. Look for the two places where a chain begins, with `adds`:

```asm
; RSAModulus.multiply, 32 limbs, one row of a window. x24, x22, x23 and x8 hold four limbs of a; x13 is one
; limb of b; x14 is the carry from the window before; x5, x21, x27 and x28 are the window's four limbs.
; Notation: "umulh" gives the high 64 bits of a product and "mul" the low 64; "adds" adds and sets the carry
; flag C; "adcs" adds two registers plus C and sets C again; "cinc … hs" adds 1 if C is set.
  umulh x26, x24, x13        ; the four 128-bit products, high and low halves
  mul   x27, x24, x13
  umulh x28, x22, x13
  mul   x30, x22, x13
  umulh x1,  x23, x13
  mul   x3,  x23, x13
  ldr   x8,  [x8, #0x18]     ; the fourth limb of a
  umulh x0,  x8, x13
  mul   x8,  x8, x13
  adds  x14, x27, x14        ; first chain: low half 0 + the incoming carry
  adcs  x26, x30, x26        ; low half 1 + high half 0 + C
  adcs  x3,  x3,  x28        ; low half 2 + high half 1 + C
  ldp   x27, x28, [x19, #0x30]   ; load window limbs 2 and 3 (the registers are free again)
  adcs  x8,  x8,  x1         ; low half 3 + high half 2 + C
  cinc  x0,  x0,  hs         ; high half 3 + C: the row's fifth limb
  adds  x1,  x5,  x14        ; second chain: add the row into the window
  adcs  x5,  x21, x26
  adcs  x3,  x27, x3
  adcs  x8,  x28, x8
  …                          ; the second row's products, which the compiler scheduled here
  cinc  x14, x0,  hs         ; the carry out of the window: the fifth limb plus C
```
<!-- src: xcrun objdump -d of BytesCrypto.o (release, Xcode 27.3, Swift 6.4.4), RSAModulus.multiply specialized for 32 limbs, the window loop at 0xaae20, lines 0xaae38–0xaae98, the second row's mul/umulh at 0xaae84–0xaae94 elided; RSA.swift RSAModulus.row -->

All eight multiplications of the row can be under way at once, and the second chain can begin as soon as the first has
its lowest limb. The four limbs of the sum stay in registers until every row that belongs to them has been added, and
only then go to memory ([§2.2](#22-big-integers-as-limbs)).

**Another way: two sums.** One can also go through the result limb by limb, and for each add up all the products that
belong there. That makes long chains. They become half as long with two sums, one for every other product, which are
added together at the end of a column. BytesCrypto's RSA doesn't use this form, but it shows the idea more clearly. In
the listing, `x8` and `x9` are one sum, and `x20` and `x19` the other. Each has its own `adds`, and neither waits for
the other:

```asm
; A product-scanning loop, Σ x[k]·y[−k], with two accumulators: two products of four shown.
; x8, x9 are one accumulator's low and middle limbs, x20, x19 the other's, x7 the limb above both
; (the carries out). Registers like x25 are reused for different values on different lines.
; "hs" ("higher or same") is the condition "C is set".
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
<!-- src: a product-scanning form of RSAModulus.multiply compiled with Xcode 27.3, Swift 6.4.4 (kept for comparison; the current multiply adds four-limb rows); Bytes/Benchmarks/RESULTS-rsa.md "v6 → v8, two carry chains" (3–5% fewer cycles at 2048 bits, 8–10% at 4096; M3 Ultra) -->

What the second sum is worth shows in the figure. It draws when each instruction of such a column can begin, with one
sum and with two. Its last view is about something else, two ways to write a subtraction.

Poly1305 ([§4.5](#45-poly1305-the-field-2--5)) uses these instructions for another reason. The processor has separate
units for ordinary and for vector instructions. ChaCha20 keeps the vector units busy, and its companion runs on the
others at the same time ([Fast, Safe Cryptography in Swift,
§3.4](CRYPTO-OPTIMIZATION.md#34-poly1305-limbs-and-stitching-with-chacha20)).

<!-- viz: cf-carry-chain -->
One accumulator (a product-scanning loop, one product an iteration, shown for comparison with the rows of four that
BytesCrypto's RSA uses): every product's `adds` waits for the previous product's.

```asm
  umulh x26, x25, x24     ; x26 = high 64 bits of x25 · x24
  mul   x24, x25, x24     ; x24 = low 64 bits of the same product
  adds  x8, x24, x8       ; t₀ += low   (waits for the previous adds)
  adcs  x9, x26, x9       ; t₁ += high + C
  cinc  x7, x7, hs        ; top += C: x7 + 1 if the carry flag is set, else x7 unchanged
```

Two accumulators: products alternate between (`x8`, `x9`) and (`x20`, `x19`), two chains of half the length,
merged once per column. <!-- web -->In the figure's dependency model<!-- /web --><!-- book: In a simple dependency model --> (`mul`, `umulh` 3 cycles; the adds 1, the scalar `add`
calibration; unlimited issue), a column of 16 products has its result ready at cycle 21 with one accumulator and 15 with
two.

A four-limb subtraction's borrows (Swift 6.4.4 -O): through `UInt128`'s bit 127, 17 instructions,
a middle limb `subs`, `ngc`, `adds`, `adc`, `asr`; through two `subtractingReportingOverflow` calls combined with `|`,
`subs`, three `sbcs`, `cset`.
<!-- /viz -->
<!-- src: model results: probes/cf-c/figure-logic.mjs running viz/cf-c.js's program and dependency model (one accumulator: ready at 9, 13, 21 for 4, 8, 16 products; two: 9, 11, 15; every sum checked against BigInt); listings/rsa-multiply.txt loop 3 (0xaa4ac–0xaa4cc: ldr, ldr, umulh, mul, adds, adcs, cinc, subs, b.ne) and loop 2; probes/cf-c/borrow.swift and borrow.s (xcrun swiftc -O -parse-as-library -emit-assembly, Swift 6.4.4) -->

**Writing it in Swift.** Swift has no operator for "add with carry". You write what it means, and hope that the compiler
finds the instruction. Whether it does depends on how you write it:

- **Carries.** The obvious way is to add in 128 bits and take the upper half. For a subtraction this became five
  instructions for each limb. Written with `subtractingReportingOverflow`, twice for each limb, it became the one `sbcs`
  that it should be. Across a whole key agreement on P-256 the first form costs 13% more instructions.
- **One chain after the other.** There is only one carry flag. If the source goes back and forth between two chains, the
  compiler has to save the flag and bring it back each time. Write one chain to its end, and then the next.
- **Squares.** In the square of a number most products occur twice. Computing each once and doubling the sum takes 10
  multiplications for four limbs instead of 16. It is only a gain if the doubling is an addition, x + x. With shifts it
  becomes a chain of its own that costs more than was saved. In a key agreement, done right, it is 2.0% fewer cycles.
<!-- src: LESSONS.md "Beating BoringSSL: what Swift can and can't reach" and "Carry chains as clang writes them"; P256Field.swift squared doc comment and reduce comment -->

**Count cycles here, not instructions.** One way to write a step for P-256 had 10% fewer instructions than another and
took 3.5% longer, because its parts waited for each other. In a chain the waiting is the cost. Taking an instruction out
of it may change nothing, and adding a few to cut it in two may pay ([Swift to Silicon,
§5.1](FOUNDATIONS.md#51-instructions-cycles-and-time)).

### 8.7 What the portable builds do instead

BytesCrypto has three builds ([Fast, Safe Cryptography in Swift,
§3.12](CRYPTO-OPTIMIZATION.md#312-the-portable-builds-bitsliced-aes-ghash-by-integer-products-renamed-rounds)). The
optimized build uses the instructions above. The two portable builds, the `Portable` trait and the build with default
traits off, compile the same Swift without them: the C header defines nothing when `BYTES_PORTABLE` is set, and with
default traits off the C target is not linked at all. Each replacement had to be constant time too, which rules out the
fast table-driven code most textbooks show (section 9). The instructions are also a property of the target CPU the
compiler is told to build for: Linux's arm64 baseline (`armv8-a`) has no AES, CRC, or dot-product instructions, which
the Mac's `apple-m1` target has, so the header's feature guards leave the wrappers out there unless you pass `-Xswiftc
-target-cpu -Xswiftc apple-m1 -Xcc -mcpu=apple-m1`.
<!-- src: LESSONS.md "Swift on Linux in Apple's `container` (2026-12-13)" ("Linux's arm64 baseline (armv8-a) lacks CRC, AES, and DotProd, which arm64 macOS's `apple-m1` has"; the flags quoted; the failure was in `CBytesCRC`'s header, whose `__ARM_FEATURE_CRC32` guard is the same kind as `CBytesCrypto.h`'s `__ARM_FEATURE_AES`) -->

- **AES without `aese`: bitslicing.** A table S-box indexes memory by a secret byte
  ([§3.2](#32-gf2-another-field-behind-subbytes-and-mixcolumns)). **Bitslicing** instead stores bit i of every byte in
  one word: four blocks' 64 bytes become eight 64-bit "planes", plane i holding bit i of all 64 bytes, and the S-box
  becomes a Boolean circuit of ANDs and XORs evaluated on all 64 bytes at once. `AESBitsliced` is BearSSL's `aes_ct64`
  (after Käsper and Schwabe) with Boyar and Peralta's 113-gate S-box circuit. Every byte runs the same instructions, and
  nothing is indexed: constant time by construction.
- **GHASH without `pmull`: integer products.** Carry-less multiplication from ordinary multiplication: keep only every
  fourth bit of each operand (masks `0x1111…`, `0x2222…`, `0x4444…`, `0x8888…`), so the carries of an integer multiply
  land in the three bits between and never reach the next counted bit, then mask them away
  (`FieldElement.multiplyByIntegerProducts`, BearSSL's `ghash_ctmul64`). Integer multiplication is constant time on the
  CPUs this runs on.
- **SHA without `sha256h`: renamed rounds.** The rounds unrolled in Swift with the state variables renamed instead of
  shifted ([§5.2](#52-sha-256-schedule-rounds-and-sha-512s-pairing)). Hashing has no secret-dependent indexing to
  begin with.
<!-- src: Bytes/Sources/BytesCrypto/AESBitsliced.swift header (aes_ct64 after Käsper and Schwabe; Boyar and Peralta's 113-gate circuit; planes as a struct's eight fields); Bytes/Sources/BytesCrypto/AESGCM.swift FieldElement.multiplyByIntegerProducts (masks 0x1111…, 0x2222…, 0x4444…, 0x8888…; "Constant time (integer multiplication is, on the CPUs this runs on); the portable builds' GHASH"); Bytes/Sources/CBytesCrypto/include/CBytesCrypto.h (#if … !defined(BYTES_PORTABLE)); Bytes/Package.swift (CBytesCrypto only with the HardwareCrypto trait); CryptoComparison/RESULTS.md phase 9 ("Portable AES is BearSSL's aes_ct64 bitsliced cipher, GHASH its ghash_ctmul64") -->

The table shows what the instructions are worth, for 1 MB. Without them AES takes sixty times as long, and SHA-256 not
quite seven times. The two lower rows were only measured on an M1 Max:

| Instruction | Portable replacement | Job | Optimized | Portable | Measured on |
|---|---|---|---:|---:|---|
| `aese`, `aesmc` | bitsliced AES, four blocks a pass | AES-128-CTR | 0.052 ms | 3.12 ms | M3 Ultra |
| `aese`, `pmull` | bitsliced AES and integer-product GHASH | AES-128-GCM seal | 0.104 ms | 5.7 ms | M1 Max |
| `sha256h` family | unrolled rounds | SHA-256 | 0.476 ms | 3.13 ms | M1 Max |
<!-- src: AES-128-CTR: optimized 51.7 µs, CryptoComparison/RESULTS.md "2026-12-31, evening: every row on the final code"; portable 3.12 ms, Bytes/Benchmarks/RESULTS.md "AES decryption, CBC, and `PBKDF2.Chain`" ("counter mode's time (CTR: 3.12 and 4.17 ms)", M3 Ultra, 2026-12-10); 3.12 ÷ 0.0517 = 60; 3.13 ÷ 0.476 = 6.6 -->
<!-- src: Tools/bench-table CryptoComparison, baseline cmp-final-optimized (M1 Max, p50): AES-128-CTR 1 MB: Bytes 88 µs, SHA-256 1 MB: Bytes 476 µs; AES-128-GCM seal 1 MB 104 µs: CryptoComparison/RESULTS.md "2026-12-23: AES-GCM past the assembly"; CryptoComparison/RESULTS.md "2026-11-28: phase 9, the portable builds" (baselines cmp-portable-noasm-aes2, -sha; M1 Max): AES-128-CTR 1 MB 4.3 ms, AES-128-GCM seal 1 MB 5.7 ms, SHA-256 1 MB 3,131 µs; 4.3 ms ÷ 88 µs = 48.9 is arithmetic on the two records (probes/cf-c/vectors.mjs) -->

On the same M1 Max, BoringSSL's own portable C build takes 5.7 ms for AES-128-CTR where BytesCrypto's takes 4.3 ms, and
7.9 ms against 5.7 ms for sealing. Its portable SHA-256 is faster than ours, by 8%.
<!-- src: CryptoComparison/RESULTS.md "2026-11-28: phase 9, the portable builds" (M1 Max): AES-128-CTR 1 MB 4.3 ms vs BoringSSL NoAsm 5.7 ms; AES-128-GCM seal 1 MB 5.7 vs 7.9 ms; SHA-256 1 MB ratio 1.08 -->

### 8.8 Chains and throughput, side by side

Every algorithm in this document reduces to the same question: what is independent, and what is a chain? A chain runs at
one link per latency, whatever the CPU's width; independent work fills the width. Little's law says how many independent
chains it takes: latency × throughput ([§8.2](#82-aes-aese-aesmc-and-why-twelve-blocks)). The table puts BytesCrypto's
algorithms side by side.

| Algorithm | Independent | A chain | Chains needed (latency × throughput) | What BytesCrypto does |
|---|---|---|---|---|
| AES-CTR | every block | one block's rounds | 11 (fused pair: 2.7 × 3.9) | twelve blocks in flight (`counterModeBatches12`) |
| AES-GCM | AES blocks; GHASH products against H¹…H⁸ | GHASH's running y, one reduction a group | AES 11, `pmull` 12 | eight blocks, AES stitched with GHASH, one reduction per eight |
| ChaCha20 | every block | one block's quarter-round steps | 2- and 3-cycle vector steps, 4 pipes | with `xar`, four blocks fill the four pipes; without it, eight blocks in `SIMD8<UInt32>` |
| SHA-3 | separate messages only | the state through every round | | one message at a time; ML-KEM permutes two states at once |
| Poly1305 | nothing within a message | h ← (h + m)·r, block after block | one | scalar, hidden under ChaCha20's vector work |
| SHA-1/256/512 | separate messages only | the state through every block | `sha256h` 4 × 0.5 = 2 | one message at a time |
| HMAC, PBKDF2 | separate MACs only | each iteration's hash | as SHA | one chain; the keyed state reused |
| scrypt | the p lanes | ROMix: Salsa20/8 after Salsa20/8 | one per lane | scalar Salsa20/8; lanes on cores |
| EC field multiply | the products inside a multiplication | the reduction's carries | `mul` 3 × 2 = 6 | rows of independent products, carries through `Builtin` |
| RSA | the products in a row | each row's carry chains | | four-limb windows held in registers |
<!-- src: rows from sections 8.2–8.6 and their sources; chains needed: arithmetic on Bytes/Benchmarks/RESULTS.md "What the cores can do" (M1 Max); Bytes/Sources/BytesCrypto/AES.swift counterModeBatches12, AESGCM.swift sealBatches, ChaCha20Poly1305.swift, Scrypt.swift, RSA.swift RSAModulus.Column; CRYPTO-OPTIMIZATION §3 for each -->

The pattern repeats: where the algorithm has independent work, BytesCrypto keeps enough of it in flight to cover the
latency (AES, GHASH, ChaCha20); where it has one chain, it keeps that chain short and puts it on whichever pipes are
otherwise idle (Poly1305 beside ChaCha20); and where a single chain is all there is (SHA, scrypt's lane), only more
messages or lanes would help, which the API offers as multi-core entry points ([Fast, Safe Cryptography in Swift,
§6.6](CRYPTO-OPTIMIZATION.md#66-tls-records-and-scrypt)).

## 9. Constant time

A door has a lock with four digits, and the lock clicks as soon as a digit is wrong. Nobody needs to try all 10,000
numbers: ten tries find the first digit, because the right one clicks later, ten more the second, and after forty at
most the door is open. The lock's answer, open or shut, was right every time. The secret left through the time it took.

Programs leak in the same way. A **side channel** is information a computation gives away besides its output: its time,
its power draw, the cache lines it leaves warm. A **timing attack** recovers a secret from how long operations take, and
it needs nothing but a clock: a network peer measuring responses, or another process on the same core. Code is
**constant time** when nothing an attacker can observe about its timing depends on a secret: not the instructions it
runs, not the memory addresses it touches, not the time any single instruction takes. This section says what can leak,
the techniques that prevent it, what the CPU's Data Independent Timing mode adds, what BytesCrypto leaves variable time
on purpose, and how we check its claims, including what those checks cannot see. [Fast, Safe Cryptography in Swift,
§4](CRYPTO-OPTIMIZATION.md#4-constant-time-in-practice) is the same material from the code's side.

### 9.1 What can leak

| Source | How it leaks | Where it would show up here |
|---|---|---|
| **Branches** on secret data | different instructions run; a mispredicted branch costs cycles ([Swift to Silicon, §1.5](FOUNDATIONS.md#15-branches-prediction-and-mispredicts)) | skipping work for zero bits of a private scalar; a short-circuit test on a borrow |
| **Memory addresses** from secret data | the cache lines touched; an attacker on the same core or cache evicts lines and times its own reloads (**Prime+Probe**) or flushes shared lines and times reloading them (**Flush+Reload**) | a table S-box; a precomputed table of points indexed by a key's digit |
| **Variable-time instructions** | an instruction may take longer for some operands than others; which ones, and by how much, is the CPU's business ([§9.3](#93-data-independent-timing)) | secret arithmetic on an instruction outside the CPU's data-independent set |
| **Early exits** | a comparison that stops at the first difference says how many leading bytes matched | comparing an authentication tag |

The attacker modeled here can run code on the same machine or measure time over a network. BytesCrypto claims nothing
against speculative execution attacks, power or electromagnetic analysis, or fault injection, though its hedged ECDSA
nonces ([§6.7](#67-ecdsa-and-its-nonces)) blunt fault attacks on the nonce.

### 9.2 Techniques

**Masks instead of branches.** A **mask** is a word of all ones or all zeros. Selecting with one costs the same
instructions whichever way it goes:

```text
select(a, b, m) = (a & ~m) | (b & m)       m = 0: a;   m = all ones: b
zeroMask(v)     = ((v | −v) >> 63) − 1      all ones exactly when v = 0
```

`zeroMask` has no branch: v | −v has its top bit set exactly when v ≠ 0. `P256Field.select` (for P-256) and
`P384Field.select` (for P-384) apply a mask limb by limb, and `JacobianPoint.select` applies them to all three
coordinates of a point. The conditional subtraction after a Montgomery product subtracts p, then keeps the old value or
the difference by a mask built from the borrow ([§2.4](#24-constant-time-arithmetic-in-one-paragraph-forward-to-9)).
Writing the mask out is what matters, not the words chosen: Swift compiles `a & ~mask | b & mask` to `bic`, `and`,
`orr`, and an `if` with work on one side to `mul`, `cmp`, `csel` (no branch either, here); but the same four-limb borrow
chain written with `o1 || o2` instead of `o1 | o2` compiles to **branches on the borrows**, nine conditional branches
for four limbs, where the `|` form is `subs`, three `sbcs`, and a `cset`. The short-circuit `||` promises not to
evaluate its right side, and the compiler kept the promise with branches. The figure runs both. Neither form is a
promise: the compiler decides, and only the machine code says what it decided
([§9.5](#95-how-we-check-it-and-what-the-checks-cannot-see)).

The same trap appears in another form. BytesCrypto's `subtractWithBorrow` is two `subtractingReportingOverflow` calls
ORed, one `sbcs` a limb where the differences are used. In `Residue.init(canonicalWords:)`, which compares a scalar with
the curve's order (RFC 6979's nonce candidates, imported private keys: secrets), only the borrow out is kept, and LLVM
turns that chain into a limb-by-limb comparison with an early `b.lo`, a branch on the value compared. So the comparison
takes the borrow through bit 64 of a `UInt128` (`borrowOut`): bit 127, the same value, still leaves a branch on P-384's
order, whose top three limbs are all ones, and bit 64 leaves one test of the final borrow. A check on the compiled code
asserts it ([§9.5](#95-how-we-check-it-and-what-the-checks-cannot-see)).
<!-- src: Bytes/Sources/BytesCrypto/ECField.swift borrowOut doc comment, Residue.init(canonicalWords:); LESSONS.md "A benchmark pass on the M3 Ultra" (Constant time); CryptoComparison/RESULTS.md "2026-12-05" ("A review found the borrow rewrite had put a secret-dependent `b.lo` into the scalar range check") -->
<!-- src: Bytes/Sources/BytesCrypto/ECField.swift zeroMask ("`value | −value` has its top bit set exactly when value ≠ 0"), Residue.select; P256Field.swift select, reduceOnce; ECCurve.swift JacobianPoint.select; probes/cf-c/select.swift → select.s (selectByMask: bic, and, orr; selectByBranch: mul, cmp, csel) and probes/cf-c/borrow.swift → borrow.s (subtractReporting with ||: nine conditional branches, b.hs, tbnz, b.hs, cbz, tbnz, tbnz, b.lo, tbnz, cbz; subtractReportingOr with |: subs, sbcs ×3, cset), xcrun swiftc -O -parse-as-library -emit-assembly, Swift 6.4.4 -->

**Scanning instead of indexing.** A table read whose index is secret touches a secret-dependent cache line. So
BytesCrypto reads *every* entry and keeps the wanted one with a mask. The variable-point ladder
(`JacobianPoint.multiply`, [§6.4](#64-scalar-multiplication)) visits all 16 entries of its table 1P…16P for each window,
and the generator's comb all 32 entries of a block. Both use one function, `combSelect`, which goes through the entries
128 bits at a time and inserts each into the result under a mask from a vector compare:

```asm
; JacobianPoint.combSelect (P-256): one of the block's 32 entries, every time.
; v2 is the running index and v1 its step (1), v0 the number of the wanted entry (all in two 64-bit lanes), x8 points at the
; table's entries (64 bytes each: x and y), and v6, v7, v16, v17 hold the selected entry (zero until the
; wanted one comes). x2 counts the entries left.
; Notation: "[x8, #-0x20]" is the memory 32 bytes below x8; "[x8], #0x40" loads from x8 and then adds 64 to x8
; (post-increment); "ldp q5, q4" loads two 128-bit registers from consecutive memory; "bit" (bitwise insert if true) copies
; the bits of its second operand where the third, the mask, has ones, and leaves the others; "subs" subtracts and
; sets the flags, and "b.ne" branches if the result was not zero ("ne": not equal).
  add.2d  v2, v2, v1          ; the running index, + 1 (in both 64-bit lanes)
  cmeq.2d v3, v2, v0          ; mask: all ones where index = the wanted number, else all zeros, per lane
  ldp     q5, q4, [x8, #-0x20]     ; load 32 bytes of the table, just below x8
  bit.16b v6, v5, v3          ; take these 16 bytes if selected
  bit.16b v7, v4, v3          ; the next 16
  ldp     q4, q5, [x8], #0x40      ; load the next 32 bytes at x8, then advance x8 by 64
  bit.16b v16, v4, v3
  bit.16b v17, v5, v3
  subs    x2, x2, #0x1        ; the loop counter: the loop's only branch
  b.ne    <the top>
```
<!-- src: xcrun objdump of CryptoComparison's release BytesCrypto.o of 2026-12-31, `combSelect(_:count:digit:)` for P256Curve at 0x939d8–0x939fc, 10 instructions (Xcode 27.3, Swift 6.4.4), the same as Tools/loops gave on 2026-12-28; Bytes/Sources/BytesCrypto/ECCurve.swift multiply (the select loop), combSelect, maskedEntry -->

The cost is work: 16 compares and selects of a point instead of one load, or 32 entries × 10 instructions for each block
of the comb. It is paid on every window of every private-key operation.

The other secret-indexed tables are read the same way: P-521's table of 16 multiples (§6.10), the 16 entries in a block
of Ed25519's comb (§6.9), and the 32 powers of an RSA signing window (§7.7). ML-KEM has one secret choice of another
kind: whether a ciphertext re-encrypts to itself, which selects between the two candidate secrets by a mask (§7.8).
<!-- src: Bytes/Sources/BytesCrypto/P521.swift, Ed25519.swift, RSASigning.swift header, MLKEMScheme.swift -->

**A fixed instruction sequence per scalar.** The ladder (`JacobianPoint.multiply`) runs the same steps whatever the
digits: for P-256, 52 windows, five doublings before every window but the top one (255 doublings) and one addition per
window (52), after a table of 1P…16P that costs 8 doublings, 7 additions, and one inversion; in the lowest window, the
case where the addition would have to be a doubling is computed and selected (P-384: 77 windows, the same pattern). The
ladder's other special cases (the accumulator still at the identity, a zero digit) are computed and selected by mask
rather than branched on. The comb (`signedCombMultiply`) has 4 passes over 11 blocks for P-256, 44 mixed additions and 3
doublings. It has no special cases to select, because its digits are never 0 and none of its additions can meet equal or
opposite points. Its three choices, whether to use n − k, whether to subtract G at the end, and an entry's sign, are
masks ([§6.3](#63-coordinates-affine-projective-jacobian)).

**No secret-indexed tables anywhere.** The symmetric primitives are built to need none: ChaCha20 and Salsa20 are ARX;
AES runs on `aese` or bitsliced; GHASH on `pmull` or integer products ([§8.7](#87-what-the-portable-builds-do-instead)).
The arithmetic S-box of [§3.2](#32-gf2-another-field-behind-subbytes-and-mixcolumns) appears only in the portable
builds' key schedule and in a test differential.

**Public data may branch.** Verification (ECDSA, RSA), parsing, and the bits of a public exponent are public: branching
on them leaks nothing secret ([§9.4](#94-what-is-deliberately-variable-time)).

**Secrets are wiped.** Memory that held a secret is cleared before it is released. A plain store of zeros to memory that
is about to be freed or go out of scope is a **dead store**, which the optimizer may delete, so `secureZero` calls
`memset_s` (C11, which may not be elided) on Darwin and `explicit_bzero` with glibc. It clears scrypt's own scratch
buffer (a scratch buffer the caller passes is the caller's to clear), `SecretBytes`, `withRawRepresentation`'s stack
buffer, and HMAC's padded key. Copies that the compiler makes have no name to clear them by: a key kept across a call is
written to the stack, and stays there after the function returns. So each private-key operation runs in a function of
its own, and the stack below it is cleared when it's done (`erasingDeadStack`). Wiping one copy is only as good as the
copies on the way: a key read from a file is also in the file's bytes and in PEM's decoded DER, and a `String` cannot be
cleared at all ([Fast, Safe Cryptography in Swift, §4.6](CRYPTO-OPTIMIZATION.md#46-wiping-secrets)). The same holds for
a cache of derived keys: binding a cached array to a variable and clearing that shares the storage, so `secureZero`
copies it, clears the copy, and the write-back frees the original uncleared; and removing an entry from an array leaves
its bytes in the buffer's tail. BytesCrypto's `KeyDerivationCache` therefore wipes through the slot itself (an in-place
access), reuses a dropped slot rather than shifting the others, and keeps no second copy for waiters.
<!-- src: Bytes/Sources/BytesCrypto/KeyDerivationCache.swift (header: "wiped with the `wipe` given at `init`, in place"; slots "reused in place, never shifted"; waiters "look them up again"); LESSONS.md "Four small fixes, and the tests that had to fail first (2026-12-13)" (the bullet "Wiping a cached key in place takes care with copy-on-write and arrays"); Bytes/Sources/BytesCrypto/Secrets.swift secureZero (memset_s on Darwin, explicit_bzero with glibc or musl); LESSONS.md "Clear with memset_s/explicit_bzero, not a store" (scrypt's scratch, SecretBytes, withRawRepresentation's stack buffer) and "Wiping one copy…"; Bytes/Benchmarks/RESULTS.md "2026-11-28, latest" ("HMAC clears its padded key") -->

<!-- viz: cf-ct -->
Branch against mask: one four-limb subtraction with borrow, compiled by Swift 6.4.4 two ways,
run on three inputs.

| Secret (a − b) | With `o1 \|\| o2` | With `o1 \| o2` |
|---|---|---|
| no borrows | 15 instructions, 3 branches taken | 9 instructions, no branch |
| a borrow out of limb 0 | 17 instructions, 1 branch taken | 9 instructions, no branch |
| borrows through every limb | 25 instructions, 2 branches taken | 9 instructions, no branch |

Indexed load against scan (schematic: 128-byte lines, the table starting on a line boundary). The ladder's table holds
16 affine points of 64 bytes, 8 lines, two points to a line. Reading entry 5 by its index touches the one line that
holds it, line 2, and whoever sees that knows the index is 5 or 6. The scan compares every entry's number with 5, which
gives a mask of ones for entry 5 and of zeros for the other 15, loads all 16 entries, and keeps what its mask lets
through: all 8 lines are touched, for every index, at the cost of 16 compares and 16 masked inserts. A block of the comb
holds 32 points of 64 bytes, 16 lines, all touched by the scan.
<!-- /viz -->
<!-- src: panel 1 counts: probes/cf-c/figure-logic.mjs (interpret over borrow.s's two functions: none 15 executed with b.hs taken, cbz taken, b.hs taken; one 17 with b.hs taken; all 25 with tbnz taken twice; | form 9 each; both forms' results checked against BigInt); panel 2: entry sizes from P256Field (four limbs) and JacobianPoint (three coordinates) and the comb's affine (x, y); 128-byte lines: FOUNDATIONS.md §1.4 -->

### 9.3 Data Independent Timing

The techniques above control which instructions run and which addresses they touch. They cannot control how long one
instruction takes for given operands; that is the CPU's business. **FEAT_DIT** (ARMv8.4) gives code a way to ask: while
the **PSTATE.DIT** bit is set, the instructions on Arm's list of data-independent-timing instructions take a time that
does not depend on their operands. The list names particular instructions; it is not "every data-processing
instruction", and DIT says nothing about branches or about the addresses of loads and stores, which remain the code's
job ([Arm, DIT
register](https://developer.arm.com/documentation/ddi0601/latest/AArch64-Registers/DIT--Data-Independent-Timing)).

Apple's guidance ("Writing ARM64 code for Apple platforms", section "Enable DIT for constant-time cryptographic
operations", <https://developer.apple.com/documentation/xcode/writing-arm64-code-for-apple-platforms>) says: "With DIT
enabled, the processor uses the longer, worst-case amount of time to complete the instruction, regardless of the input
data", for "certain instructions on ARM64, including but not limited to" Arm's list, and "you need additional
programming practices": no branches or memory addresses that depend on secrets. It names a preferred API from macOS 15.2
and iOS 18.2, `timingsafe_enable_if_supported()` and `timingsafe_restore_if_supported(_:)` in `<timingsafe.h>`, and a
manual route: check `hw.optional.arm.FEAT_DIT`, set DIT (`msr dit, #1`), then issue a **speculation barrier** (`sb`, or
`dsb nsh; isb sy` on CPUs without FEAT_SB), and restore the previous value afterwards; the bit is per thread. Apple's
own cryptography in the operating system, which CryptoKit uses, enables DIT internally.
<!-- src: Apple, "Writing ARM64 code for Apple platforms", section "Enable DIT for constant-time cryptographic operations", https://developer.apple.com/documentation/xcode/writing-arm64-code-for-apple-platforms (the quotations and API names above); Arm, AArch64 register DIT, https://developer.arm.com/documentation/ddi0601/latest/AArch64-Registers/DIT--Data-Independent-Timing -->

**BytesCrypto.** `withDataIndependentTiming` (internal) does what Apple describes. It calls
`timingsafe_enable_if_supported()` and `timingsafe_restore_if_supported(_:)` through two C wrappers
(`bytes_timingsafe_enable`, `bytes_timingsafe_restore`), because Swift's `Darwin` module doesn't export them. So the CPU
check, the speculation barrier after the write, and the per-thread nesting are Apple's: an inner scope's restore leaves
an outer scope's DIT set. Bytes targets macOS and iOS 27, so the API is always there. Our tests check that DIT is set
inside a scope, still set after a nested scope ends, and back to its old state afterwards. The API cannot be used from
async code; every caller is synchronous.

`withDataIndependentTiming` wraps the operations that handle a private key or a nonce: ECDSA signing, deriving a public
key from a private scalar, ECDH, X25519, Ed25519 key derivation and signing, RSA signing, and ML-KEM's key generation,
encapsulation, and decapsulation. It does **not** wrap the AEADs, the hashes, or HMAC. On an M1 Max, the only machine
where we measured it, an enable and restore cost about 38 ns (20 ns for a bare `msr` pair). That is noise on a signature
of 13 µs, but about twice the time of an empty AES-GCM message, so if you want DIT around the symmetric ciphers, set it
around a batch. DIT is per thread, so work that moves to other threads must set it there.

BytesCrypto reads the register's state directly (an `mrs` of `S3_3_C4_C2_5`, the register's generic name, so it
assembles for any ARM64 target). Writing it traps on a CPU without FEAT_DIT, which is why
`DataIndependentTiming.isAvailable` checks `hw.optional.arm.FEAT_DIT` first.
<!-- src: Bytes/Sources/BytesCrypto/DataIndependentTiming.swift (withDataIndependentTiming: bytes_timingsafe_enable / bytes_timingsafe_restore; "check the CPU, put a speculation barrier after the write, and nest"; "Not from async code"; statesInScopes); Bytes/Sources/CBytesCrypto/include/CBytesCrypto.h "MARK: Data-independent timing" (#include <timingsafe.h>, the wrappers; "Swift's Darwin module doesn't export them"; "about 38 ns on an M1 Max, against 20 for the bare msr pair"; the bare register access kept for reading the state and CryptoTiming's --dit); Bytes/Tests/BytesCryptoTests/ECDSASigningTests.swift dataIndependentTimingIsSetAndNests; CryptoComparison/RESULTS.md "Round 2 in detail" (step 4: "An enable/restore pair costs 37.7 ns, against 20.2 ns for the old inline `msr` pair … 30–37% of a 0-byte AEAD"; the CryptoTiming table's row "p256-sign (DIT by timingsafe, 5,000 iterations, two runs each)" 61,638–61,659 → 61,602–61,846 cycles; Step 4; M1 Max, idle); call sites: ECDSASigning.swift (three), ECKeys.swift (key derivation, ECDH), X25519.swift, Ed25519.swift, P521.swift, RSASigning.swift, MLKEM.swift; the deployment targets: Bytes/Package.swift (`platforms`: `.macOS(.v27)`, `.iOS(.v27)`, …) -->

Two rules follow if you set DIT yourself. Set it around the whole computation that touches secrets, nonce generation and
conversions included, and check the compiled code for secret arithmetic scheduled after the restore: a bare `msr` is a
volatile instruction that orders memory accesses, not register arithmetic. And on Apple's cores DIT itself is nearly
free, so there is no performance reason to leave it off where it applies.

### 9.4 What is deliberately variable time

Constant time costs work, so BytesCrypto spends it only where a secret is involved. Everything below handles only public
values, or values whose only secret is whether they are well formed:

| Operation | Why variable time is safe |
|---|---|
| ECDSA verification, RSA verification (PKCS #1 v1.5 and PSS) | the key, signature, and message are public |
| Variable-time inversion (`invertedVariableTime`: safegcd) | used where the value inverted is public, as in verification, or in making the ladder's table of the peer's point affine ([§6.5](#65-field-inversion-and-square-roots)) |
| Ed25519 verification, P-521 verification | the key, signature, and message are public |
| ML-KEM's matrix sampling and public key check | the matrix is expanded from the public seed, and the key is public |
| RSA private key parsing | it says only whether the key is well formed, though it is not constant time |
| Building tables of a public point's multiples (`JacobianPoint.multiples`) | the point is public; the table is read later by scanning |
| scrypt | ROMix's reads depend on the data by design ([§5.6](#56-scrypt)): a password's memory access pattern can leak; the price of memory-hardness |
| Parsing a private key's range, comparing an embedded public key with the derived one | they only say whether a key is well formed |
| PEM's Base64, DER parsing | the encodings are parsed as public structure; no constant-time claim is made for decoding a private key's PEM or DER |
| The point addition `+` and `adding(_:)` with branches on special cases | used for public points (verification, table building), not by the constant-time ladder |
<!-- src: Bytes/Sources/BytesCrypto/ECKeys.swift header ("Parsing a private key checks its range with ordinary comparisons, and comparing an embedded public key with the derived one isn't constant-time either: both only say whether a key is well formed. Verification handles nothing secret and isn't constant-time."); RSA.swift header ("Variable time"); ECCurve.swift (multiples: "For making tables (variable-time)"; + and adding(_:) branch on h.zeroMask); ECField.swift invertedVariableTime; Scrypt.swift ROMix -->

For scrypt the trade is in its design: Argon2id's first half reads memory in an order that does not depend on the
password ([RFC 9106](https://www.rfc-editor.org/rfc/rfc9106) §3.4.1.3), which is the remedy where that leak matters;
BytesCrypto does not implement Argon2.

### 9.5 How we check it, and what the checks cannot see

No single check proves code constant time. We combine three, each blind where another sees.

**By counts.** A small program runs an operation (signing with a given nonce or key, ECDH, deriving a public key, and
others) a thousand times with one secret, after an unmeasured warm-up pass, then with another, and compares the
instructions and cycles `proc_pid_rusage` reports for the process. Constant-time code retires the same instructions for
every secret; a path of different length shows up as a difference. The counts carry noise, because the kernel's work for
the process is included: about 170 instructions an operation between identical runs, 1,400 without the warm-up pass that
takes the page faults and first-use costs. So the check takes each secret's **minimum** over repeats (noise only adds),
measures the noise as the gap between a secret's two smallest runs, and calls a difference real only above
max(tolerance, 3 × noise). The widest spread is a bad measure of noise: one interrupted run can hide a real difference
of hundreds of instructions behind it.
<!-- src: Tools/README.md ct-check entry (minimum over repeats; noise the largest gap between a variant's two smallest runs; same within max(T, 3 × noise); exit 1 on differs); Bytes/Benchmarks/CryptoTiming/CryptoTiming.swift (operations, iterations default 1000, warm-up pass, proc_pid_rusage instructions and cycles); LESSONS.md "Signing, constant time by counts, and partial specialization" bullets as named (170 instructions, 1,400 before warm-up; the 500-instruction difference) -->

The secrets are the ones most likely to take another path: 1, 2, n − 1, n − 2, 2^(bits−1) − 1, 2^(bits−1), and random
ones. In one run on an M1 Max, ECDH and signing on P-256 and P-384 differed by 92 to 221 instructions between eight such
secrets, against noise of 55 to 315, in operations of 1.9 to 8.3 million instructions: no difference. A check that never
fails proves nothing, so the run includes a **positive control**: ECDSA verification over different digests, variable
time by design, differed by 3,459 instructions against noise of 63, and the check reported it.

The check is now a list that runs as a gate. It names each operation whose secret is a key, a scalar, a password, or the
data a cipher or hash takes, the newer ones included: P-521's signing, ECDH, and public key; X25519; Ed25519 signing and
public key; ML-KEM-768's three operations; RSA-2048 and RSA-4096 signing and decryption, and RSA encryption; and SHA-3
with a secret input. RSA's rows carry a tolerance: for signing, because the fault check of §7.7 is verification's
variable-time code, run on a public value. On an M3 Ultra, all sixteen rows of the curves and all eighteen of AES count
the same for every secret.
<!-- src: Bytes/Benchmarks/RESULTS-ecc.md "2026-12-31: every curve's inversion, …" ("all 16 curve rows of `ct-gates.tsv` are `same`"); CryptoComparison/RESULTS.md "2026-12-31: AES key schedules in vector registers" ("all 18 AES rows the same"); M3 Ultra -->
<!-- src: Bytes/ct-gates.tsv (rows and its comments) -->
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-28, latest: ECDSA signing, RSA-PSS, SHA-224, and constant time checked (M1 Max)" ("5 repeats, 8 secrets: 1, 2, n−1, n−2, 2^(bits−1)−1, 2^(bits−1), two random"; "spreads 92–221 instructions against noise of 55–315 per 1.9–8.3 M"; "the positive control … differs by 3,459 against noise 63"); Bytes/Benchmarks/CryptoTiming/CryptoTiming.swift secret menu (1, 2, n-1, n-2, low-ones, top, random:SEED, hex) -->

**Statically.** Disassemble a function (`xcrun objdump -d`) and list every conditional branch with its direction
(backward, a loop's, or forward). Each must test a public value (a loop counter, a bounds trap, the stack guard, a
public exponent's bit) or it is a leak, so we trace each forward branch to its compare. For the curves, `multiply`, the
scalar inversion, and the signing step branch only on loop counters, the first window, bounds traps, the stack guard,
the public exponent's bits, and the checks x(kG) ≥ n, r = 0, s = 0, which are public once the signature is. Reading
these lists has its own trap: disassembler operands are not positional by kind, so in `tbz w0, #0x3, 0x38` the target is
the last operand, not the second hex number.
<!-- src: Tools/README.md calls --branches; listings/branches.tsv (Tools/calls BytesCrypto.o PATTERN --branches); Bytes/Benchmarks/RESULTS.md "2026-11-28, latest" ("Statically (Tools/calls --branches, each forward branch traced to its compare): …"); LESSONS.md bullet as named -->

**`constantTimeEquals`.** Comparing a tag with `==` on arrays stops at the first difference. `constantTimeEquals` is
written without an early exit: it XORs the two inputs and ORs the differences together, then tests the result once. The
standalone function in a release build has no data-dependent branch: every conditional branch tests the length (`cmp x1,
x3`, `cbz x1`, `cmp x1, #0x8`, `#0x40`) or a loop counter, the differences are ORed 64 bytes a pass in vectors, then 8,
then 1, and the result is `tst w9, #0xff; cset w0, eq`. It is `@inlinable`, and its inlined copies inside the `open`
functions were not inspected one by one.
<!-- src: listings/constant-time-equals.txt (xcrun objdump --disassemble-symbols of $s11BytesCrypto18constantTimeEqualsySbs7RawSpanV_ADtF, release object of BytesCrypto, Xcode 27.3, Swift 6.4.4); listings/README.md "constantTimeEquals standalone" -->

**By searching memory.** Whether secrets are wiped can be checked too. A program runs an operation, then searches its
own heap and dead stack for the secret's bytes, eight at a time. It gets the secret masked, from another process, so
that it doesn't find its own copy. The first run found 784 such words on the stack after a TLS 1.3 connection; the
latest finds one, of a key that only the handshake used, and it runs as a check ([Fast, Safe Cryptography in Swift,
§4.6](CRYPTO-OPTIMIZATION.md#46-wiping-secrets)).
<!-- src: Bytes SecretScan; Bytes/Benchmarks/RESULTS.md, the table of its findings (M1 Max) -->

**Codegen as an aid.** A script disassembles the hot functions of a release build and checks what their machine code
must hold: the combs' scan must contain `cmeq.2d` and `bit.16b`, no calls, and no `csel` (a selection one limb at a
time), and the hot functions must call none of `_checkIndex`, `swift_allocObject`, or `swift_once`. A "no branch" rule
goes further than a required instruction: it fails if a function has a conditional branch of the listed kinds. The
scalar range check `Residue.init(canonicalWords:)` carries one for `b.lo`, `b.hs`, and their kin, and so do the comb's
recoding of the scalar and the inversions. It guards against the compiler quietly changing what was checked by reading.

| Check | What it sees | What it cannot see |
|---|---|---|
| instruction counts | a secret-dependent loop or path of different length | branches of equal length; addresses; per-instruction timing; anything below its noise |
| branch listing (static) | every conditional branch, whatever the path lengths | memory addresses; instruction timing; code reached through calls it does not list |
| `constantTimeEquals` listing | the standalone function's branches | its inlined copies |
| codegen rules | required instructions present, forbidden calls and branches absent | anything not listed |
| memory search | copies of the secret left on the heap and the dead stack | registers; other threads' stacks; pieces under 8 bytes |
| DIT | operand-dependent instruction timing, for the instructions it covers | branches, addresses, speculation |
<!-- src: Tools/README.md (ct-check: "The exact check is static (Tools/calls --branches); this one catches a secret-dependent loop or path of different length"); LESSONS.md "Instruction counts from proc_pid_rusage…" ("Counts catch paths of different length; equal-length secret branches need the static list"); CryptoComparison/codegen.txt -->

What none of them sees: **cache effects** (instruction counts know nothing of addresses; the scans are there by
construction, not because a check measured them), **microarchitectural timing** of individual instructions beyond what
DIT covers, and **speculation**, where a mispredicted path may touch secret-dependent addresses before it is undone.
These are the limits of the claim: BytesCrypto's private-key operations run the same instructions and branch only on
public values for every secret the checks tried, they read tables by scanning, and they run with DIT set; nothing here
is an independent audit.

## Standards

Each section cites the standard it follows by section number.

| Standard | What it defines | Used in |
|---|---|---|
| [FIPS 197](https://csrc.nist.gov/pubs/fips/197/final) | AES | §3 |
| [SP 800-38A](https://csrc.nist.gov/pubs/sp/800/38/a/final) | Counter mode | §3.4 |
| [SP 800-38D](https://csrc.nist.gov/pubs/sp/800/38/d/final); McGrew and Viega, "The Galois/Counter Mode of Operation (GCM)" (2005), for its test vectors | AES-GCM | §4.1–§4.3 |
| [RFC 8439](https://www.rfc-editor.org/rfc/rfc8439) | ChaCha20, Poly1305, and their AEAD | §4.4–§4.6 |
| [FIPS 180-4](https://csrc.nist.gov/pubs/fips/180-4/upd1/final); NIST's [examples with intermediate values](https://csrc.nist.gov/projects/cryptographic-standards-and-guidelines/example-values) | SHA-1 and SHA-2 | §5.1–§5.2 |
| [FIPS 202](https://csrc.nist.gov/pubs/fips/202/final) | SHA-3 and SHAKE | §5.7 |
| [RFC 2104](https://www.rfc-editor.org/rfc/rfc2104), [RFC 5869](https://www.rfc-editor.org/rfc/rfc5869), [RFC 8018](https://www.rfc-editor.org/rfc/rfc8018), [RFC 7914](https://www.rfc-editor.org/rfc/rfc7914) | HMAC, HKDF, PBKDF2, scrypt | §5.3–§5.6 |
| [SEC 1](https://www.secg.org/sec1-v2.pdf), [FIPS 186-5](https://csrc.nist.gov/pubs/fips/186-5/final), [RFC 6979](https://www.rfc-editor.org/rfc/rfc6979) | Elliptic-curve keys, ECDH, ECDSA, deterministic nonces; EdDSA | §6 |
| [RFC 7748](https://www.rfc-editor.org/rfc/rfc7748) | X25519 | §6.8 |
| [RFC 8032](https://www.rfc-editor.org/rfc/rfc8032) | Ed25519 | §6.9 |
| [RFC 8017](https://www.rfc-editor.org/rfc/rfc8017), [RFC 4055](https://www.rfc-editor.org/rfc/rfc4055) | RSA, PKCS #1 v1.5 and PSS signatures, PSS keys in certificates | §7.1–§7.3, §7.7 |
| [FIPS 203](https://csrc.nist.gov/pubs/fips/203/final) | ML-KEM | §7.8 |
| [RFC 9180](https://www.rfc-editor.org/rfc/rfc9180) | HPKE | §7.4 |
| [RFC 5077](https://www.rfc-editor.org/rfc/rfc5077), [RFC 5246](https://www.rfc-editor.org/rfc/rfc5246), [RFC 7627](https://www.rfc-editor.org/rfc/rfc7627) | TLS 1.2 session resumption and the extended master secret | §7.6 |
| [RFC 9001](https://www.rfc-editor.org/rfc/rfc9001) §4.6, §5, §6 | QUIC: early data, packet and header protection, key updates and limits | §7.6, §7.9 |
| [RFC 6960](https://www.rfc-editor.org/rfc/rfc6960), [RFC 6066](https://www.rfc-editor.org/rfc/rfc6066) §8 | OCSP, and stapling its response in TLS | §7.5 |
| [RFC 7292](https://www.rfc-editor.org/rfc/rfc7292), [RFC 8018](https://www.rfc-editor.org/rfc/rfc8018) | PKCS #12 and encrypted private keys | §7.5 |
| [SP 800-67](https://csrc.nist.gov/pubs/sp/800/67/r2/final), [RFC 2268](https://www.rfc-editor.org/rfc/rfc2268) | Triple DES and RC2, read only for old key files | §7.5 |
| [ITU-T X.690](https://www.itu.int/rec/T-REC-X.690), [RFC 5280](https://www.rfc-editor.org/rfc/rfc5280), [RFC 7468](https://www.rfc-editor.org/rfc/rfc7468) | DER, X.509 certificates, PEM | §7.5 |
| [RFC 8446](https://www.rfc-editor.org/rfc/rfc8446), [RFC 8448](https://www.rfc-editor.org/rfc/rfc8448) | TLS 1.3 and its example traces | §7.6 |
| [Arm A64 instruction set](https://developer.arm.com/documentation/ddi0602/latest) | `AESE`, `AESMC`, `PMULL`, `SHA256H`, `SHA512H`, `EOR3`, `RAX1`, `XAR`, `BCAX`, `UMULH`, `ADCS`, and the `DIT` register | §8, §9 |
| Apple, [Writing ARM64 code for Apple platforms](https://developer.apple.com/documentation/xcode/writing-arm64-code-for-apple-platforms) | Data-independent timing on Apple silicon | §9.3 |

## Glossary

Each term is bold where the text first defines it; this list collects them alphabetically. More terms about the
processor and the compiler (register renaming, speculation) are in the [glossary of Swift to
Silicon](FOUNDATIONS.md#glossary), and BytesCrypto's APIs and the techniques that make them fast in the [glossary of
Fast, Safe Cryptography in Swift](CRYPTO-OPTIMIZATION.md#glossary).

- **Absorb, squeeze**: a sponge's two phases: XOR each input block into the state and permute, then read output from the
  state, permuting between blocks ([§5.7](#57-sha-3-and-the-sponge)).
- **Additional data (k′), hedged signature**: bytes that RFC 6979 §3.6 lets a signer mix into the nonce's derivation;
  with random k′ the signature is hedged: k is random if the random generator works, and still RFC 6979's,
  unpredictable without the private key, if it fails ([§6.7](#67-ecdsa-and-its-nonces)).
- **Addition chain**: a fixed sequence of squarings and products that computes one fixed power; for P-256's p − 2, 255
  squarings and 12 products, where a 4-bit window would take 252 squarings and 46 products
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
- **`bcax`**: the SHA-3 extension's a ⊕ (b ∧ ¬c), Keccak's χ in one instruction ([§8.4](#84-sha-instructions)).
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
- **Cache effects, microarchitectural timing**: what none of our constant-time checks sees: which cache
  lines a computation touches, and how long single instructions take beyond what DIT covers
  ([§9.5](#95-how-we-check-it-and-what-the-checks-cannot-see)).
- **Carry, borrow**: the bit an addition of two limbs passes into the next limb's sum; the bit a subtraction takes from
  the next limb ([§2.2](#22-big-integers-as-limbs)).
- **Carry chain**: additions that each wait for the carry of the one before, a dependency chain of one link per `adcs`;
  splitting one into two halves it ([§8.6](#86-integer-multiply-carries-and-flags)).
- **Carry flag (C)**: the condition flag that `adds` sets and `adcs` reads; there is one, so the compiler may save and
  restore it when two carry chains interleave ([§8.6](#86-integer-multiply-carries-and-flags)).
- **Carry-less multiplication**: long multiplication of polynomials over GF(2), with XOR in place of addition; `pmull`
  does 64 × 64 bits in one instruction ([§4.2](#42-gf2-and-ghash)).
- **Certificate**: a public key bound to a name by an issuer's signature, trusted through a chain of issuers up to a
  root ([§1.5](#15-public-keys-agreement-signatures-encryption-certificates)).
- **Chain**: instructions that each need the result of the one before, which therefore run one after another
  ([§8](#8-the-hardware-armv8s-cryptography-instructions)).
- **Chains needed, Little's law**: the independent chains it takes to keep an instruction's units busy, latency ×
  throughput: about 11 for the fused AES pair ([§8.2](#82-aes-aese-aesmc-and-why-twelve-blocks),
  [§8.8](#88-chains-and-throughput-side-by-side)).
- **Chinese remainder theorem (CRT)**: a number modulo p·q is fixed by its residues modulo p and q; RSA signs with two
  half-size exponentiations and combines them ([§7.7](#77-rsa-signing-and-the-chinese-remainder-theorem)).
- **Clamping**: clearing or setting fixed bits of a secret before use. Poly1305 clears bits of r (the top four of bytes
  3, 7, 11, and 15, the bottom two of bytes 4, 8, and 12), leaving 106 free bits so that the limb products fold exactly
  ([§4.5](#45-poly1305-the-field-2--5)); X25519 clears its scalar's lowest three bits and bit 255 and sets bit 254
  ([§6.8](#68-curve25519-and-x25519)).
- **Cofactor**: a curve's order divided by its generator's order; 1 for P-256, P-384, and P-521, so a public key needs
  only to be other than ∞, have coordinates below p, and lie on the curve ([§6.1](#61-the-group-law)); 8 for Curve25519
  ([§6.8](#68-curve25519-and-x25519)).
- **Column round, diagonal round, double round**: ChaCha20's quarter round applied to each column of its 4 × 4 state; to
  each diagonal; one of each, of which ChaCha20 runs ten ([§4.4](#44-chacha20-add-rotate-xor)).
- **Comb (fixed-base, signed)**: scalar multiplication of the fixed generator from precomputed sums of its multiples.
  The scalar's digits are all +1 or −1; a block's six teeth pick one of 32 sums and a sign, and a few passes share the
  table: on P-256 44 mixed additions and 3 doublings over 21 KB ([§6.4](#64-scalar-multiplication)).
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
- **CRL (certificate revocation list)**: a CA's signed list of the serial numbers it has revoked
  ([§7.5](#75-der-pem-and-x509)).
- **Cyclic group, generator, base point**: a group whose elements are all powers of one element; that element; on a
  curve, the fixed generator G from which public keys d·G are made ([§2.1](#21-modular-arithmetic-groups-and-fields),
  [§6.2](#62-p-256-and-p-384)).
- **Dead store, `secureZero`**: a store to memory about to be freed or go out of scope, which the optimizer may delete;
  BytesCrypto wipes secrets with `secureZero`, which calls `memset_s` or `explicit_bzero` ([§9.2](#92-techniques)).
- **Dead stack**: the frames of functions that have returned, which keep what was in them, keys included, until
  something is written over them ([§9.2](#92-techniques)).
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
- **Divstep, safegcd**: safegcd is Bernstein and Yang's inversion by a gcd computed in small steps, divsteps, each
  decided by a counter and the lowest bit; with a fixed number of steps and masks it is constant time
  ([§6.5](#65-field-inversion-and-square-roots)).
- **Domain byte**: the bits appended before SHA-3's padding (0x06 for SHA-3, 0x1F for SHAKE), so that the two families
  never give the same output for the same input ([§5.7](#57-sha-3-and-the-sponge)).
- **Double-and-add**: scalar multiplication reading k's bits from the top, doubling for every bit and adding P for every
  1 bit; its operations reveal k, so it is unusable for secrets ([§6.4](#64-scalar-multiplication)).
- **ECB (electronic codebook)**: encrypting each block separately; equal plaintext blocks give equal ciphertext blocks,
  so the ciphertext shows the plaintext's repetitions ([§1.2](#12-confidentiality-block-ciphers-stream-ciphers-modes)).
- **ECDH (elliptic-curve Diffie–Hellman)**: key agreement on a curve: A computes d_A·Q_B, B computes d_B·Q_A, and the
  shared secret is the x-coordinate of d_A·d_B·G, input to a KDF and never a key itself ([§6.6](#66-ecdh)).
- **ECDSA**: signatures on a curve: r = x(k·G) mod n and s = k⁻¹·(e + r·d) mod n for a nonce k and digest e, verified by
  checking that x(u₁·G + u₂·Q) mod n = r ([§6.7](#67-ecdsa-and-its-nonces)).
- **Ed25519**: the signature scheme of RFC 8032 on a twisted Edwards form of Curve25519, with a nonce derived from the
  private key and the message ([§6.9](#69-edwards-curves-and-ed25519)).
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
  round key, and SHA-3 for θ's column parities ([§8.1](#81-what-the-cpu-provides-and-how-code-asks),
  [§8.4](#84-sha-instructions)).
- **Extended Euclidean algorithm**: Euclid's repeated divisions, tracking each remainder as a multiple of a modulo n,
  which yields a⁻¹; its sequence of steps depends on a ([§2.1](#21-modular-arithmetic-groups-and-fields)).
- **Extract, expand (HKDF)**: HKDF's two steps: PRK = HMAC(salt, IKM) condenses a nonuniform secret into one
  pseudorandom key; expand stretches a PRK into outputs, each bound to its use by an info string ([§5.4](#54-hkdf)).
- **Fault attack**: making a computation err and learning a secret from the wrong answer; one faulty half of an RSA-CRT
  signature reveals a prime, so the signature is checked before it is returned
  ([§7.7](#77-rsa-signing-and-the-chinese-remainder-theorem)).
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
- **Forward secrecy**: a later leak of a long-lived secret does not open earlier recorded connections
  ([§7.6](#76-tls-13-the-key-schedule-and-the-record-layer)).
- **Fujisaki-Okamoto transform**: decapsulation re-encrypts what it decrypted and accepts only if it gets the same
  ciphertext ([§7.8](#78-ml-kem-key-encapsulation-on-lattices)).
- **Fusion**: Apple's cores issuing an `aese` and the `aesmc` right after it, on the same register, as one operation:
  2.7 cycles of latency and 3.9 pairs a cycle ([§8.2](#82-aes-aese-aesmc-and-why-twelve-blocks)).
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
- **Header protection**: QUIC's masking of the packet number and part of the first byte, with a mask made from a sample
  of the ciphertext ([§7.9](#79-quic-packet-and-header-protection)).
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
- **Hybrid key exchange**: running two key exchanges and deriving from both secrets, so that breaking one is not enough;
  TLS's X25519MLKEM768 ([§7.8](#78-ml-kem-key-encapsulation-on-lattices)).
- **Identifier octet**: a DER element's first byte: two class bits, the constructed bit, and a five-bit tag number
  ([§7.5](#75-der-pem-and-x509)).
- **Implicit rejection**: answering a bad ML-KEM ciphertext with an unrelated secret derived from a private value,
  chosen by a mask, instead of an error ([§7.8](#78-ml-kem-key-encapsulation-on-lattices)).
- **Indistinguishable**: what a cipher's promise comes to: nobody who may ask it as much as they like can tell it from a
  random permutation better than by tossing a coin ([§1.2](#12-confidentiality-block-ciphers-stream-ciphers-modes)).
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
- **Keccak-f[1600]**: SHA-3's permutation of a 1,600-bit state, 25 words of 64 bits, in 24 rounds of five steps
  ([§5.7](#57-sha-3-and-the-sponge)).
- **KEM (key encapsulation mechanism)**: gives the sender a fresh shared secret and an encapsulated key to send, from
  which only the recipient can recover the same secret; HPKE builds one from ECDH ([§7.4](#74-hpke-rfc-9180-base-mode)),
  and ML-KEM is one built on lattices ([§7.8](#78-ml-kem-key-encapsulation-on-lattices)).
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
  for one counter value ([§1.2](#12-confidentiality-block-ciphers-stream-ciphers-modes),
  [§4.4](#44-chacha20-add-rotate-xor)).
- **KeyUpdate**: TLS 1.3's move to the next traffic secret (label "traffic upd"); a sealer made from a traffic secret
  sends one before the record limit ([§7.6](#76-tls-13-the-key-schedule-and-the-record-layer)).
- **Labeled extract, labeled expand, suite_id**: HPKE's HKDF calls, with "HPKE-v1", the suite's identifier, and a label
  prefixed to their input (expand prefixes the output length too), so values derived for different roles or suites
  never coincide ([§7.4](#74-hpke-rfc-9180-base-mode)).
- **Latency, throughput**: how many cycles pass until an instruction's result can be used; how many of the instruction
  can start in a cycle ([§8](#8-the-hardware-armv8s-cryptography-instructions)).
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
- **Mixed addition**: adding an affine point (Z = 1) to a Jacobian one, 8M + 3S instead of 12M + 4S in BytesCrypto; why
  precomputed tables are stored affine ([§6.3](#63-coordinates-affine-projective-jacobian)).
- **Mode of operation**: a way to use a block cipher on messages of any length
  ([§1.2](#12-confidentiality-block-ciphers-stream-ciphers-modes)).
- **Modified Jacobian coordinates**: a point's X, Y, and Z with a fourth number, −3Z⁴, which shortens the wait inside a
  run of doublings ([§6.3](#63-coordinates-affine-projective-jacobian)).
- **Modular inverse**: a⁻¹ with a·a⁻¹ ≡ 1 (mod n), which exists exactly when gcd(a, n) = 1
  ([§2.1](#21-modular-arithmetic-groups-and-fields)).
- **Module learning with errors**: recovering a secret vector of polynomials from linear equations in it that carry
  small random errors; ML-KEM's hard problem ([§7.8](#78-ml-kem-key-encapsulation-on-lattices)).
- **Montgomery curve, Montgomery ladder**: a curve v² = u³ + Au² + u, and the scalar multiplication on it that uses only
  u and does the same two operations for every bit ([§6.8](#68-curve25519-and-x25519)).
- **Montgomery form, REDC**: a held as a·R mod n, R a power of two above n; REDC(t) = (t + m·n)/R with
  m = (t mod R)·n′ mod R, less n if it is at least n: t·R⁻¹ mod n with no division by n ([§2.3](#23-montgomery-form)).
- **M, S**: the costs of curve formulas in field multiplications and field squarings, as in 4M + 4S for a doubling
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
- **Number-theoretic transform (NTT)**: a Fourier transform over integers modulo a prime, which turns polynomial
  multiplication into many small independent products ([§7.8](#78-ml-kem-key-encapsulation-on-lattices)).
- **OAEP**: RSA's encryption padding that masks the whole block with a random seed, so that a changed ciphertext is
  always noticed ([§7.10](#710-rsa-encryption-and-padding-oracles)).
- **OBJECT IDENTIFIER (OID)**: a path of numbers naming an algorithm or attribute, each in base-128 digits, the first
  two packed as 40·a + b ([§7.5](#75-der-pem-and-x509)).
- **OCSP response, stapling**: a signed statement that a certificate is good, revoked, or unknown; a TLS server sending
  it along with its certificate ([§7.5](#75-der-pem-and-x509)).
- **Operand scanning, CIOS**: multiplying limbs row by row, each row a·bᵢ added to the sum at offset i, two carry chains
  a row; coarsely integrated operand scanning, which interleaves each row of the product with a row of Montgomery
  reduction and is how RSA and the scalars multiply ([§2.2](#22-big-integers-as-limbs)).
- **Order**: of a group, its number of elements (on a curve, its points with ∞, n); of an element, the smallest k > 0
  with gᵏ = 1, or with k·P = ∞ for a point, which divides the group's order
  ([§2.1](#21-modular-arithmetic-groups-and-fields), [§6.1](#61-the-group-law)).
- **Padding oracle, implicit rejection**: anything that tells an attacker whether a ciphertext was padded right; and the
  remedy of returning a made-up message in place of an error ([§7.10](#710-rsa-encryption-and-padding-oracles)).
- **Partial products**: the n² limb products aⱼ·bᵢ of a schoolbook product, each two limbs wide, belonging at limb
  position i + j ([§2.2](#22-big-integers-as-limbs)).
- **Partly reduced**: kept congruent to the true value modulo p but not always below p, with the full reduction left to
  the end, as Poly1305's h is ([§4.5](#45-poly1305-the-field-2--5)).
- **Password hash**: a deliberately expensive derivation of a key from a password, which cannot add entropy but makes
  each offline guess costly ([§1.4](#14-keys-from-other-keys-kdfs-and-password-hashing), [§5.5](#55-pbkdf2)).
- **PBKDF2**: a password hash that XORs c chained HMACs of the password and salt into each output block
  ([§5.5](#55-pbkdf2)).
- **PEM**: DER in Base64 between `-----BEGIN label-----` and `-----END label-----` lines ([§7.5](#75-der-pem-and-x509)).
- **Permutation**: a mapping of a set onto itself that can be undone; a block cipher is one for each key, and SHA-3 is
  built on one without a key ([§1.2](#12-confidentiality-block-ciphers-stream-ciphers-modes),
  [§5.7](#57-sha-3-and-the-sponge)).
- **Plaintext, ciphertext**: the message to protect; what an encryption makes of it
  ([§1.1](#11-primitives-keys-and-nonces)).
- **`pmull`, `pmull2`**: ARMv8's carry-less multiplications of the low or the high 64-bit lanes of two registers into
  128 bits; four per GHASH product and two per reduction ([§8.3](#83-pmull-and-ghash)).
- **Point at infinity (∞)**: the extra point of an elliptic curve, the identity of its group
  ([§6.1](#61-the-group-law)).
- **Poly1305, one-time key**: the polynomial MAC over the integers modulo 2¹³⁰ − 5, h ← (h + block)·r and tag
  (h + s) mod 2¹²⁸; its key (r, s), which may authenticate only one message, and which ChaCha20-Poly1305 takes from
  ChaCha20's block 0 ([§4.5](#45-poly1305-the-field-2--5)).
- **Positive control**: a case known to differ, run with a check to show that the check can fail; for the instruction
  counts, ECDSA verification over different digests ([§9.5](#95-how-we-check-it-and-what-the-checks-cannot-see)).
- **Preimage, second-preimage, collision resistance**: nobody can find an input with a given digest; another input with
  a given input's digest; any two inputs with one digest ([§1.3](#13-integrity-hashes-macs-aead)).
- **Primitive**: a function with a security promise stated against an attacker, such as a cipher, a hash, or a
  signature ([§1.1](#11-primitives-keys-and-nonces)).
- **Product scanning**: multiplying limbs column by column, every product of result limb k added into a three-limb
  accumulator, one carry chain ([§2.2](#22-big-integers-as-limbs)).
- **R² mod n**: the per-modulus constant whose Montgomery product with a gives a's Montgomery form, REDC(a·R²) = a·R
  ([§2.3](#23-montgomery-form)).
- **Rate, capacity**: the part of a sponge's state that input and output touch, and the hidden part, which sets the
  security ([§5.7](#57-sha-3-and-the-sponge)).
- **`rax1`, `xar`**: the SHA-3 extension's a ⊕ (b rotated left by 1), and (a ⊕ b) rotated by a constant, on 64-bit
  lanes; ChaCha20 uses `xar` too ([§8.4](#84-sha-instructions), [§8.5](#85-neon-for-arx-chacha20-across-lanes)).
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
- **SHAKE, extendable-output function**: SHA-3's sponge read for as long as the caller wants
  ([§5.7](#57-sha-3-and-the-sponge)).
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
  PSTATE.DIT; `timingsafe_enable_if_supported()`, which BytesCrypto calls, issues it
  ([§9.3](#93-data-independent-timing)).
- **SPKI (SubjectPublicKeyInfo)**: the DER structure holding a public key with its algorithm identifier, in
  certificates and in PEM "PUBLIC KEY" files ([§7.5](#75-der-pem-and-x509)).
- **Sponge**: the construction of SHA-3: a large state that absorbs input into part of itself and is squeezed for output
  ([§5.7](#57-sha-3-and-the-sponge)).
- **Square-and-multiply**: exponentiation reading the exponent's bits from the top, squaring for each bit after the
  first and multiplying by the base for each 1 bit ([§2.1](#21-modular-arithmetic-groups-and-fields)).
- **State (AES)**: the 16-byte block as a 4 × 4 grid of bytes, filled column by column
  ([§3.1](#31-the-structure-of-aes)).
- **Stitching**: doing a cipher's work and its MAC's in one loop, so that each fills the units that the other leaves
  free ([§8.3](#83-pmull-and-ghash)).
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
- **Twisted Edwards curve**: a curve −x² + y² = 1 + d·x²y² (the form Ed25519 uses), whose addition formula has no
  special cases ([§6.9](#69-edwards-curves-and-ed25519)).
- **Two-time pad**: one keystream used for two messages, so that the XOR of the ciphertexts is the XOR of the
  plaintexts ([§1.2](#12-confidentiality-block-ciphers-stream-ciphers-modes)).
- **Universal hash**: a keyed hash under which any two different messages collide for few keys, such as a polynomial
  evaluated at a secret point ([§4.1](#41-authenticating-with-a-polynomial-universal-hashing)).
- **Variable-time instruction, early exit**: an instruction that takes longer for some operands (division on many
  CPUs); a comparison that stops at the first difference ([§9.1](#91-what-can-leak)).
- **Window (reduction)**: the four limbs that P-256's reduction works on, which move up the product by one limb a round
  ([§2.3](#23-montgomery-form)).
- **X.509**: the DER format of certificates (RFC 5280): a TBSCertificate, its signature algorithm, and the signature
  ([§7.5](#75-der-pem-and-x509)).
- **X9.63 representation**: a public point's uncompressed encoding, `04` ‖ x ‖ y; the compressed form is `02` or `03`
  (y's parity) ‖ x ([§6.2](#62-p-256-and-p-384)).
- **xtime**: multiplication by x in GF(2⁸): a shift left by one bit, then an XOR with `0x1B` if bit 7 was set
  ([§3.2](#32-gf2-another-field-behind-subbytes-and-mixcolumns)).

## Further reading

- [Swift to Silicon](FOUNDATIONS.md): pipelines, vector registers, dependency chains, and how to read the listings on
  this page.
- [Fast, Safe Cryptography in Swift](CRYPTO-OPTIMIZATION.md): BytesCrypto's APIs, how each primitive is made fast, and
  every comparison with other libraries.
- [Fast Networking in Swift](NETWORKING.md): TLS and QUIC at work, with the keys and records of §7.
- Boneh and Shoup, [A Graduate Course in Applied Cryptography](https://toc.cryptobook.us/), a book to download: the
  definitions and the proofs that this page leaves out.
<!-- src: https://toc.cryptobook.us/ (title, authors, PDF download) -->
- Bernstein and Lange, [Explicit-Formulas Database](https://hyperelliptic.org/EFD/): formulas for points on curves of
  every shape and in every kind of coordinates, with their costs.
- Bernstein and Yang, "Fast constant-time gcd computation and modular inversion" (2019): the divsteps of §6.5.
- Hamburg, "Fast and compact elliptic-curve cryptography": the signed comb of §6.4, in its section 3.3.
<!-- src: https://hyperelliptic.org/EFD/; the paper's title from Bytes/Sources/BytesCrypto/SafeGCD.swift's header -->
- Apple, [Writing ARM64 code for Apple
  platforms](https://developer.apple.com/documentation/xcode/writing-arm64-code-for-apple-platforms): Data Independent
  Timing.
