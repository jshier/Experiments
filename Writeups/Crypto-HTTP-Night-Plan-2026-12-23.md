# Every cipher past the libraries, then HTTP/2, HTTP/3, and curl's features (2026-12-23, overnight)

Machine: Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1, Swift 6.4.4. Baseline: every row of CryptoComparison, one run (`~/Scratch/crypto-night.noindex/base.txt`).
What worked for AES-GCM (`CryptoComparison/RESULTS.md`, "2026-12-23: AES-GCM past the assembly") is the method: probe the core for what fuses and what waits, find the floor
with timing-only assembly, read the reference's assembly, then make Swift compile to the better layout, with one-instruction inline assembly where LLVM picks the wrong register and empty `asm`
where it changes the order.

## Where Bytes loses today (time ÷ the best other library)

| | Ratio | Best other |
|---|--:|---|
| ChaCha20-Poly1305 seal 16 B–1,373 B; open 16–64 B | 1.22–1.31; 1.20–1.23 | BoringSSL |
| AES-CTR 1 MB (128, 256) | 1.15, 1.18 | CommonCrypto |
| AES-GCM seal 0 B; open 0 B | 1.18–1.20; 1.02–1.07 | BoringSSL |
| SHA-1 64 B, 1 MB | 1.09, 1.07 | BoringSSL, CommonCrypto |
| SHA-224/256 1 MB | 1.14–1.15 | CommonCrypto |
| SHA-384/512 64 B, 1 MB | 1.05, 1.00–1.06 | BoringSSL, CryptoKit |
| P-256: key, ECDH, sign, verify | 1.09–1.16 | BoringSSL |
| RSA verify 2048–4096 | 0.93–1.00 | BoringSSL |
| HPKE P-256 | 1.08 | BoringSSL |

Without a row: X25519, AES-192, AES-CBC decryption, MD5, BLAKE2, and QUIC's header protection. The goal is under 1 in every row, by more than the noise.

## What HTTPS needs that isn't there

| Method | Why |
|---|---|
| X25519MLKEM768 (ML-KEM-768, FIPS 203; SHA3-256/512, SHAKE128/256) | the group browsers and OpenSSL 3.5+ offer first; some servers will come to ask for it |
| secp521r1: ECDHE, and ECDSA with SHA-512 | in OpenSSL's default groups and signature algorithms; some private CAs |
| Ed25519 verification | in TLS 1.3's and OpenSSL's defaults; private CAs |
| RSA-PSS keys (`rsa_pss_pss_*`) | in OpenSSL's defaults |
| Session resumption (PSK, tickets) in TLS 1.3 | a second connection without a certificate; QUIC's 0-RTT later |
| Signing with RSA, for client certificates | curl's `--cert`/`--key`; ECDSA signing exists |

Not planned: CBC suites, static RSA and finite-field DH (no forward secrecy or padding oracles: refused on purpose), CCM (off by default in OpenSSL), X448.

## Part 1: crypto, in parallel (one copy of the tree each; merged one at a time)

- **A. Symmetric**: ChaCha20-Poly1305 under 1.4 KB, AES-CTR, GCM at 0 B, rows for AES-CBC and QUIC header protection.
- **B. Hashes**: SHA-1, SHA-2 at every size; rows for MD5 and BLAKE2; SHA-3 and SHAKE (Keccak on `eor3`/`rax1`/`xar`/`bcax` where they're faster than scalar on this core).
- **C. Curves**: P-256's field, scalar field, and point formulas; X25519 rows; Ed25519 verification.
- **D. ML-KEM-768** on NEON, X25519MLKEM768 in BytesTLS (after B's Keccak, or with its own until then).
- **E. RSA and P-521**: a clear lead in RSA verification; P-521's field, ECDH, ECDSA; RSA signing in constant time.

Every part: baseline, probes, implementation, differential tests against the previous code and another library, published vectors (Wycheproof, NIST), hostile input, `ct-gates` for whatever has a secret, codegen gates,
all three builds (default, Portable, no C), a comparison row for each operation and library that has it. No threshold is raised.

## Part 2: HTTP/2 and HTTP/3, mixed with curl's features

Pipelines: more cases than one large body (many small requests on one connection, several streams at once, headers only, chunked and compressed bodies, uploads from files, small windows, long-distance round trips and loss for QUIC), each
against curl, libcurl, URLSession, AsyncHTTPClient by CPU time, wall time, system calls, and allocations. Candidates: resumption and QUIC 0-RTT, parallel transfers (`-Z`) multiplexed on one connection, UDP receive in batches (`recvmsg_x`), header
protection for several packets at once, ACK frequency, flow-control windows that grow with the bandwidth-delay product.

curl's features, HTTP first: an inventory against curl 8.24.0's `--help all`, sorted by how much HTTP users need them; proxies and TLS options next; cookies, HSTS, alt-svc and the like last.

## Reviews

This plan; each part's implementation where it adds public API, unsafe code, or a restructured hot loop.

## What the review changed (2026-12-23, 22:45)

- **BytesTLS integration is a package of its own**, after the primitives: secp521r1, Ed25519, P-521 and `rsa_pss_pss` signatures, client certificates, and `CertificateVerifier`. Found before it could happen: a 133-byte P-521 point overflows
  TLS 1.2's 165-byte signed buffer (a server's choice would have ended the program), `SharedSecret` holds 48 bytes where the hybrid needs 64 and P-521 66, and groups and schemes are written from `allCases`, so TLS 1.2 would have been offered the hybrid.
- X25519MLKEM768: shares for it and X25519 only, as curl sends; P-256 by HelloRetryRequest. A hello over two QUIC Initials is tested with loss, reordering, Retry, and HelloRetryRequest.
- QUIC over distance comes before finer tuning: the 1 MiB send buffer (80 Mbit/s at 100 ms), pacing, CUBIC.
- `-Z` is a second driver, not a feature of the first, whose serial path and gates stay as they are.
- Resumption only pays for several connections in a run, or with `--ssl-sessions`; 0-RTT last, off by default, safe methods only.
- CBC suites do have forward secrecy with ECDHE: they're left out for MAC-then-encrypt. ECH, compressed certificates, ML-DSA, NTLM, and Negotiate are left out.
- curl's features, in order: trust and pinning; `-K`, `.netrc`, `--variable`; Digest, `--anyauth`, SigV4; rates, limits, conditions, ETags; client certificates and cipher options; proxies (SOCKS, `-p`, HTTPS); traces; `--next`; `-Z`; then the
  connection options, DoH; HSTS, alt-svc, and cookies last. `~/.curlrc` stays unread by default (README's decision); `-K FILE` reads one.

## What came of it (2026-12-24, morning)

**Crypto.** No row of CryptoComparison loses on this Mac any more. Ties, within the noise: P-256 ECDH and verification, SHA-1 and SHA-2 over a megabyte (the same instructions as everyone's), scrypt.
All that was planned is there: X25519MLKEM768, P-521, Ed25519, RSA signing (constant time), RSA-PSS keys' signatures, resumption and early data, in TLS 1.3 and QUIC; TLS 1.2 resumption, encrypted and PKCS #12 keys,
revocation lists and OCSP came on top. Numbers: `CryptoComparison/RESULTS.md`, the sections of 2026-12-24. Not measured: the M3 Ultra, whose core differs.

**HTTP/2 and HTTP/3.** One loop for `-Z`; packets protected in batches and moved with `recvmsg_x`/`sendmsg_x`; CUBIC with HyStart++, pacing, and path-MTU probing; windows two round trips long. By CPU time swurl is
ahead of curl and libcurl, URLSession, and AsyncHTTPClient in every case but one tie (HTTP/1.1 100 MB up). Wall time: ahead in most, and within a few percent where nginx is what's waited for; behind by 8 to 17% in a few rows (100 MB in chunks,
100 MB up over HTTP/1.1, small HTTP/2 answers side by side), and against URLSession in small HTTP/3 uploads side by side, for which it opens two connections (660 to 360 ms). Numbers: `swurl/RESULTS.md`.

**curl's features.** What `--help all` still has and swurl hasn't is for other protocols (FTP, mail, SSH, Telnet, TFTP), for Kerberos, NTLM and SRP, or was left out on purpose: `--crlf`,
`--tcp-fastopen`, `--mptcp`, `--vlan-priority`, `--ech`, `--ssl-sessions`, `--dns-*` (c-ares only), `--proxy-http3`. Of cookies a public suffix list is missing.

**Reviews.** Eight, each by someone who hadn't written the code. They found what every test had passed: hangs of uploads through an HTTP/2 proxy, an `Expect: 100-continue` that waited for ever behind a session
ticket, a damaged revocation list that took the good ones with it, an answer dropped after early data over HTTP/3 fell back to HTTP/2. What was real was confirmed with a probe and fixed; nearly all has a test (not a
time to connect that started over, nor an answer that comes just before its server goes, which only the probes show). AddressSanitizer finds nothing in the suites of BytesCrypto, BytesTLS, and BytesQUIC, nor in a thousand of swurl's transfers, nor in some 1,900 more through a relay that damages what passes.

**Decided by the user on 2026-12-24.** macOS is asked about trust by default, when no roots are named: `/etc/ssl/cert.pem` hasn't some newer ones (Sectigo E46, GlobalSign R46): of 60 well-known sites three were refused (intel.com, europa.eu, visa.com), which `--ca-native` and brew's curl
accept, since they ask macOS too. Empty `asm` statements are allowed in C (AGENTS.md). No public suffix list for cookies yet.
