# Survey of the new code: what's missing in Bytes, what isn't used, what could be faster (2026-12-24, M1 Max)

A list to choose from. Sections 1 to 3 and 4a, 4c to 4f were built the same day; what's left: `Open-Work.md`. (1c's claim about curl is wrong: brew's curl resends any method after a reset, and nothing after a clean HTTP/2 end. swurl does the same, but that it still resends what's idempotent after a clean end.) It covers swurl, HTTPBytes, BytesTLS, BytesQUIC, and BytesCrypto's new files, read by six agents. Sizes: S under 100 lines changed, M under 500, L more. "Measured", "probed",
and "confirmed" say who ran what; everything else is from reading. SC = `swurl/Sources/SwurlCore`, SX = `swurl/Sources/SwurlCommand`, HB = `HTTPBytes/Sources`, C, T, Q = `Bytes/Sources/BytesCrypto`, `BytesTLS`, `BytesQUIC`.

## 1. Faults

| ID | What | Where | Size | How sure |
|---|---|---|---|---|
| 1a | `--remove-on-error` deletes what isn't a regular file (a FIFO; curl keeps it) | SX/Output.swift:394 | S | Reproduced |
| 1b | `-Z --etag-save` leaks a descriptor for each skipped or refused item: 179 of 200 failed with 40 allowed | SX/ParallelRun.swift:92 | S | Reproduced (skipped), read (refused) |
| 1c | **Which requests are sent again** when a reused HTTP/2 connection is lost before any answer: a POST after a reset, one at a time: sent again; with `-Z`, or after a clean end: not. brew's curl sends it again in all four cases (probed). Choose curl's rule or the strict one (only what can be done twice), and use it everywhere, HTTP/1.1 and HTTP/3 included | SC/HTTP2Exchange.swift:137, Client.swift:449 | S | Probed |
| 1d | `-c -` can lose the rest of the jar on a non-blocking stdout | SC/SystemFile.swift:66 | S | Read |
| 1e | `-d @file`, client certificates, `--cacert`: no limit on what's read | SX/DataOptions.swift:131 | S | Read; curl's not checked |
| 1f | HTTP/3, one at a time: waits without end for a stream the server never allows, unless `-m` | SC/HTTP3Exchange.swift:333 | S | Read; rare |
| 1g | QUIC's probe backoff isn't reset when Initial or Handshake keys go (RFC 9002 A.11) | Q/Sending.swift:195, Receiving.swift:442 | S | Read |
| 1h | HTTP/2 doesn't check the server's SETTINGS_MAX_HEADER_LIST_SIZE; HTTP/3 does | HB/HTTP2 | S | Read; advisory limit |
| 1i | RPM v6's SHA3-256 is skipped "because BytesCrypto has no SHA-3": it has now | NativeAEA/RPM.swift:224 | S | Confirmed; needs a v6 fixture |
| 1j | Seeded test handshakes aren't reproducible for the NIST curves | T/TLSKeyShares.swift | S | Read; tests only |

## 2. Secrets left in memory

First **2a `secureZero` for inline values** (`InlineArray`, any plain value), in place of five private copies: it makes the rest one line each. Then:

| ID | What | Size |
|---|---|---|
| 2b | P-256 and P-384 private scalars: `padded` in `init(ecPrivateKey:)`, `secret` in `sec1`, the DER behind `pemRepresentation` (C/ECKeys.swift:325, 401). Older than this work. Confirmed | S |
| 2c | `PBKDF2.deriveKey` never calls its own `chain.wipe()` (confirmed); HKDF's expander, TLS 1.2's PRF, PKCS #12's HMAC, `PrivateKeyPEM`'s MD5 | S |
| 2d | `AES` and `CBCDecryptor` have no `wipe()` (confirmed); RAR and PKCS #12 need it | S |
| 2e | 7z leaves up to 64 copies of the password (Native7z/AES.swift:70); ZIP's and AEA's derived keys | S |
| 2f | `ct-gates.tsv` has no `p521-sign-key` (confirmed) | S |
| 2g | Portable Keccak's stack copies; public SHA-3 states can't be cleared | S |
| 2h | *Policy:* TLS keeps handshake and application secrets, key shares, and the TLS 1.2 master secret uncleared after use | M, medium risk |

## 3. New shared API

| ID | API, and where it lives | Users today | Size, risk |
|---|---|---|---|
| 3a | **Text numbers, Bytes:** `append(asciiDecimal:minimumWidth:fill:)`, `append(_: StaticString)`, a writer's `write(asciiDecimal:)` | 4 copies (swurl ×3, HTTPBytes) | S, low |
| 3b | **ASCII case-insensitive compare, Bytes:** `equalsIgnoringASCIICase`, prefix and suffix, 8 bytes at a time (probed: 2.9 to 3.6× on 14 to 25 bytes; 4 bytes slower, so short ones need their own path) | 3 loops (HTTPBytes ×2, TLS), 5 hand-made prefix tests | M, low |
| 3c | **`IPAddress`, Bytes:** v4 and v6 text to bytes and back | 2 whole parsers (TLS, HTTPBytes; same answers on 9 M inputs), `inet_pton` ×2 | M, medium (certificates' names) |
| 3d | **A synchronous file layer, a small product in the Disk package:** an owned `Descriptor`, `readAll` with a limit, `writeAll`, atomic replace, folder listing. Without System or Dispatch, so that swurl's launch doesn't pay. Prevents 1b, absorbs 1d and most of 1e | swurl (3 readers, 9 open-read-close, 2 writers), NativeArchives' CLIs, Disk itself, NativeMacEncodings | M, medium |
| 3e | **`HashAlgorithm`, BytesCrypto:** hash, HMAC, PBKDF2 chosen at run time; generalizes `RSA.DigestAlgorithm` | PasswordEncryption, PKCS12, OCSP, NativeAEA's XAR, swurl's Digest | M, low |
| 3f | **`VerificationKey`, BytesCrypto:** the five public keys in one enum | X.509, TLS 1.3, TLS 1.2, client identity, verifier | M, medium (alerts and policy differ by site) |
| 3g | **One EC key container and nonce generator**, P-521's with P-256's and P-384's (bytes only, not field arithmetic) | 2 copies; 2b is what the copy cost | M, medium (signing counts, ct-gates) |
| 3h | **Percent-encoding with a set to keep, HTTPBytes** (also faster for large `--data-urlencode`) | swurl ×4 | S, low |
| 3i | **Length-prefixed sections on arrays, Bytes** | TLS, SOCKS, DNS | S, low |
| 3j | **`TLSRecordHeader`, BytesCrypto**; `ByteBuffer.makeRoom(for:)` public; host-name trimming in HTTPBytes | 3 readers and 3 writers; 2; 5 | S, low |
| 3k | **HPACK's and QPACK's field decoding, one core** (150 to 200 lines fewer) | 2 | M, medium (hot) |
| 3l | **swurl's exchanges:** one body-framing state, one "is it over?" rule, one event dispatcher; each exists four times | 4 | M, medium |
| 3m | **A loopback test server base** in Bytes' support products | 4 (tests, benchmarks) | M, low |

**Concurrency:** nothing in BytesAsync fits swurl (it suspends tasks; swurl blocks threads), and its kqueue loop has no second user. Only: `ThreadLock` becomes `Mutex` (S; compare launch instructions).

**Use what exists**, one cleanup (S to M, low risk): calendar arithmetic in `UTCTime` and `LooseDate` → `UTCDateTime`; ten hexadecimal sites; SOCKS and DNS parsing → the cursors; QUIC's two byte-by-byte comparisons → `bytesEqual`; zero-fill before
sealing → `append(writingUpTo:)`; `TLSSessionTicket.Key` → `SecretBytes`; HPACK's own lowercase and prefix-integer helpers; percent-decoding, control characters, trimming.

## 4. Performance

**Built the same day: 4a, 4c, 4d, 4e, 4f** (numbers in `swurl/RESULTS.md`, "2026-12-24: TLS downloads in batches").

| ID | What | Gain | Size, risk |
|---|---|---|---|
| 4a | **TLS downloads over TCP wake for a batch** (`SO_RCVLOWAT` or `NOTE_LOWAT`, larger buffer), as QUIC does; now they wake for 22 KB. The mark must stay below what's left of the body and the window, or the transfer hangs; not for plain HTTP/1.1 (10% worse) | Measured: 24 to 38% fewer cycles; 8 × 100 MB 0.73 → 0.65 s. Loopback only | M, medium |
| 4b | **Launch without Foundation and with less parser** | At most 36 of 55 M instructions, 8.0 → 3.2 ms here; less with the real parser branch, which this Mac lacks (13.2 M recorded for a parser without Foundation) | L, medium |
| 4c | **Work done for each small request without need:** text heads nobody asked for, three parser options read per transfer, a `weak` reference per upload | Measured together: 2% (HTTP/1.1) to 11% of instructions | S, low to medium |
| 4d | **`-c`, `--hsts`, `--alt-svc` rewrite their file after every transfer** | Measured: 2.3 to 3.1 M instructions each, where a small request is 0.08 M | S, low |
| 4e | **Short TLS records take AES-GCM's short path** (the copying forms don't) | Estimated; benchmark first. Requests, HTTP/2 control frames | M, medium |
| 4f | `-Z`'s certificate checks don't wait for each other (one lock now covers the whole check) | Not measured; many hosts | S, low |
| 4g | No look at the socket before each request when it was just emptied | Measured: 3% of instructions | S, medium |
| 4h | `ParallelTransfer`s used again; HTTP/3 uploads read straight into QUIC's ring; `awaitBurst` walks its own transfers only | At most 7% and 3% (HTTP/3 `-Z`); estimated | M, medium |
| 4i | PBKDF2-SHA1 two blocks at a time: WinZip AES | Estimated: 1.3 to 1.5× per encrypted entry | M, low |
| 4j | A P-521 base-point table | Estimated: 3 to 4× for key generation; already ahead of the others, rarely used | M, medium |
| 4k | Verified certificate chains or revocation lists remembered | At most 16% of a full handshake; 25 ms a connection with a 47 MB list | M, high (security caches) |
| 4l | `--trace`'s hexadecimal column | Probed: 137 → 6 ms a MB | S, low |

Small, with any of these: QUIC's `lose` over all acknowledged ranges, OCSP serials compared first, cookies indexed by domain, `cookieHost`'s copies.

**To correct in `swurl/RESULTS.md`:** the small HTTP/3 uploads recorded as 660 ms against URLSession's 360 are probably nginx's proxying: on `/keep` 3,200 take 0.18 s, and a second connection gains nothing. (URLSession wasn't run again.)

## 5. Looked at and rejected

All of Disk or BytesAsync in swurl; sharing the kqueue loop, resolver, and datagram batches (one user); one exchange for blocking and `-Z`; one field type for all curves; `MaskedTable` for secret tables (its reads depend on the index); one label
helper for TLS and HPKE; merging TLS 1.2's and 1.3's record protections; HTTPBytes' strict parsers where curl is lenient; caching the parsed roots (123 certificates cost nothing measurable); fewer QUIC acknowledgements (slower);
archive-side crypto (already BytesCrypto's); a shared text scanner (each site's leniency differs).

## 6. Not covered

The HTTP/2 and HTTP/3 frame parsers, the structured-field encoder, constant tables (ML-KEM's, HPACK's); no `Tools/loops` pass over everything; 4a on a slow link; crypto findings weren't run, only read.
