# ``BytesCrypto``

Cryptography in Swift on Bytes' spans: authenticated ciphers on ARM's AES and PMULL instructions, archives' AES-CBC
decryption, hashes and key derivation, elliptic-curve and RSA signatures, HPKE, TLS 1.3's key schedule and record layer, and DER, PEM, and X.509.

## Overview

Every operation works on spans the caller owns: ciphers seal and open in place, hashes take `RawSpan`s, parsers borrow
their input. Nothing measured here allocates per operation. Secret comparisons use ``constantTimeEquals(_:_:)``; a
secret kept for long goes in ``SecretBytes``, cleared when freed.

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
- ``secureZero(_:)-([UInt8])``
- ``secureZero(_:)-(MutableRawSpan)``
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

### TLS

- ``TLSCipherSuite``
- ``TLSKeySchedule``
- ``TLSTrafficKeys``
- ``TLSRecordProtection``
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
