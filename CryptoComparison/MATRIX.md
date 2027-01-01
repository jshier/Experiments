# Which implementations each row has

BytesCrypto (`Bytes`) against the libraries that have the primitive. **core**: keys set up outside the timed call, the
caller's buffers, digests given where the API allows; **API**: the library's natural one-shot call (allocating results
where it allocates). A row without a competitor isn't counted as won. `Tests/ContestantsTests` checks the results
(each output poisoned before its run): hashes, MACs, key derivations, ciphers, public keys, and shared secrets byte for
byte against BoringSSL's; signatures verified by ours; AEAD and HPKE opens against the plaintext; RSA and X.509
verifications by their verdicts. Not checked beyond running: HPKE seal (randomized: only the open of a fixed sealing
is compared), X.509 parse (the libraries keep different parts), key generation (each library's own checks), and key
parsing past a fingerprint (DER: BoringSSL's return code only).

| Primitive (sizes) | Kind | Bytes | CryptoKit | Security / CommonCrypto | BoringSSL (C) | AWS-LC (C) | swift-crypto (on BoringSSL) |
|---|---|:-:|:-:|:-:|:-:|:-:|:-:|
| SHA-1, SHA-256, SHA-384, SHA-512 (64 B, 1 MB) | API | ✓ | ✓ | CommonCrypto | ✓ | ✓ | ✓ |
| SHA-224 (64 B, 1 MB) | API | ✓ | — | CommonCrypto | ✓ | ✓ | — |
| HMAC over each (64 B, 1 MB) | API | ✓ | ✓ (not SHA-224) | CommonCrypto | ✓ | ✓ | ✓ (not SHA-224) |
| HKDF-SHA-256 (32 B) | API | ✓ | ✓ | — | ✓ | — | ✓ |
| PBKDF2-HMAC-SHA-1 ×1000 (20, 66 B), -SHA-256 (32 B) | API | ✓ | — | CommonCrypto | ✓ | — | ✓ (`unsafeUncheckedRounds`) |
| scrypt N=2¹⁴ r=8 p=1, 4 | API (16 MB of memory made in every call, by everybody) | ✓ | — | — | ✓ | — | ✓ |
| scrypt "memory kept" (the rows of before 2026-12-30), and p=4 on 4 lanes | core | ✓ | — | — | — | — | — |
| AES-128/256-CTR "new key" (1 KB, 1 MB) | API (the key's schedule made in every call, by everybody) | ✓ | — | CommonCrypto | ✓ | ✓ | ✓ |
| AES-128/256-CTR (1 KB, 1 MB) | core (keys kept) | ✓ | — | CommonCrypto (one cryptor that runs on: nothing resets one in counter mode) | ✓ | ✓ | — (it takes no schedule) |
| AES-128/256-CBC decryption (1 KB, 1 MB) | core (keys and cryptors kept) | ✓ | — | CommonCrypto | ✓ | — | — |
| QUIC header protection, one mask (AES-128, AES-256, ChaCha20) | core (keys kept) | ✓ | — | CommonCrypto (AES) | ✓ | — | — |
| AES-128/192/256-GCM, ChaCha20-Poly1305 seal (0, 16, 64, 1,350, 1,373 B, 16 KB, 1 MB) | core (Bytes, BoringSSL, AWS-LC: keys kept, in place) / API (CryptoKit, swift-crypto: a `SymmetricKey` is only bytes, so each call makes the schedule, and new `Data`) | ✓ | ✓ | — | ✓ | ✓ (tag apart) | ✓ |
| … open (same sizes; the ciphertext restored first, for all) | as seal | ✓ | ✓ | — | ✓ | ✓ | ✓ |
| AES-GCM, ChaCha20-Poly1305 seal, open, AES-CTR on the performance cores' lanes (1 MB, 16 MB) | core | ✓ | — | — | — | — | — |
| P-256, P-384 key generation | API | ✓ | ✓ | Security | ✓ | ✓ | ✓ |
| … public key from private | API | ✓ | ✓ | — (Security's private form with the scalar carries the point, which it copies: 6 µs for either curve, nothing derived) | ✓ | ✓ | ✓ |
| … ECDH | core | ✓ | ✓ | Security | ✓ | ✓ | ✓ |
| … sign digest (hedged / randomized) | core | ✓ (raw) | ✓ (raw) | Security (DER) | ✓ (P1363) | ✓ (DER) | ✓ (raw) |
| … sign message (64 B) | API | ✓ | ✓ | Security | ✓ (hashed first) | ✓ (hashed first) | ✓ |
| … verify digest, verify message | core / API | ✓ | ✓ | Security | ✓ | ✓ | ✓ |
| X25519 public key from private (key made from 32 bytes), shared secret | API | ✓ | ✓ | — | ✓ | ✓ | ✓ |
| Ed25519 sign, verify (64 B; keys made beforehand; CryptoKit's and swift-crypto's signing randomized) | API | ✓ | ✓ | — | ✓ | ✓ | ✓ |
| RSA-2048/3072/4096 verify PKCS #1 v1.5, PSS (SHA-256, 64 B) | API | ✓ | — | Security | ✓ (hashed first) | ✓ (hashed first) | ✓ |
| … public key parse (PKCS #1) | API | ✓ | — | Security | ✓ | ✓ | ✓ |
| … parse and verify PKCS #1 v1.5 (a library deferring Montgomery setup to the first verification pays it here) | API | ✓ | — | Security | ✓ | ✓ | ✓ |
| RSA-2048/3072/4096 sign PKCS #1 v1.5, PSS (SHA-256 digest, 32-byte random salt, key kept) | API | ✓ | — | Security | ✓ | ✓ | ✓ |
| P-521 public key from private (not Security), ECDH, sign digest, verify digest (SHA-512) | API | ✓ | ✓ | Security | ✓ | — | ✓ |
| HPKE P-256 / HKDF-SHA-256 / AES-256-GCM seal, open (32 B, setup included; BoringSSL's recipient key made once) | API | ✓ | ✓ | — | ✓ | — | ✓ |
| ML-KEM-768 generate key, parse key and encapsulate, decapsulate (key kept) | API | ✓ | ✓ | — | ✓ | ✓ | ✓ |
| X.509 parse (Apple Root CA G3, ACCVRAIZ1) | API | ✓ | — | Security | ✓ | — | — |
| X.509 parse and self-signature check | API | ✓ | — | — | ✓ | — | — |
| P-256 public key DER parse | API | ✓ | ✓ | — | ✓ | — | ✓ |
| P-256 public key PEM parse | API | ✓ | ✓ | — | — | — | ✓ |

BoringSSL is swift-crypto's copy, compiled for this CPU (`-O3 -mcpu=native`); AWS-LC is Homebrew's, by its one-shot functions and `EVP_AEAD` (`Sources/CAWSLC`), and has more than the rows it's in: a dash
there says "not measured", as it does for CommonCrypto's one-shot hashes of other rows. Two asymmetries are left, both against the others: CryptoKit's, Security's, and swift-crypto's results
are new objects, and Security's keys go through its own layers.

Not compared (no competitor's API): TLS 1.3's key schedule and record protection (BytesCompression's
`CompressionBenchmarks` measures them), DER and PEM beyond keys.

Every build of Bytes runs against BoringSSL with its assembly (`bench --reference asm`); the portable builds also against
its portable C (`--reference noasm`), the competitor they're judged against. CryptoKit, Security, and CommonCrypto are
always the hardware's.
