// AWS-LC (Homebrew's `aws-lc`) for the comparison: the calls the rows make, under names of our own. Its headers and
// BoringSSL's declare the same names, so only awslc.c sees them. (The libraries' symbols don't clash: swift-crypto's
// BoringSSL has a prefix on every one, and AWS-LC's come from its dylib.)
//
// Everything that returns `int` returns 1 for success. Keys and contexts are made once by the `_new` functions, as the
// other libraries' are, and never freed by the rows.
#ifndef AWSLC_H
#define AWSLC_H
#include <stddef.h>
#include <stdint.h>

/// The version the dylib that's loaded says it is.
const char *_Nonnull awslc_version(void);

typedef enum { awslc_aes_128_gcm, awslc_aes_192_gcm, awslc_aes_256_gcm, awslc_chacha20_poly1305 } awslc_aead;
/// `EVP_AEAD_CTX`: what AWS-LC's TLS and aws-lc-rs use.
void *_Nonnull awslc_aead_new(awslc_aead algorithm, const uint8_t *_Nonnull key, size_t key_count);
void awslc_aead_free(void *_Nonnull context);
/// Seals in place, the tag apart (`EVP_AEAD_CTX_seal_scatter`).
int awslc_aead_seal(const void *_Nonnull context, uint8_t *_Nonnull message, size_t count, const uint8_t *_Nonnull nonce, const uint8_t *_Nonnull aad, size_t aad_count, uint8_t *_Nonnull tag);
/// Opens in place, the tag apart (`EVP_AEAD_CTX_open_gather`).
int awslc_aead_open(const void *_Nonnull context, uint8_t *_Nonnull message, size_t count, const uint8_t *_Nonnull nonce, const uint8_t *_Nonnull aad, size_t aad_count, const uint8_t *_Nonnull tag);

/// An AES key's schedule; `awslc_aes_schedule_count` bytes, aligned to 16.
size_t awslc_aes_schedule_count(void);
int awslc_aes_set_encrypt_key(void *_Nonnull schedule, const uint8_t *_Nonnull key, int bits);
void awslc_aes_ctr(const void *_Nonnull schedule, const uint8_t *_Nonnull input, uint8_t *_Nonnull output, size_t count, const uint8_t *_Nonnull iv);

/// SHA-1, SHA-224, SHA-256, SHA-384, and SHA-512, by their digests' sizes.
void awslc_hash(int digest_count, const uint8_t *_Nonnull message, size_t count, uint8_t *_Nonnull digest);
void awslc_hmac(int digest_count, const uint8_t *_Nonnull key, size_t key_count, const uint8_t *_Nonnull message, size_t count, uint8_t *_Nonnull tag);

void awslc_x25519_public(uint8_t *_Nonnull public_key, const uint8_t *_Nonnull private_key);
int awslc_x25519(uint8_t *_Nonnull secret, const uint8_t *_Nonnull private_key, const uint8_t *_Nonnull peer);
int awslc_ed25519_sign(uint8_t *_Nonnull signature, const uint8_t *_Nonnull message, size_t count, const uint8_t *_Nonnull private_key);
int awslc_ed25519_verify(const uint8_t *_Nonnull signature, const uint8_t *_Nonnull message, size_t count, const uint8_t *_Nonnull public_key);

/// P-256 (32) or P-384 (48): a key from its X9.63 public form, and its scalar if there is one.
void *_Nonnull awslc_ec_new(int byte_count, const uint8_t *_Nullable scalar, const uint8_t *_Nonnull public_key);
void awslc_ec_free(void *_Nonnull key);
/// A new key, its public half written in X9.63 form.
int awslc_ec_generate(int byte_count, uint8_t *_Nonnull public_key);
/// The public half of a scalar, in X9.63 form.
int awslc_ec_public(int byte_count, const uint8_t *_Nonnull scalar, uint8_t *_Nonnull public_key);
int awslc_ecdh(const void *_Nonnull key, const void *_Nonnull peer, uint8_t *_Nonnull secret, size_t count);
/// ECDSA of a digest; signatures in DER, the only form AWS-LC's one-shot call has. At most 104 bytes.
int awslc_ecdsa_sign(const void *_Nonnull key, const uint8_t *_Nonnull digest, size_t digest_count, uint8_t *_Nonnull signature, size_t *_Nonnull signature_count);
int awslc_ecdsa_verify(const void *_Nonnull key, const uint8_t *_Nonnull digest, size_t digest_count, const uint8_t *_Nonnull signature, size_t signature_count);

/// RSA keys from their PKCS #1 forms.
void *_Nullable awslc_rsa_public_new(const uint8_t *_Nonnull der, size_t count);
void *_Nullable awslc_rsa_private_new(const uint8_t *_Nonnull der, size_t count);
void awslc_rsa_free(void *_Nonnull key);
/// Of a SHA-256 digest: PKCS #1 v1.5, or PSS with a 32-byte salt.
int awslc_rsa_sign(void *_Nonnull key, int is_pss, const uint8_t *_Nonnull digest, uint8_t *_Nonnull signature, size_t signature_count);
int awslc_rsa_verify(void *_Nonnull key, int is_pss, const uint8_t *_Nonnull digest, const uint8_t *_Nonnull signature, size_t signature_count);

/// ML-KEM-768: a context for a private key from its 64-byte seed.
void *_Nonnull awslc_mlkem768_new(const uint8_t *_Nonnull seed);
void awslc_mlkem768_free(void *_Nonnull context);
int awslc_mlkem768_generate(uint8_t *_Nonnull public_key);
int awslc_mlkem768_encapsulate(const uint8_t *_Nonnull public_key, uint8_t *_Nonnull ciphertext, uint8_t *_Nonnull secret);
int awslc_mlkem768_decapsulate(void *_Nonnull context, const uint8_t *_Nonnull ciphertext, uint8_t *_Nonnull secret);
#endif
