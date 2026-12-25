# ``BytesCrypto``

Cryptography in Swift on Bytes' spans: authenticated ciphers on ARM's AES and PMULL instructions, archives' AES-CBC
decryption, hashes and key derivation, elliptic-curve and RSA signatures, RSA encryption, HPKE, TLS 1.3's key schedule and record layer, and DER, PEM, and X.509.

## Overview

Every operation works on spans the caller owns: ciphers seal and open in place, hashes take `RawSpan`s, parsers borrow
their input. Nothing measured here allocates per operation. Secret comparisons use ``constantTimeEquals(_:_:)``; a
secret kept for long goes in ``SecretBytes`` or ``SecretBox``, cleared when freed, or in a ``SecretCell`` in a noncopyable owner.

Operations with a private key or a password clear what they leave on the stack as they end; a cipher's `wipe()` clears its key and that. What a call returns (a
shared secret, a key's bytes) is the caller's to clear, as are the copies in the caller's own frame: ``erasingDeadStack(depth:_:)`` runs a piece of work in a
frame of its own and clears it afterwards. A secret in a `String` can't be cleared.

## Topics

### Authenticated encryption

- ``AESGCM``
- ``ChaCha20Poly1305``
- ``AES``
- ``ParallelCiphers``
- ``HPKE``

### Archive encryption

- ``AES/CBCDecryptor``
- ``PBKDF2/Chain``

### Hashes and key derivation

- ``HashFunction``
- ``SHA1``
- ``SHA1/scheduleTail(of:)``
- ``MD5``
- ``SHA224``
- ``SHA256``
- ``SHA384``
- ``SHA512_256``
- ``SHA512``
- ``BLAKE2sp``
- ``HMAC``
- ``HashAlgorithm``
- ``HKDF``
- ``PBKDF2``
- ``Scrypt``
- ``constantTimeEquals(_:_:)``

### Secrets

- ``SecretBytes``
- ``SecretBox``
- ``SecretCell``
- ``secureZero(_:)-([UInt8])``
- ``secureZero(_:)-([Element])``
- ``secureZero(_:)-(MutableRawSpan)``
- ``secureZero(_:)-(Value)``
- ``eraseDeadStack(depth:)``
- ``erasingDeadStack(depth:_:)``
- ``PasswordEncoding``
- ``KeyDerivationCache``

### Public keys and signatures

- ``P256``
- ``P384``
- ``P521``
- ``X25519``
- ``Ed25519``
- ``MLKEM768``
- ``RSA``

### RSA encryption

- ``RSA/PublicKey/encrypt(_:padding:)``
- ``RSA/PrivateKey/decrypt(_:padding:)``
- ``RSA/EncryptionPadding``

### TLS

- ``TLSCipherSuite``
- ``TLSKeySchedule``
- ``TLSTrafficKeys``
- ``TLSRecordSealer``
- ``TLSRecordOpener``
- ``TLSSecret``
- ``TLSAlert``
- ``TLS12CipherSuite``

### Certificates and encodings

- ``X509Certificate``
- ``X509Name``
- ``X509NameAttribute``
- ``X509NameAttributes``
- ``X509Extensions``
- ``X509Extension``
- ``X509BasicConstraints``
- ``X509KeyUsage``
- ``X509ObjectIdentifiers``
- ``X509Time``
- ``X509RevocationList``
- ``OCSPResponse``
- ``ASN1ObjectIdentifier``
- ``PEM``
- ``PrivateKeyPEM``
- ``PKCS12``
