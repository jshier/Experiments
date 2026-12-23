# swurl's design

Decisions and their reasons. The plan they came from, and its review: `../Writeups/Swurl-Plan-2026-12-23.md`. Numbers: `RESULTS.md`.

## Where things are

| Piece | Module |
|---|---|
| URLs (curl's leniencies, reference resolution), fields, cookies' syntax | HTTPBytes |
| HTTP/1 heads and bodies; HTTP/2 and HTTP/3 connections; content codings: no I/O in any | HTTPBytes: HTTP1, HTTP2, HTTP3, HTTPPayload |
| The TLS 1.3 and 1.2 handshakes and records, certificate validation: no I/O | Bytes: BytesTLS |
| QUIC: packets, streams, loss, congestion: no I/O, and no clock but the one it's given | Bytes: BytesQUIC |
| Sockets, resolving, exchanges, redirects, cookies' jar, forms | `SwurlCore` |
| Options, output, `-w`, messages, retries, exit codes | `SwurlCommand` |

**Protocols have no I/O; one driver each moves bytes.** Their tests cut input at every byte without a server, and the same handshake
serves TCP and QUIC.

## The engine (`SwurlCore`)

- **Blocking calls, no tasks.** One transfer at a time waits for one thing. A small GET is `socket`, `connect`, `send`, `recv`,
  `write`. The socket stops blocking, and `poll` waits, only for a deadline, a race between addresses, a body on its way out,
  or a progress meter.
- **Nothing is copied between `recv` and `write`.** `ResponseReader` parses and frames bytes where they were received, and hands
  slices to the handler, which may keep their addresses until `flush()`. The rule that makes that safe: **`flush()` comes before the
  buffer is received into, grown, or left**, on throwing paths too (`ResponseReader.process`). The first version flushed in some
  paths only, and showed another response's bytes.
- **`Output` gathers**: a read's pieces leave in one `writev`; pieces under 512 bytes are copied together first (tiny chunks cost a
  system call for every 64 of them otherwise).
- **Uploads never block on the socket alone** (`Upload`, `Client.upload`): a server may answer, or echo, before it has read
  everything. Files go by `sendfile` without TLS, with the length left as its limit, never 0 ("to the file's end", which can move).
- **A connection is used again only when nothing is left over**: no unread byte, and one `recv(MSG_PEEK)` that finds nothing (with TLS
  or HTTP/2, only their own messages). Bytes that came early would answer the next request. A request that dies on a kept
  connection before any answer is made again, but never with a body that can't be read again (65): a second `-T -` would
  upload nothing and succeed.
- **`Route` is what makes connections interchangeable**: address, port, tunnel, and with TLS the name that was verified and how. Two
  names at one address (`--connect-to`) don't share a TLS connection, nor do `-k` and a checked one.
- **Every hop is compared with the first URL's origin** for credentials, `-b` strings, and a custom `Host`; proxies and `no_proxy` are
  decided for every hop.
- **Deadlines are absolute** and looked at after every receive, not only when waiting: a server that never stops sending
  never makes anyone wait. Records without data are counted.
- **HTTP/2 goes through the same `ResponseReader`** as events (`StreamedResponse.swift`): status, fields, data, end. Limits,
  redirects, decoding, and what's shown are one code. The request's head is written as text first, as `-v` shows it, and its
  fields read from that.
- **HTTP/3 is a `Connection` whose socket is QUIC's** (`QUICSession`, `HTTP3Exchange`): the same routes, reuse, resends, and reader as
  the others. The socket is a connected UDP one, so that the kernel drops strangers' datagrams and says when nobody listens. A
  response's bytes go from QUIC's receive ring to `write`; the ring is consumed, which lets the server fill it again, only after a
  `flush()`.
  An upload is over when the server has acknowledged it, not when QUIC has taken it: nobody sends the rest once the process ends.
- **`--http3` tries QUIC, then TCP**, one after the other: a refusal turns to TCP at once, silence after 0.3 s. curl
  races the two, TCP starting after 0.1 s of silence; a network that drops UDP costs swurl 0.2 s more. A certificate that isn't
  trusted ends it: TCP leads to the same server.
- **A request goes out again by itself only if the server can't have acted on it** (HTTP/2's REFUSED_STREAM, HTTP/3's
  H3_REQUEST_REJECTED, a GOAWAY that leaves it out), or if doing it twice is the same as once.

## The command (`SwurlCommand`)

- **`Arguments` spells curl's command line for the parser**: joined letters taken apart (`-sSXPUT`), `-X=PUT` kept as curl means
  it, URLs and `-O` written as options so that their order among the others survives. Its two tables of options that take a
  value are checked against the parser's own by a test.
- argument-parser is the fork's `unwrap` branch, through a mirror (`../NativeArchives/ARCHITECTURE.md`, "The argument-parser
  branch"), with `@DirectParsing`. On a new clone, here and in `Benchmarks`: `swift package config set-mirror --original URL
  --mirror ~/Code/swift-argument-parser` for `https://github.com/apple/swift-argument-parser` with and without `.git`.
- Launch is most of a small request, so nothing runs that wasn't asked for, Foundation comes only with the parser, and the program ends
  with `_exit`.
- Two types are classes for the compiler's sake (`Session`, `Client`): as `~Copyable` structures around large ones they kept
  Swift 6.4.4's move checker busy for minutes.

## Tests

- `ParityTests`: about 720 command lines through swurl and brew's curl against `ScriptedServer`, comparing requests, output,
  messages, files, connections, and exit codes, in about three seconds. Where swurl differs on purpose is in `ParityExceptions`,
  with the reason; an exception that no longer differs fails. Timed cases need `BULK_TESTS=1`.
- `HTTP2ScriptTests`, `HTTP3ScriptTests`: servers that misbehave, frame by frame (HTTP/3's on `ScriptedQUICServer`, from Bytes).
- `SecureParityTests`, `LiveTests`: against a running Firewalk, and over HTTP/3 a Caddy in front of it (`mise run test` starts both).
- `ResponseReaderTests`: the engine, every response in pieces of several sizes.
- **Loopback only**, so that a test never waits for a firewall's prompt.
