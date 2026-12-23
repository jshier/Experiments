# swurl: a curl in Swift (plan, 2026-12-23)

`swurl` replaces `curl` for HTTP, all in Swift, on HTTPBytes and the Bytes libraries, faster than curl in everything it
supports. Unencrypted HTTP/1.1 comes first; HTTPS, HTTP/2, and HTTP/3 follow, each planned here and started only when
the one before it is tested and measured. Deadline: 08:00 EST, 2026-12-23, unattended.

## What decides the speed (measured first, M3 Ultra, macOS 27.3.1, Swift 6.4.4)

One small GET from a local server, whole process, fewest of several runs:

| | M instructions | Wall (mean) |
|---|--:|--:|
| A C program that returns | 11.0 | |
| A bare Swift program, as SwiftPM links it (Foundation, though nothing imports it) | 24.2 | 3.2 ms |
| The same with `-dead_strip_dylibs` (no Foundation) | 12.1 | 1.1 ms |
| Bare Swift + socket, connect, write, read, write | 25.0 | 3.3 ms |
| argument-parser's `unwrap` branch with 90 curl-like options | 36.0 | |
| `/usr/bin/curl` 8.14.1 | 44.3 | |
| brew's curl 8.24.0 | 107 | |

So a small request is launch cost: the request itself is under 1 M. What follows from it:

- No Foundation, no Concurrency runtime, no Disk in the tool's own code; as few imported symbols as possible.
- argument-parser's fork (`unwrap`, with `@DirectParsing`) itself imports Foundation: ~12 M and ~2 ms of every launch.
  The fork is the user's and isn't changed here; what removing it would save is measured in a scratch clone and reported.
- Large transfers are the other end: system calls, copies, and buffer sizes decide them.

## Shape

| Piece | Where | Why there |
|---|---|---|
| `HTTPURL` (split, normalize, resolve a reference) | HTTPBytes | Any HTTP client needs it (redirects); RFC 3986 with curl's leniencies |
| HTTP/1 heads, framing, chunks, content codings | HTTPBytes (exists) | |
| X25519 | BytesCrypto | HPKE's and any TLS's |
| `BytesTLS`: a TLS 1.3 client handshake without I/O | Bytes, a module of its own | QUIC needs the same handshake without records |
| HTTP/2 client connection without I/O | HTTPBytes' HTTP2 | |
| `QUICBytes`: QUIC client without I/O | its own package | |
| `SwurlCore`: resolving, connecting, sockets, the exchange, redirects, cookies | `swurl` | The only code that does I/O |
| `SwurlCommand`: options, output, `-w`, messages, exit codes | `swurl` | |
| `swurl` | `swurl` | `@main` |
| Benchmarks against libcurl, URLSession | `swurl/Benchmarks`, its own package | References stay out of the tool's build |

**Everything that parses or frames has no I/O**; one driver per protocol moves bytes. That's what makes tests fast and
deterministic (every cut of the input, no server) and the hot path allocation-free.

**Synchronous sockets, not tasks.** A command transferring one URL at a time waits for exactly one thing. Blocking
calls need no readiness calls and no runtime: a small GET is `socket`, `connect`, `send`, `recv`, `write`. With a deadline
(`-m`, `--connect-timeout`) the socket doesn't block and `poll` waits for what's left of it.

## Phase 1: HTTP/1.1 without encryption

Options, each behaving as curl's (compared with curl 8.24.0, item by item):

- Request: `-X`, `-H` (add, replace, `Name:` removes, `Name;` empty, `@file`), `-d`, `--data-raw`, `--data-binary`,
  `--data-ascii`, `--data-urlencode`, `--json`, `-G`, `--url-query`, `-I`, `-T`, `-A`, `-e`, `-u`, `--oauth2-bearer`,
  `-b` (string or file), `-r`, `-C`, `--compressed`, `-0`, `--http1.1`, `--request-target`, `--path-as-is`,
  `-F`/`--form-string` last.
- Response: `-o`, `-O`, `-J`, `--output-dir`, `--create-dirs`, `-i`, `-D`, `-f`, `--fail-with-body`, `--raw`,
  `--max-filesize`, `--ignore-content-length`, `-w`, `-R`.
- Behaviour: `-L`, `--max-redirs`, `--post301/302/303`, `--location-trusted`, `-c`, `--retry` and its options, `-s`, `-S`,
  `-v`, `-#`, `-N`, `--no-progress-meter`, `-g`, `-V`, `-h`, `--no-…` for every flag.
- Connection: `-m`, `--connect-timeout`, `-4`, `-6`, `--resolve`, `--connect-to`, `--unix-socket`, `--no-keepalive`,
  `--interface` later; `-x`, `http_proxy`, `no_proxy` after the rest works.
- Several URLs, connections reused between them; URL globbing.

Not supported is said, never ignored: an unknown option is exit code 2, as curl's; `~/.curlrc` isn't read (documented).

Decisions:

1. **One buffer.** The head is parsed where `recv` put it; body bytes after it go straight to the output from the same
   buffer; chunked data is written as slices. No copies between `recv` and `write`.
2. **Uploads**: head and a body in memory leave in one `sendmsg`; a file leaves by `sendfile`, head in its `sf_hdtr`. A
   body larger than the socket takes at once is sent without blocking and the socket watched for reading too: an echoing
   server would otherwise deadlock both ends, and an early 4xx must stop the upload. `Expect: 100-continue` over 1 MB, 1 s,
   as curl.
3. **A connection is reused only when nothing is left over**: no byte past the last body in the buffer, and one non-blocking
   `recv(MSG_PEEK)` finding neither data nor an end (a server's stray second response would otherwise answer the next request).
   A request that still dies before any response byte on a *reused* connection (end, `EPIPE`, `ECONNRESET`) is sent again on a new
   one.
4. **Resolving**: numeric addresses and `localhost` (as curl, never DNS) without `getaddrinfo`; else `getaddrinfo`, on a
   thread only when there's a deadline. Two families: happy eyeballs, 200 ms.
5. **Repeated options of different kinds keep their order** (`-d a --data-urlencode b -d c`): each value is numbered as it's
   parsed.
6. **Secrets go to the first origin only** (scheme, host, port, as curl): every hop is compared with the one the user named, not
   with the hop before; `Authorization`, `-u`, `-b` strings, `-H Cookie`, and a custom `Host` stay behind elsewhere.
   `--location-trusted` sends all but `Host`. The cookie jar follows the cookies' own rules.
7. **What a server sends is hostile**: bounded heads (curl: 300 KB total), `-J` names reduced to their last component and
   never overwriting, no escape sequences interpreted, sizes saturated, cookies checked against their domain.

Tests: `HTTPURL` against curl's own URL cases and RFC 3986's; the exchange driven from memory at every cut; and **parity**:
one table of command lines run through curl 8.24.0 and swurl against a scripted server that records the request bytes,
comparing request, standard output, files, exit code, and messages. Firewalk for live tests.

Gates: zero mallocs per message in the engine; a small GET's system calls counted (`Tools/syscalls`); fewer
instructions, cycles, and less time than both curls in each row: small GET, 100 requests on one connection, 1 GB
download to `/dev/null` and to a file, chunked download, 1 GB upload, compressed download.

## Phase 2: HTTPS

- **X25519** (RFC 7748) in BytesCrypto, constant time (`Tools/ct-check`), Wycheproof's vectors.
- **`BytesTLS`**: ClientHello (SNI, ALPN, X25519 and P-256 shares, HelloRetryRequest), the server's flight, Finished, key
  updates, alerts, close; the three TLS 1.3 suites. State machine strict: any message out of order is an error.
- **Certificates**: chain building to the roots in `/etc/ssl/cert.pem`, `--cacert`, `CURL_CA_BUNDLE`, `SSL_CERT_FILE`;
  signatures, validity, basic constraints, path length, key usage, extended key usage, name constraints, unknown critical
  extensions refused, host names against the SAN only. A failure is exit code 60 and never a warning; `-k` is the only way past it.
  Roots an administrator added to the keychain aren't seen: documented.
- TLS 1.2 is after HTTP/3: until then a server without 1.3 is refused with a message saying so.
- Tested against RFC 8448's traces, BoGo-like malformed flights made by mutating a recorded one, OpenSSL's `s_server`, and Firewalk
  (valid, self-signed, expired).

## Phase 3: HTTP/2

A client connection without I/O: streams, both flow-control windows (large ones, updates batched), SETTINGS, PING,
GOAWAY, RST_STREAM, header blocks across CONTINUATION, the limits the 2023–2025 floods taught. ALPN chooses it, as curl;
`--http2-prior-knowledge` without encryption. Tested against nghttpd, Caddy, and Firewalk.

## Phase 4: HTTP/3

QUIC v1 (RFC 9000, 9001, 9002) as a client: Initial, Handshake, and 1-RTT packets, header protection, ACKs, loss
detection and NewReno, flow control, Retry, version negotiation, connection close; HTTP/3 with QPACK on top.
`--http3`, `--http3-only`. Tested against Caddy and with a simulated network (loss, reordering, duplication) without I/O.

## Order of work

| Until | What | Who |
|---|---|---|
| 01:45 | Plan reviewed; package skeleton | review agent; main |
| 03:00 | Phase 1 engine and command; `HTTPURL`; the scripted server and parity table; X25519 | main; three agents |
| 03:45 | Phase 1 reviewed, measured, thresholds | main, review agent |
| 05:15 | Phase 2 | |
| 06:15 | Phase 3 | |
| 07:20 | Phase 4 as far as it goes | |
| 08:00 | Full suites, thresholds, formatting, records | main |

X25519 and the TLS handshake depend on nothing in phase 1, so they start while it's being built, on their own files.
Whatever isn't finished stays out of the command line (refused by name), not half-working behind an option.

## The plan's review (2026-12-23, 01:26), and what changed

An adversarial review with curl 8.24.0 against scripted servers found fifteen points. Changed: connections are checked before reuse
(decision 3 let a server's leftover bytes answer the next request); deadlines are absolute and use `poll` (`SO_SNDTIMEO` doesn't bound
Darwin's `connect`, and `SO_RCVTIMEO` starts again with every read); credentials are compared with the first origin; HTTPBytes gets a client's
framing rules (`HTTP1Framing.clientResponseBody`: chunked in HTTP/1.0 is decoded, an unknown transfer coding is an error rather than a
body until close); parser limits are curl's; `sendfile` sends the body only and never with a length of 0; `http_proxy` is honoured, not
ignored; `HTTPContentDecoder` gets no 1 GiB limit; QUIC packet protection belongs in Bytes, beside the key schedule it needs.
Kept: a response head cut off midway is an error here (56), where curl exits 0 with nothing shown.
New work stops at 07:20, whatever phase it's in; `h2` is offered only once HTTP/2 passes its tests.

## Where it ended (2026-12-23, 04:20)

All four phases, and TLS 1.2, which wasn't planned. Each protocol was reviewed by someone who hadn't written it; every confirmed defect was fixed and has a test, or a
comment that says why it stays. Numbers: `swurl/RESULTS.md`. Not done, in the order they'd matter:

- A run against the internet: HTTPS, HTTP/2, and HTTP/3 have met only servers on the loopback interface.
- Two reviewers' suspicions about QUIC: packet numbers are never skipped, so a server acknowledging what it never got goes unnoticed (RFC 9000 §21.4); and streams that
  stay open keep their buffers at their largest.
- QUIC to and through proxies, 0-RTT, migration, CUBIC, pacing; QUIC and TCP tried at once.
- A post-quantum key share, client certificates, revocation, a public suffix list, host names beyond ASCII, `~/.curlrc`, `-Z`, `--next`.
