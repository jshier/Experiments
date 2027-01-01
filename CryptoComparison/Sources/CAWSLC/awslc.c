#include "awslc.h"
#if !__has_include(<openssl/is_awslc.h>)
#error "CryptoComparison needs AWS-LC: brew install aws-lc"
#endif
#include <openssl/aead.h>
#include <openssl/aes.h>
#include <openssl/crypto.h>
#include <openssl/curve25519.h>
#include <openssl/ec_key.h>
#include <openssl/ecdh.h>
#include <openssl/ecdsa.h>
#include <openssl/evp.h>
#include <openssl/experimental/kem_deterministic_api.h>
#include <openssl/hmac.h>
#include <openssl/nid.h>
#include <openssl/rsa.h>
#include <openssl/sha.h>
#include <stdlib.h>
#include <string.h>

const char *awslc_version(void) { return OpenSSL_version(OPENSSL_VERSION); }

static const EVP_AEAD *aead(awslc_aead algorithm) {
    switch (algorithm) {
    case awslc_aes_128_gcm: return EVP_aead_aes_128_gcm();
    case awslc_aes_192_gcm: return EVP_aead_aes_192_gcm();
    case awslc_aes_256_gcm: return EVP_aead_aes_256_gcm();
    case awslc_chacha20_poly1305: return EVP_aead_chacha20_poly1305();
    }
    abort();
}
void *awslc_aead_new(awslc_aead algorithm, const uint8_t *key, size_t key_count) {
    EVP_AEAD_CTX *context = EVP_AEAD_CTX_new(aead(algorithm), key, key_count, 16);
    if (!context) abort();
    return context;
}
void awslc_aead_free(void *context) { EVP_AEAD_CTX_free(context); }
int awslc_aead_seal(const void *context, uint8_t *message, size_t count, const uint8_t *nonce, const uint8_t *aad, size_t aad_count, uint8_t *tag) {
    size_t tag_count;
    return EVP_AEAD_CTX_seal_scatter(context, message, tag, &tag_count, 16, nonce, 12, message, count, NULL, 0, aad, aad_count);
}
int awslc_aead_open(const void *context, uint8_t *message, size_t count, const uint8_t *nonce, const uint8_t *aad, size_t aad_count, const uint8_t *tag) {
    return EVP_AEAD_CTX_open_gather(context, message, nonce, 12, message, count, tag, 16, aad, aad_count);
}

size_t awslc_aes_schedule_count(void) { return sizeof(AES_KEY); }
int awslc_aes_set_encrypt_key(void *schedule, const uint8_t *key, int bits) { return AES_set_encrypt_key(key, bits, schedule) == 0; }
void awslc_aes_ctr(const void *schedule, const uint8_t *input, uint8_t *output, size_t count, const uint8_t *iv) {
    uint8_t counter[16], stream[16];
    unsigned used = 0;
    memcpy(counter, iv, 16);
    AES_ctr128_encrypt(input, output, count, schedule, counter, stream, &used);
}

void awslc_hash(int digest_count, const uint8_t *message, size_t count, uint8_t *digest) {
    switch (digest_count) {
    case 20: SHA1(message, count, digest); return;
    case 28: SHA224(message, count, digest); return;
    case 32: SHA256(message, count, digest); return;
    case 48: SHA384(message, count, digest); return;
    case 64: SHA512(message, count, digest); return;
    }
    abort();
}
void awslc_hmac(int digest_count, const uint8_t *key, size_t key_count, const uint8_t *message, size_t count, uint8_t *tag) {
    const EVP_MD *hash = digest_count == 20 ? EVP_sha1() : digest_count == 28 ? EVP_sha224() : digest_count == 32 ? EVP_sha256()
        : digest_count == 48 ? EVP_sha384() : EVP_sha512();
    unsigned written;
    if (!HMAC(hash, key, key_count, message, count, tag, &written)) abort();
}

void awslc_x25519_public(uint8_t *public_key, const uint8_t *private_key) { X25519_public_from_private(public_key, private_key); }
int awslc_x25519(uint8_t *secret, const uint8_t *private_key, const uint8_t *peer) { return X25519(secret, private_key, peer); }
int awslc_ed25519_sign(uint8_t *signature, const uint8_t *message, size_t count, const uint8_t *private_key) { return ED25519_sign(signature, message, count, private_key); }
int awslc_ed25519_verify(const uint8_t *signature, const uint8_t *message, size_t count, const uint8_t *public_key) {
    return ED25519_verify(message, count, signature, public_key);
}

static EC_KEY *curve(int byte_count) {
    EC_KEY *key = EC_KEY_new_by_curve_name(byte_count == 32 ? NID_X9_62_prime256v1 : NID_secp384r1);
    if (!key) abort();
    return key;
}
static int set_scalar(EC_KEY *key, const uint8_t *scalar, int byte_count) {
    BIGNUM *number = BN_bin2bn(scalar, byte_count, NULL);
    int is = number && EC_KEY_set_private_key(key, number);
    BN_free(number);
    return is;
}
static int set_point(EC_KEY *key, const uint8_t *public_key, size_t count) {
    const EC_GROUP *group = EC_KEY_get0_group(key);
    EC_POINT *point = EC_POINT_new(group);
    int is = EC_POINT_oct2point(group, point, public_key, count, NULL) && EC_KEY_set_public_key(key, point);
    EC_POINT_free(point);
    return is;
}
void *awslc_ec_new(int byte_count, const uint8_t *scalar, const uint8_t *public_key) {
    EC_KEY *key = curve(byte_count);
    if ((scalar && !set_scalar(key, scalar, byte_count)) || !set_point(key, public_key, 1 + 2 * (size_t)byte_count)) abort();
    return key;
}
void awslc_ec_free(void *key) { EC_KEY_free(key); }
int awslc_ec_generate(int byte_count, uint8_t *public_key) {
    // The point encoded, as in BoringSSL's row.
    const size_t count = 1 + 2 * (size_t)byte_count;
    EC_KEY *key = curve(byte_count);
    int is = EC_KEY_generate_key(key) && EC_POINT_point2oct(EC_KEY_get0_group(key), EC_KEY_get0_public_key(key), POINT_CONVERSION_UNCOMPRESSED, public_key, count, NULL) == count;
    EC_KEY_free(key);
    return is;
}
int awslc_ec_public(int byte_count, const uint8_t *scalar, uint8_t *public_key) {
    const size_t count = 1 + 2 * (size_t)byte_count;
    EC_KEY *key = curve(byte_count);
    const EC_GROUP *group = EC_KEY_get0_group(key);
    EC_POINT *point = EC_POINT_new(group);
    int is = set_scalar(key, scalar, byte_count) && EC_POINT_mul(group, point, EC_KEY_get0_private_key(key), NULL, NULL, NULL)
        && EC_POINT_point2oct(group, point, POINT_CONVERSION_UNCOMPRESSED, public_key, count, NULL) == count;
    EC_POINT_free(point);
    EC_KEY_free(key);
    return is;
}
int awslc_ecdh(const void *key, const void *peer, uint8_t *secret, size_t count) {
    return ECDH_compute_key(secret, count, EC_KEY_get0_public_key(peer), key, NULL) == (int)count;
}
int awslc_ecdsa_sign(const void *key, const uint8_t *digest, size_t digest_count, uint8_t *signature, size_t *signature_count) {
    unsigned written = 0;
    int is = ECDSA_sign(0, digest, digest_count, signature, &written, key);
    *signature_count = written;
    return is;
}
int awslc_ecdsa_verify(const void *key, const uint8_t *digest, size_t digest_count, const uint8_t *signature, size_t signature_count) {
    return ECDSA_verify(0, digest, digest_count, signature, signature_count, key);
}

void *awslc_rsa_public_new(const uint8_t *der, size_t count) { return RSA_public_key_from_bytes(der, count); }
void *awslc_rsa_private_new(const uint8_t *der, size_t count) { return RSA_private_key_from_bytes(der, count); }
void awslc_rsa_free(void *key) { RSA_free(key); }
int awslc_rsa_sign(void *key, int is_pss, const uint8_t *digest, uint8_t *signature, size_t signature_count) {
    size_t count;
    unsigned written;
    return is_pss ? RSA_sign_pss_mgf1(key, &count, signature, signature_count, digest, 32, EVP_sha256(), NULL, 32) : RSA_sign(NID_sha256, digest, 32, signature, &written, key);
}
int awslc_rsa_verify(void *key, int is_pss, const uint8_t *digest, const uint8_t *signature, size_t signature_count) {
    return is_pss ? RSA_verify_pss_mgf1(key, digest, 32, EVP_sha256(), NULL, -1, signature, signature_count) : RSA_verify(NID_sha256, digest, 32, signature, signature_count, key);
}

static EVP_PKEY *mlkem768(const uint8_t *seed) {
    EVP_PKEY_CTX *context = EVP_PKEY_CTX_new_id(EVP_PKEY_KEM, NULL);
    EVP_PKEY *key = NULL;
    size_t count = 64;
    if (!context || !EVP_PKEY_CTX_kem_set_params(context, NID_MLKEM768) || !EVP_PKEY_keygen_init(context)
        || !(seed ? EVP_PKEY_keygen_deterministic(context, &key, seed, &count) : EVP_PKEY_keygen(context, &key))) abort();
    EVP_PKEY_CTX_free(context);
    return key;
}
void *awslc_mlkem768_new(const uint8_t *seed) {
    EVP_PKEY *key = mlkem768(seed);
    EVP_PKEY_CTX *context = EVP_PKEY_CTX_new(key, NULL);
    if (!context) abort();
    EVP_PKEY_free(key); // (The context holds it.)
    return context;
}
void awslc_mlkem768_free(void *context) { EVP_PKEY_CTX_free(context); }
int awslc_mlkem768_generate(uint8_t *public_key) {
    EVP_PKEY *key = mlkem768(NULL);
    size_t count = 1184;
    int is = EVP_PKEY_get_raw_public_key(key, public_key, &count);
    EVP_PKEY_free(key);
    return is;
}
int awslc_mlkem768_encapsulate(const uint8_t *public_key, uint8_t *ciphertext, uint8_t *secret) {
    EVP_PKEY *key = EVP_PKEY_kem_new_raw_public_key(NID_MLKEM768, public_key, 1184);
    EVP_PKEY_CTX *context = key ? EVP_PKEY_CTX_new(key, NULL) : NULL;
    size_t ciphertext_count = 1088, secret_count = 32;
    int is = context && EVP_PKEY_encapsulate(context, ciphertext, &ciphertext_count, secret, &secret_count);
    EVP_PKEY_CTX_free(context);
    EVP_PKEY_free(key);
    return is;
}
int awslc_mlkem768_decapsulate(void *context, const uint8_t *ciphertext, uint8_t *secret) {
    size_t count = 32;
    return EVP_PKEY_decapsulate(context, secret, &count, ciphertext, 1088);
}
