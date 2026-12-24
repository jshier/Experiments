# Plan: faults, secrets, and shared API (2026-12-24, M1 Max)

Sections 1, 2, and 3 of `New-Code-Survey-2026-12-24.md`, from 13:50 to 14:50. When an API is there, it replaces every copy the survey names (and any other a search finds), and the copies are deleted.

## Decisions

- **1c, requests sent again:** curl's rule everywhere, since swurl is held to curl case by case. A request on a *reused* connection that's lost before any byte of an answer is sent again on a new one, whatever its method, if its body can be sent again; one on a new connection isn't. The same for
  HTTP/1.1, HTTP/2, HTTP/3, one at a time and with `-Z`, after a reset or a clean end. What the server says it didn't process (REFUSED_STREAM, GOAWAY) stays as it is.
- **2h:** built. Secrets are cleared where they're replaced and where their owner ends; nothing that's still needed for key updates, resumption, or early data is cleared before.
- **1e:** a limit only where curl has one, or where the whole file is parsed (certificates, configuration, cookies); `-d @file` is the user's own data: no limit but memory.
- Access: `public` only for what another package uses, `package` otherwise.
- No behaviour changes but the faults. Error texts, exit codes, and every parity test stay. Hot loops: no more instructions, no threshold raised.

## Streams, each in a clone of its own, merged by the main session

| Stream | Items | Owns (others read only) |
|---|---|---|
| **Text** (main session) | 3a decimal text, 3b case-insensitive compare, 3c `IPAddress`, 3i sections on arrays, `ByteBuffer.makeRoom` | `Bytes/Sources/Bytes`; then their sites in BytesTLS (`CertificateNames`, `TLSMessages`), swurl, HTTPBytes |
| **Crypto** | 2a–2h, 3e, 3f, 3g, `TLSRecordHeader`, 1j, `UTCTime`/`LooseDate` → `UTCDateTime`, `TLSSessionTicket.Key` → `SecretBytes` | `BytesCrypto`, `BytesTLS`; sites in `Native7z`, `NativeZipArchive`, `NativeAEA`, `NativeRar` |
| **Files** | 3d, 1a, 1b, 1d, 1e, 1i, `ThreadLock` → `Mutex` | `Disk`; `SystemFile` and its users in swurl, NativeArchives, NativeMacEncodings |
| **Exchanges** | 3l, 1c, 1f, 1g, 3m, QUIC's byte loops → `bytesEqual` | swurl's `*Exchange`, `Parallel*`, `Client`; `BytesQUIC`; test servers |
| **HTTP** | 3h percent-encoding with a set, 3k one field-decoding core, 1h, host-name trimming, HPACK's own helpers → the shared ones | `HTTPBytes`; swurl's percent-encoding and trimming sites |

## API

- `[UInt8]`/`OutputRawSpan`: `append(asciiDecimal:minimumWidth:fill:)`, `append(_: StaticString)`; writers: `write(asciiDecimal:minimumWidth:fill:)`.
- `RawSpan`: `equalsIgnoringASCIICase(_:)`, `hasPrefixIgnoringASCIICase(_:)`, `hasSuffixIgnoringASCIICase(_:)`, each also with a `StaticString`. Bytes that aren't letters are compared exactly (`@` isn't `` ` ``); not constant time.
- `IPAddress`: `.v4`/`.v6` of bytes, `init?(parsing: RawSpan)` (four decimal numbers without leading zeros; RFC 4291's forms; no zone, no brackets), `append(to:)`, `byteCount`.
- `[UInt8].appendSection(prefix:as:_:)`: a length, then what the closure appends; an error, not a trap, where it doesn't fit.
- `secureZero(_: inout some BitwiseCopyable)`, kept by the optimizer as `SecretBytes`' is.
- `HashAlgorithm` (hash, HMAC, PBKDF2 chosen at run time), `VerificationKey` (five keys in one enum), one EC key container and nonce generator, `TLSRecordHeader`.
- Disk's new product `FileBytes`, without Foundation, System, or Dispatch: `FileDescriptorOwner` (`~Copyable`), `readAll(limit:)`, `writeAll`, `replace(with:)`, folder listing.

## Checks

Each fault has a test that fails without its fix. Differentials: `IPAddress` against `inet_pton`/`inet_ntop`, the field-decoding core against both old ones (corpora in `TestData/qifs`), case-insensitive compare against a byte loop at every length and offset. All suites of the packages changed, Bytes' crypto in
three builds, `ct-gates` (with a new `p521-sign-key`), codegen gates, thresholds; swurl's suites, bulk, `./internet`; the launch's instructions before and after.

## Outcome

Built the same day, in five parallel clones merged into one, reviewed twice, and applied to the repository.

- **Done**: 1a–1i, 2a–2h, 3a–3m, except below.
- **1c** differs from the survey, which was wrong: brew's curl resends any method after a reset, and nothing after a clean HTTP/2 end.
  swurl does the same, except that after a clean end it still resends what's idempotent.
- **3d** is `FileBytes` in the Bytes package: a dependency on Disk would make swurl resolve swift-system.
- **Reviews found** a trap (`acceptCertificate()` after a TLS 1.2 connection ended) and secrets not cleared on several paths, addresses
  `--resolve` no longer took, and cookie files cut at 1 GiB: fixed.
- **Left**: 1j (seeded NIST handshakes in tests); the certificates' dates on `UTCDateTime`; `ThreadLock` to `Mutex`; `makeRoom(for:)` in Bytes; a v6 RPM's payload SHA3-256; keys not cleared
  when a connection ends normally (record keys), on QUIC key updates, and in NativeZip's and NativeRar's readers after the last entry.
- **Instructions a request** (M1 Max, before → after): HTTP/1.1 94,343 → 94,126; HTTP/2 108,221 → 108,108, `-Z` 120,348 → 119,089,
  POST 133,522 → 133,503, `-Z` POST 99,765 → 98,628. `swurl --version`: 55.8 M → 55.4 M.
- **Clearing costs** (instructions): `hmac-key` +5%, `hkdf-key` +11%, `tls-key-schedule` +11%.
