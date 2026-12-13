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
- ``HPKE``

### Archive encryption

- ``AES/CBCDecryptor``
- ``PBKDF2/Chain``

### Hashes and key derivation

- ``HashFunction``
- ``SHA1``
- ``SHA1/scheduleTail(of:)``
- ``MD5``
- ``SHA256``
- ``SHA384``
- ``SHA512``
- ``BLAKE2s``
- ``BLAKE2sp``
- ``HMAC``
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
- ``RSA``

### TLS 1.3

- ``TLSCipherSuite``
- ``TLSKeySchedule``
- ``TLSSecret``
- ``TLSTrafficKeys``
- ``TLSTranscript``
- ``TLSRecordProtection``
- ``TLSRecordSealer``
- ``TLSRecordOpener``
- ``TLSContentType``
- ``TLSAlert``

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
- ``ASN1Element``
- ``ASN1Tag``
- ``DERLength``
- ``ASN1ObjectIdentifier``
- ``PEM``
