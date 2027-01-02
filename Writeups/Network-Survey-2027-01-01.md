# swurl's network stack, from the command line to the bytes: a survey (2027-01-01)

Of the code as committed in `cc631305`: swurl, HTTPBytes, BytesTLS, BytesQUIC, BytesSockets, and what they use of Bytes and BytesCrypto. Nothing was changed. Six read-only reviews with probes, and a look at speed. Each had a report
with `file:line`, commands, what was found sound, and what was rejected, deleted once all of this was done.

**Checked twice**: reproduced by the review, and again by other means or by running its probe. **Reproduced**, **measured**: by the review alone. **Read**: only from the code. S under an hour, M hours, L a day or more.
*Command*: who uses `swurl` meets it. *Library*: only programs on SwurlCore, BytesSockets, or HTTPBytes do. Compared with brew's curl 8.24.0, on loopback.

**Since then (2027-01-02), 1 to 41 are done**, each with a test that fails on the code above, and so are 50 (both addresses are asked for at once) and, of 49, the certificate's path and alert. What's done otherwise than curl does it is in swurl/README.md and, case by case, in `ParityExceptions.swift`.
Left of them: TLS-SRP, SOCKS5's GSSAPI, and `--crlf` are refused as before (29); `AsyncWebTransport` has its own lists of waiters, as its tables can't hold noncopyable values (36); notarizing with the new entitlements hasn't been tried (40). Found on the way, and fixed: a WebSocket message
left unread with two receivers; a request on a connection that wasn't watched for silence any more once its server had been asked three times and then spoke; a gzip body called malformed when a member ended where a piece did; a request parser given other bytes the second time; name constraints that 100 KB of hostile certificates could make take seven seconds of CPU; `-4` and `-6` applied to the DNS-over-HTTPS server; such a server that says nothing of one kind of address, which cost all the time there was; bytes after the end of a `br` or `deflate` body, passed over in silence; the thread that all WebSockets share, which waited for the lock of one whose closure or large message took its time. Two reviews of the finished code (TLS and secrets; transfers and waiting) found four and five things, all
of them fixed or, where swurl is meant to differ, recorded. **The rest is done too, later the same day: 42 to 49 and 51 to 53**, by a plan that was reviewed before any code was written, and reviewed again afterwards. What's different from the lists below:

- 42: requests that bring no options are made by `TransferOptions.api()`; a client is given other defaults, if it's to have some.
- 44: fields that say how a request is framed can't be set (`setHeader` refuses them), and all text that gets into a head is checked where the library takes a request. The command sends what its user types, as before.
- 45: `AsyncClient.events(from:)` beside the body's own; connecting again is the caller's, with `lastEventID` and `retry`.
- 46: `mayHaveReachedServer` is about all hops and tries of a request, not the last one.
- 47: `next(in: inout RawSpan)` stands beside the old form, which swurl keeps: it lets go of its buffers by a number, and the new one takes nine instructions more for a small chunk.
- 48: another `--ip-tos` has a connection of its own, where curl doesn't look.
- 53: whether roots and lists have changed is asked once a second: a replaced file counts that much later.

Found on the way, and fixed: a WebSocket through a proxy with a password was never let through (the proxy wasn't told who's asking); `swing`, `swerf`, `unwrap`, and `nunzip` took the first thing they opened for a standard descriptor that was closed when they were started. The review of the finished code found eleven more, each fixed with a test that failed before (cookies stored twice, a name question that got stuck for everybody, a closed client's connection that went on being made, …).

Noticed, and left as it is:

- `HTTPContentRange` can be made as nothing may be sent: without range and length it writes `bytes */*`, and `0...9` of 5 writes `bytes 0-9/5`; its own parser refuses both. Only servers write it, and nothing here does. An enum would do.
- After a hop that needs no proxy, another proxy may be offered the first one's Digest nonce: one round trip more.
- `FileBytes` doesn't compile with the static Linux SDK (`mode_t`: it imports Glibc, not Musl), which was so before; the image's build of `unwrap` hasn't been tried with these changes.

In short: no handshake, certificate, or packet was found to be accepted that should be refused, and no memory error that a server's bytes can reach. The worst are a deadlock and a crash in the library, and ten or so cases where the command sends, keeps, or waits for the wrong thing. There's little
speed left to gain.

## 1. Fix first: hangs, crashes, data that goes to the wrong place

| | What | Where | Who | Evidence | Size |
|---|---|---|---|---|---|
| 1 | **Cancelling a task that waits on a WebSocket can stop every WebSocket and WebTransport session of the process, for good.** `SocketReadiness` resumes tasks with its lock held, and its cancellation handler takes that lock. `AsyncWebTransport`'s two handlers do the same among themselves. A timeout around `receive()` is enough | `BytesSockets/SocketReadiness.swift:203`, `AsyncWebTransport.swift:792`, `:819` | library | checked twice: 8 sockets, stuck after 1,751 cancellations in 0.7 s; with the fix tried 1.6 million without | S |
| 2 | **`StrictHosts` and `AlternativeServices` are `Sendable` without a lock**: two clients with the same options free each other's memory | `StrictHosts.swift:12`, `AlternativeServices.swift:10` | library | checked twice: SIGSEGV | S |
| 3 | **Started with stdin, stdout, or stderr closed, the connection or the output file gets that descriptor**: the progress meter goes to the server, a body into the next request, exit 0 | `Tool.swift:13` | command | checked twice | S |
| 4 | **`Secure` cookies for `localhost` and `127.0.0.1` go to an HTTP proxy in the clear.** `CookieJar.usesProxy` is there to prevent it, and only a test sets it | `CookieJar.swift:34`, `Client.swift:406` | both | checked twice | S |
| 5 | **`--doh-url` with `--socks4` or `--socks5` asks the system for the name**, in the clear, and fails for names only the DoH server knows | `Socks.swift:177` | both | reproduced, and seen in the code | S–M |
| 6 | **`-H 'Transfer-Encoding: chunked'` without a body sends no last chunk**: the server waits, or takes the next request on the connection for a chunk | `RequestHead.swift:166` | both | checked twice | S |
| 7 | **`-H 'Expect: 100-continue'` to a server that always answers 417 never ends**: 25,000 requests in 2 s, curl 51 | `RequestHead.swift:264` | both | checked twice | S |
| 8 | **Arguments that aren't UTF-8 are changed silently** (U+FFFD): data, passwords, URLs, `-K` files | `Tool.swift:25`, `ConfigFile.swift`, `Variables.swift` | command | checked twice | S to refuse, M to send |
| 9 | **An upload from a named pipe never ends**: `poll` and `kqueue` don't tell of its end, `select` does (`LESSONS.md` has it) | `Client.swift:669`, three more | both | checked twice | S–M |
| 10 | **Cookies go on after `--next`** to a command that asked for none | `Session.swift:339` | command | checked twice | S |
| 11 | **`-4` and `-6` aren't part of `Route`**: a request with `-6` takes the connection made with `-4` | `Connection.swift:21` | both | checked twice | S |
| 12 | **Cancelling does nothing while there's something to read**: a download goes on for 2 to 40 MB or to its end, a WebSocket's loop for ever. `AsyncBody.write` too | `AsyncClientMailbox.swift:198`, `AsyncWebSocket.swift:298`, `AsyncBody.swift:54` | library | checked twice (downloads) | S |
| 13 | **A request's time limit doesn't run while it waits behind `maximumCount`** (1,000): 0.3 s, answered after 2.9 | `AsyncClient.swift:215` | library | checked twice | S–M |
| 14 | `AsyncWebSocket.close()` in a cancelled task drops what was sent before it. `withTaskCancellationShield` | `AsyncWebSocket.swift:416` | library | reproduced | S |

## 2. Servers that curl can read and swurl can't

| | What | Where | Evidence | Size |
|---|---|---|---|---|
| 15 | Certificates: chains with a critical name constraint on directories, email, or URIs, or a critical policy extension (60); RSA certificates for `keyEncipherment` only, `cA` written out as FALSE, RSA over 4,096 bits (35, with `-k` too). Company CAs, old devices. RFC 8446 wants the second refused: to be decided, for `-k` at least | `CertificateNames.swift`, `CertificateVerifier.swift`, `X509Certificate.swift` | checked twice (three of them) | S policy, S `cA`, M the rest |
| 16 | A chunk size with blanks behind it (`5  `), or an extension that isn't one: 56. More than 64 trailers, or 16 KB of extensions in a body | `HTTP1/ChunkedDecoder.swift:327` | checked twice | S |
| 17 | Two content codings: `gzip, gzip`, `deflate, gzip`, `gzip, zstd` fail with 61. A fix passes 15,000 random bodies (`protocols/stacked-codings.patch`); thresholds not run | `HTTPPayload/ContentCoding.swift:340` | checked twice | S–M |
| 18 | An answer under 13 bytes that isn't HTTP is waited on until a time limit; curl fails at once | `HTTP1/ResponseParser.swift` | checked twice | S |
| 19 | DoH: one failed question is "no such name" for a minute, so `--retry` can't help; no time limit of its own | `SecureNameService.swift:47` | reproduced; the limit read | S |
| 20 | TLS 1.3's `user_canceled` ends a connection as an error; it's a warning before the goodbye | `TLSRecord.swift` | reproduced in BytesTLS | S |

## 3. Options that don't do what they say (command, S each unless noted)

| | What | Evidence |
|---|---|---|
| 21 | `--xattr` writes nothing: the file is closed before (`Output.swift:364`). Parity doesn't compare attributes | checked twice |
| 22 | `--fail-with-body` isn't a failure for `--remove-on-error` and `--retry-all-errors`, and wins over a later `-f` (`Session.swift:97`, `:1127`) | checked twice (the first) |
| 23 | `-w`: `%{ssl_verify_result}` and `%{num_certs}` always 0, `%{certs}` empty (M); wrong `%{size_request}` with a body, `%{referer}`, `%{xfer_id}`, `%{url.path}`, `curl_version` in `%{json}` (`WriteOut.swift:317`) | checked twice (three of them) |
| 24 | `-R` ignores dates that aren't exactly HTTP's: one digit for a day, `UTC`, `+0200`. `LooseDate` reads them (`Output.swift:143`) | checked twice |
| 25 | Binary output goes to a terminal with `-s`; `-#` and warnings ignore the terminal's width; `--buffer` is refused; `http://:@host/` sends empty credentials; eight smaller ones (`command/REPORT.md` B10, `engine/REPORT.md` B10) | reproduced |

## 4. Missing curl features, by how much they'd be missed

| | What | Size |
|---|---|---|
| 26 | `--url @file`, `@-`: URLs from a file (curl 8.13). `SSLKEYLOGFILE`, for Wireshark (TLS 1.3's hooks are there). Neither was on record | S; S, M with TLS 1.2 and QUIC |
| 27 | The server's certificate in `-v` (subject, issuer, dates), and `%{certs}` | M |
| 28 | `--retry` with `-C -` goes on where the last try stopped; here it begins again at the first offset | S–M |
| 29 | Options that do nothing for HTTP (`--ssl-reqd`, `--ftp-*`, `--mail-*`, `-l`, `-a`) are refused, where curl takes them; warnings for typographic quotes and dashes, and for a header without a colon | S |
| 30 | International host names (known) | M |
| 31 | A reason with TLS errors: "TLS connect error: illegalParameter" says nothing | M |
| 32 | A short `--help`, help by category and for one option | S–M |
| 33 | `--negotiate` (only where there's Kerberos); `ws://` (SwurlCore has the client) | M–L; M |

Not worth it: `--ntlm`, `--dns-*`, `--ech`, `--ssl-sessions`, `--proxy-http3` (brew's curl refuses them too), `--libcurl`, `--engine`, `--mptcp`, `--tcp-fastopen`, `--vlan-priority`, `--ipfs-gateway`, TLS-SRP, `--crlf`, `h2c` upgrades. `~/.curlrc` and the public suffix list stay as decided.

## 5. Memory safety

Everything builds with strict memory safety, and BytesTLS, X.509, cookies, DNS, and SOCKS have next to no unsafe code. Six new fuzz targets ran 30 million inputs with AddressSanitizer, without a finding; HTTPBytes' tests, and Bytes' for TLS, sockets, and files, pass with it. So these are about what the compiler doesn't check:

| | What | Evidence | Size |
|---|---|---|---|
| 34 | **`BlockingCall` lets any closure run on another thread**, without `sending`, and crashes with no warning in Swift 6 mode (`BlockingCall.swift:10`). Its three callers wait as they should | checked twice | S |
| 35 | **Locks that the compiler checks**: `Mutex` for `ThreadLock` makes some 13 of SwurlCore's 28 `@unchecked Sendable` checked ones. The reason against it, one library more at launch, is gone: the program links it already | `otool -L` | S each, M all |
| 36 | **One list of waiters** on the standard library's noncopyable `Continuation` and BytesAsync's `WaiterQueue`, for the four places that keep their own: it can't resume twice, or inside the lock, so 1 can't come back | read | M |
| 37 | **Fuzz targets** for QUIC, TLS handshakes, URLs, Structured Fields, HTTP/2's client, and bodies with codings (finds 17 in a second): written, to be moved into `Fuzzing`. Still to write: HTTP/3's client, cookies, DNS, `.netrc`, `-K` files | measured | S–M |
| 38 | **Sanitizers in `Tools/check`**. AddressSanitizer works today; ThreadSanitizer crashes on two types without a size (`NoResponse` and the random number generator), and with a byte in each ran all 301 SwurlCoreTests without a race | measured | S |
| 39 | **Unchecked reads that don't say so**: 108 uses of helpers that only `assert` (`HeadScanner.swift:316`, `StructuredFieldScan.swift:19`, `URL.swift:224`), `StaticFieldEntries.subscript` without even that, `MaskedTable.init(uninitializedCount:)`. Mark them `@unsafe`, free. Checking `byte` costs 1.2% of a head, all of them 20%, over the thresholds | measured | S–M |
| 40 | **A hardened heap for the released tools**: the `hardened-process` entitlements, no launch cost, 0.3% on allocations. Notarizing with them, and swurl itself, not tried. arm64e costs half a launch: no. Memory tagging needs an M5 | measured on another program | S |
| 41 | Secrets: a head with the user's own `Authorization`, and HTTP/2's early data, are never cleared (`Client.swift:234`, `EarlyData.swift:66`); no `SecretScan` row for swurl's credentials | read | S |

Not worth it: pointers in HPACK and QPACK as spans (L, every threshold). Not possible in 6.4.4: array elements borrowed without `_overrideLifetime`.

## 6. Swift API and concurrency (library)

| | What | Size |
|---|---|---|
| 42 | **`AsyncClient`'s defaults are curl's**: HTTP/1.1, no compression, no time limit. Defaults for each client, `.api()` unless told otherwise: `AsyncClient(_ defaults: TransferOptions = .api())` | S |
| 43 | **`AsyncClient` has no cookies**: a login that sets one and redirects arrives without it (checked twice), and no document says so. `AsyncClient(cookies:)` | M |
| 44 | Requests: `method: HTTPMethod` (DELETE is an array of bytes today), `setHeader(_:_:)`, `contentType: String?`, a bearer token from a `String` | S |
| 45 | Responses: `header(_:) -> String?`, `text`, `checkingStatus()`. Bodies: `lines`, `serverSentEvents`, `collect(atMost:)`, `write(to:)`, `cancel()`. Uploads from an `AsyncSequence` | S each, events M |
| 46 | Errors: `mayHaveReachedServer` and `isTimeout`, for who decides whether to try again; a cancelled upload says `.cancelled`, not 26; an error, not a trap, when two tasks read one body | S–M |
| 47 | HTTPBytes: values of fields and URLs as `String`, `set` and `remove` for a field, `next(in: inout RawSpan)` everywhere as WebSocket has it, `requestBody(version:)` with its method asked for (a CONNECT with a length is taken for one with a body) | S; M for `next` |
| 48 | A hop's state apart from the user's options (`Hop`), and one structure for what decides where a connection leads: 4, 5, and 11 come from values copied by hand and defaults that hide a decision | M |
| 49 | `WebSocketLoop.start(_:)` without an unchecked box; a service class for the threads that connect; BytesTLS' alert for a `CertificateError`, and the path it found; a DocC catalog for SwurlCore | S each; M |

## 7. Speed

| | What | Gain | Size |
|---|---|---|---|
| 50 | DoH asks for AAAA, then A | 109 → about 58 ms a name with a server 50 ms away (measured; curl's time) | M |
| 51 | With `-Z` each helper thread has its own DoH service: 10 names, 10 TLS connections; curl 1 | measured | M |
| 52 | Two encoders for servers grow with the square of their input (`writeDictionary`, `HTTPContentDisposition.init`): 31 to 47 KB take 0.16 to 0.67 s. swurl uses neither | measured | S |
| 53 | The roots' file is asked about for each connection (`stat`): once a second would do | 7% of a resumed connection on loopback, nothing on a network | S |

Looked at, and nothing to gain:
- **A launch is nearly everything.** As released: `--version` 27.5 M instructions, a GET 1.6 more, TLS 2.0 more, checking the certificate 2.3 more, HTTP/3 1.7 more. Asking macOS about a root that `/etc/ssl/cert.pem` lacks costs 22 M, only then.
- **The first check of a chain costs 2.1 M, each later one 0.5**: first touches of code and data, about 47 K instructions a page. A linker order file, with the 688 functions that run side by side (161 pages → 73), saved 0.05 M of 33: not worth it.
- **16 connections over HTTP/1.1** (1.5 times hyper's CPU on record): 70% is the kernel's `sendto` and `recvfrom`; exclusivity checks are 2%.
- A full TLS 1.3 handshake with the hybrid exchange takes 1.36 M instructions, over QUIC 1.60; no function of ours has more than 3.1% of a resumed one.

## Order

1. 1 and 2, before anybody builds on the library. Then 3 to 11 with 21 and 22, for swurl 1.0.1: nearly all S, each with a case in `ParityTests`, which has to compare extended attributes, closed descriptors, and raw bytes first.
2. 12 to 14 with 36; 34 and 35; 37 and 38, so that the next survey starts from there.
3. 15 to 20, then 23 to 29 and 31.
4. 42 to 46, as one change of the API; 48 before 50 and 51.
5. 39 to 41; the rest when somebody needs it.

## Not covered

Networks with loss (P8 of `Survey-2026-12-29.md` is open), real servers, `ParallelHTTP3`, `SharedSocket`, and `WebSocketLoop` in depth, WebTransport's drafts, the decompressors, most of BytesCrypto, QUIC's suite with a sanitizer, x509-limbo (not on this Mac; a download to be allowed). NIST's PKITS ran for the first time: of 249 cases 148 agree;
58 that should fail pass, 46 for want of their revocation lists and 12 by policies curl doesn't look at either; 43 that should pass don't, 36 of them by 15.
